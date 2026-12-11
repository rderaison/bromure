// The 3D half of the virtio-gpu, as a client of the renderer worker
// (bromure-gpu.exe, vgpu_wire.h). The worker runs at low integrity in a job
// that dies with this process, and it never touches guest memory: this side
// reads the guest bytes a command needs and sends copies, and writes back
// what the worker returns. Scanouts reach the window through a D3D11 texture
// shared with the worker (vgpu_present.c draws it).
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <windows.h>
#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <aclapi.h>
#include <sddl.h>
#include <userenv.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vgpu_internal.h"
#include "virtio_gpu_proto.h"
#include "vgpu_wire.h"

typedef struct worker {
    PROCESS_INFORMATION pi;
    HANDLE job, to, from, log;
    HANDLE log_thread;
    int dead;
    vgpu_buf msg, reply;
} worker;

// ---------------------------------------------------------------------------
// Spawning
// ---------------------------------------------------------------------------

static DWORD WINAPI log_pump(LPVOID p)
{
    bvgpu *g = p;
    worker *w = g->renderer;
    char buf[2048];
    size_t have = 0;
    DWORD n;
    while (ReadFile(w->log, buf + have, (DWORD)(sizeof buf - 1 - have), &n, NULL) && n) {
        have += n;
        buf[have] = 0;
        char *start = buf, *nl;
        while ((nl = strchr(start, '\n'))) {
            *nl = 0;
            if (nl > start && nl[-1] == '\r') nl[-1] = 0;
            vgpu_log(g, "%s", start);
            start = nl + 1;
        }
        have = strlen(start);
        memmove(buf, start, have);
        if (have == sizeof buf - 1) have = 0;
    }
    return 0;
}

// A low-integrity primary token from ours: the worker can't write to
// anything this user owns or reach this process's windows.
static HANDLE low_integrity_token(bvgpu *g)
{
    HANDLE self = NULL, dup = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_DUPLICATE | TOKEN_QUERY | TOKEN_ASSIGN_PRIMARY | TOKEN_ADJUST_DEFAULT, &self))
        return NULL;
    if (!DuplicateTokenEx(self, 0, NULL, SecurityImpersonation, TokenPrimary, &dup)) { CloseHandle(self); return NULL; }
    CloseHandle(self);
    PSID low = NULL;
    if (!ConvertStringSidToSidW(L"S-1-16-4096", &low)) { CloseHandle(dup); return NULL; }
    TOKEN_MANDATORY_LABEL tml = {{low, SE_GROUP_INTEGRITY}};
    BOOL ok = SetTokenInformation(dup, TokenIntegrityLevel, &tml, sizeof tml + GetLengthSid(low));
    LocalFree(low);
    if (!ok) { vgpu_log(g, "worker: low integrity refused (%lu)", GetLastError()); CloseHandle(dup); return NULL; }
    return dup;
}

// The worker's AppContainer (no capabilities: no network, none of the
// user's files or devices), its directory readable by it. NULL if Windows
// won't make one (then a low-integrity token).
static PSID app_container(bvgpu *g, const wchar_t *dir)
{
    static const wchar_t *name = L"Bromure.GpuRenderer";
    PSID sid = NULL;
    HRESULT hr = CreateAppContainerProfile(name, L"Bromure GPU renderer", L"The browser's VirGL renderer", NULL, 0, &sid);
    if (hr == HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS)) hr = DeriveAppContainerSidFromAppContainerName(name, &sid);
    if (FAILED(hr)) { vgpu_log(g, "worker: no AppContainer (%08lx)", hr); return NULL; }
    // Read and execute on the renderer's directory (its exe and DLLs),
    // granted once.
    PACL old = NULL, acl = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    DWORD e = GetNamedSecurityInfoW(dir, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, &old, NULL, &sd);
    int granted = 0;
    if (e == ERROR_SUCCESS && old) {
        ACL_SIZE_INFORMATION info;
        GetAclInformation(old, &info, sizeof info, AclSizeInformation);
        for (DWORD i = 0; i < info.AceCount && !granted; ++i) {
            ACCESS_ALLOWED_ACE *ace;
            if (GetAce(old, i, (void **)&ace) && ace->Header.AceType == ACCESS_ALLOWED_ACE_TYPE &&
                EqualSid((PSID)&ace->SidStart, sid))
                granted = 1;
        }
    }
    if (!granted) {
        EXPLICIT_ACCESSW ea = {0};
        ea.grfAccessPermissions = GENERIC_READ | GENERIC_EXECUTE;
        ea.grfAccessMode = GRANT_ACCESS;
        ea.grfInheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT;
        ea.Trustee.TrusteeForm = TRUSTEE_IS_SID;
        ea.Trustee.TrusteeType = TRUSTEE_IS_WELL_KNOWN_GROUP;
        ea.Trustee.ptstrName = (LPWSTR)sid;
        if (SetEntriesInAclW(1, &ea, old, &acl) == ERROR_SUCCESS)
            e = SetNamedSecurityInfoW((LPWSTR)dir, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, acl, NULL);
        if (acl) LocalFree(acl);
        if (e != ERROR_SUCCESS) vgpu_log(g, "worker: can't grant the AppContainer its directory (%lu)", e);
    }
    if (sd) LocalFree(sd);
    return sid;
}

static int spawn(bvgpu *g, worker *w)
{
    wchar_t dir[MAX_PATH], exe[MAX_PATH], dll[MAX_PATH];
    GetModuleFileNameW(NULL, dir, MAX_PATH);
    wchar_t *slash = wcsrchr(dir, L'\\');
    if (slash) *slash = 0;
    _snwprintf(exe, MAX_PATH, L"%ls\\bromure-gpu.exe", dir);
    _snwprintf(dll, MAX_PATH, L"%ls\\libvirglrenderer-1.dll", dir);
    if (GetFileAttributesW(exe) == INVALID_FILE_ATTRIBUTES || GetFileAttributesW(dll) == INVALID_FILE_ATTRIBUTES) {
        vgpu_log(g, "virgl: no bromure-gpu.exe or libvirglrenderer-1.dll beside the executable: 2D only");
        return 0;
    }
    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    HANDLE in_r, in_w, out_r, out_w, err_r, err_w;
    if (!CreatePipe(&in_r, &in_w, &sa, 1 << 20)) return 0;
    if (!CreatePipe(&out_r, &out_w, &sa, 1 << 20)) return 0;
    if (!CreatePipe(&err_r, &err_w, &sa, 0)) return 0;
    SetHandleInformation(in_w, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(out_r, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(err_r, HANDLE_FLAG_INHERIT, 0);

    // Only the three pipe ends are inherited; the AppContainer, if any.
    int unsandboxed = getenv("BROMURE_GPU_NO_SANDBOX") != NULL;
    PSID container = unsandboxed || getenv("BROMURE_GPU_NO_APPCONTAINER") ? NULL : app_container(g, dir);
    SECURITY_CAPABILITIES caps = {0};
    caps.AppContainerSid = container;
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 2, 0, &size);
    LPPROC_THREAD_ATTRIBUTE_LIST attrs = malloc(size);
    InitializeProcThreadAttributeList(attrs, 2, 0, &size);
    HANDLE inherit[3] = {in_r, out_w, err_w};
    UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherit, sizeof inherit, NULL, NULL);
    if (container) UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, &caps, sizeof caps, NULL, NULL);
    STARTUPINFOEXW si = {0};
    si.StartupInfo.cb = sizeof si;
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = in_r;
    si.StartupInfo.hStdOutput = out_w;
    si.StartupInfo.hStdError = err_w;
    si.lpAttributeList = attrs;

    // The job: gone with this process, one process (no children), no
    // clipboard, no other processes' windows, no system settings.
    w->job = CreateJobObjectW(NULL, NULL);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim = {0};
    lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION |
                                           JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
    lim.BasicLimitInformation.ActiveProcessLimit = 1;
    SetInformationJobObject(w->job, JobObjectExtendedLimitInformation, &lim, sizeof lim);
    JOBOBJECT_BASIC_UI_RESTRICTIONS ui = {JOB_OBJECT_UILIMIT_HANDLES | JOB_OBJECT_UILIMIT_READCLIPBOARD |
                                          JOB_OBJECT_UILIMIT_WRITECLIPBOARD | JOB_OBJECT_UILIMIT_SYSTEMPARAMETERS |
                                          JOB_OBJECT_UILIMIT_GLOBALATOMS | JOB_OBJECT_UILIMIT_DISPLAYSETTINGS |
                                          JOB_OBJECT_UILIMIT_EXITWINDOWS | JOB_OBJECT_UILIMIT_DESKTOP};
    SetInformationJobObject(w->job, JobObjectBasicUIRestrictions, &ui, sizeof ui);

    wchar_t cmdline[MAX_PATH + 4];
    _snwprintf(cmdline, MAX_PATH + 4, L"\"%ls\"", exe);
    DWORD flags = CREATE_SUSPENDED | CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT;
    HANDLE token = unsandboxed || container ? NULL : low_integrity_token(g);
    BOOL ok = token ? CreateProcessAsUserW(token, exe, cmdline, NULL, NULL, TRUE, flags, NULL, dir, &si.StartupInfo, &w->pi)
                    : CreateProcessW(exe, cmdline, NULL, NULL, TRUE, flags, NULL, dir, &si.StartupInfo, &w->pi);
    DWORD err = GetLastError();
    if (token) CloseHandle(token);
    if (container) FreeSid(container);
    DeleteProcThreadAttributeList(attrs);
    free(attrs);
    CloseHandle(in_r);
    CloseHandle(out_w);
    CloseHandle(err_w);
    if (!ok) {
        vgpu_log(g, "virgl: bromure-gpu.exe didn't start (%lu): 2D only", err);
        CloseHandle(in_w); CloseHandle(out_r); CloseHandle(err_r);
        return 0;
    }
    if (!AssignProcessToJobObject(w->job, w->pi.hProcess)) vgpu_log(g, "worker: not in its job (%lu)", GetLastError());
    ResumeThread(w->pi.hThread);
    w->to = in_w;
    w->from = out_r;
    w->log = err_r;
    vgpu_log(g, "virgl: renderer worker pid %lu (%s)", w->pi.dwProcessId,
             container ? "AppContainer without capabilities, in a job" : token ? "low integrity, in a job" : "unsandboxed");
    return 1;
}

int vgpu_virgl_available(bvgpu *g)
{
    if (g->renderer) return 1;
    worker *w = calloc(1, sizeof *w);
    if (!w) return 0;
    if (!spawn(g, w)) { free(w); return 0; }
    g->renderer = w;
    w->log_thread = CreateThread(NULL, 0, log_pump, g, 0, NULL);
    return 1;
}

void vgpu_virgl_shutdown(bvgpu *g)
{
    worker *w = g->renderer;
    if (!w) return;
    if (w->to) CloseHandle(w->to);  // the worker reads EOF and exits
    if (w->pi.hProcess && WaitForSingleObject(w->pi.hProcess, 2000) != WAIT_OBJECT_0) TerminateProcess(w->pi.hProcess, 1);
    if (w->from) CloseHandle(w->from);
    if (w->log_thread) { WaitForSingleObject(w->log_thread, 1000); CloseHandle(w->log_thread); }
    if (w->log) CloseHandle(w->log);
    if (w->pi.hProcess) CloseHandle(w->pi.hProcess);
    if (w->pi.hThread) CloseHandle(w->pi.hThread);
    if (w->job) CloseHandle(w->job);
    free(w->msg.p);
    free(w->reply.p);
    free(w);
    g->renderer = NULL;
}

void vgpu_poll(bvgpu *g) { (void)g; }

// ---------------------------------------------------------------------------
// Messages
// ---------------------------------------------------------------------------

static void put(vgpu_buf *b, const void *p, uint32_t n)
{
    if (b->failed) return;
    if (b->len + n > b->cap) {
        uint32_t cap = b->cap ? b->cap : 65536;
        while (cap < b->len + n) cap *= 2;
        uint8_t *q = realloc(b->p, cap);
        if (!q) { b->failed = 1; return; }
        b->p = q;
        b->cap = cap;
    }
    if (n && p) memcpy(b->p + b->len, p, n);  // p NULL: room reserved only
    b->len += n;
}
static void put32(vgpu_buf *b, uint32_t v) { put(b, &v, 4); }
static void put64(vgpu_buf *b, uint64_t v) { put(b, &v, 8); }

typedef struct request {
    bvgpu *g;
    vgpu_buf *b;
    uint32_t nblobs, nblobs_at;
} request;

static void begin(request *r, bvgpu *g, uint32_t kind, const void *cmd, uint32_t len)
{
    worker *w = g->renderer;
    r->g = g;
    r->b = &w->msg;
    r->b->len = 0;
    r->b->failed = 0;
    put32(r->b, 0);  // size, patched
    put32(r->b, kind);
    put32(r->b, len);
    put(r->b, cmd, len);
    r->nblobs_at = r->b->len;
    put32(r->b, 0);
    r->nblobs = 0;
}

// Guest bytes of resource `res` at `offset` (clamped to its backing).
static void blob_guest(request *r, resource *res, uint64_t offset, uint64_t len)
{
    if (!res || offset >= res->backing_size) return;
    if (len > res->backing_size - offset) len = res->backing_size - offset;
    if (!len || len > VGPU_WIRE_MAX_MESSAGE / 2) return;
    put32(r->b, res->id);
    put64(r->b, offset);
    put32(r->b, (uint32_t)len);
    uint32_t at = r->b->len;
    put(r->b, NULL, (uint32_t)len);
    if (r->b->failed) return;
    if (!vgpu_backing_read(r->g, res, offset, r->b->p + at, (uint32_t)len)) memset(r->b->p + at, 0, (size_t)len);
    r->nblobs++;
}

static void blob_attach(request *r, uint32_t id, uint64_t size)
{
    put32(r->b, id);
    put64(r->b, size);
    put32(r->b, 0);
    r->nblobs++;
}

static int io_all(HANDLE h, void *p, uint32_t n, int writing)
{
    uint8_t *b = p;
    while (n) {
        DWORD done = 0;
        BOOL ok = writing ? WriteFile(h, b, n, &done, NULL) : ReadFile(h, b, n, &done, NULL);
        if (!ok || !done) return 0;
        b += done;
        n -= done;
    }
    return 1;
}

// Sends the request, reads the reply into w->reply (status, data, blobs).
static int roundtrip(request *r, uint32_t *status, const uint8_t **data, uint32_t *data_len)
{
    bvgpu *g = r->g;
    worker *w = g->renderer;
    if (w->dead || r->b->failed) return 0;
    memcpy(r->b->p + r->nblobs_at, &r->nblobs, 4);
    uint32_t size = r->b->len - 4;
    memcpy(r->b->p, &size, 4);
    uint32_t rsize;
    if (!io_all(w->to, r->b->p, r->b->len, 1) || !io_all(w->from, &rsize, 4, 0) || rsize < 12 ||
        rsize > VGPU_WIRE_MAX_MESSAGE) {
        vgpu_log(g, "virgl: the renderer worker is gone");
        w->dead = 1;
        return 0;
    }
    w->reply.len = 0;
    put(&w->reply, NULL, rsize);
    if (w->reply.failed || !io_all(w->from, w->reply.p, rsize, 0)) { w->dead = 1; return 0; }
    memcpy(status, w->reply.p, 4);
    memcpy(data_len, w->reply.p + 4, 4);
    if (*data_len > rsize - 12) { w->dead = 1; return 0; }
    *data = w->reply.p + 8;
    // Bytes for the guest.
    uint32_t at = 8 + *data_len, nblobs;
    memcpy(&nblobs, w->reply.p + at, 4);
    at += 4;
    for (uint32_t i = 0; i < nblobs; ++i) {
        uint32_t id, len;
        uint64_t off;
        if (at + 16 > rsize) break;
        memcpy(&id, w->reply.p + at, 4);
        memcpy(&off, w->reply.p + at + 4, 8);
        memcpy(&len, w->reply.p + at + 12, 4);
        at += 16;
        if (len > rsize - at) break;
        resource *res = vgpu_find_resource(g, id);
        if (res && off <= res->backing_size && len <= res->backing_size - off)
            vgpu_backing_write(g, res, off, w->reply.p + at, len);
        at += len;
    }
    return 1;
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

static void error_reply(const uint8_t *req, uint8_t *reply, uint32_t *reply_len, uint32_t type)
{
    const struct virtio_gpu_ctrl_hdr *in = (const void *)req;
    struct virtio_gpu_ctrl_hdr *h = (void *)reply;
    memset(h, 0, sizeof *h);
    h->type = type;
    if (in->flags & VIRTIO_GPU_FLAG_FENCE) { h->flags = VIRTIO_GPU_FLAG_FENCE; h->fence_id = in->fence_id; h->ctx_id = in->ctx_id; }
    *reply_len = sizeof *h;
}

typedef struct upload_ctx { request *r; bvgpu *g; } upload_ctx;
static void stream_upload(void *p, uint32_t res, uint64_t offset, uint64_t len, int upload)
{
    upload_ctx *u = p;
    if (upload) blob_guest(u->r, vgpu_find_resource(u->g, res), offset, len);
}

int vgpu_virgl_command(bvgpu *g, uint32_t type, const uint8_t *req, uint32_t req_len, uint8_t *reply, uint32_t *reply_len)
{
    worker *w = g->renderer;
    if (!w || w->dead) { error_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC); return 1; }
    if (type == VIRTIO_GPU_CMD_RESOURCE_FLUSH) {
        const struct virtio_gpu_resource_flush *f = (const void *)req;
        resource *r = vgpu_find_resource(g, f->resource_id);
        if (r && r->is_3d) vgpu_present_flush(g, r);
        error_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    request rq;
    begin(&rq, g, VGPU_WIRE_COMMAND, req, req_len);
    switch (type) {
    case VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING: {
        resource *r = vgpu_find_resource(g, ((const struct virtio_gpu_resource_attach_backing *)req)->resource_id);
        if (!r || !r->backing_size) { error_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return 1; }
        // Only the worker's shadow, sized as the guest's backing (an INIT
        // message carries the attach blob; its status says whether it took).
        begin(&rq, g, VGPU_WIRE_INIT, NULL, 0);
        blob_attach(&rq, r->id, r->backing_size);
        break;
    }
    case VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D: {
        if (req_len < sizeof(struct virtio_gpu_transfer_host_3d)) break;
        const struct virtio_gpu_transfer_host_3d *t = (const void *)req;
        resource *r = vgpu_find_resource(g, t->resource_id);
        uint64_t n = r ? r->backing_size : 0;
        if (t->stride) {
            uint64_t layers = t->box.d ? t->box.d : 1;
            n = (layers - 1) * (uint64_t)t->layer_stride + (uint64_t)(t->box.h ? t->box.h : 1) * t->stride;
        }
        blob_guest(&rq, r, t->offset, n);
        break;
    }
    case VIRTIO_GPU_CMD_SUBMIT_3D: {
        if (req_len < sizeof(struct virtio_gpu_cmd_submit)) break;
        const struct virtio_gpu_cmd_submit *c = (const void *)req;
        if ((uint64_t)sizeof *c + c->size > req_len) break;
        upload_ctx u = {&rq, g};
        vgpu_wire_stream_ranges((const uint32_t *)(req + sizeof *c), c->size / 4, stream_upload, &u);
        break;
    }
    default:
        break;
    }
    uint32_t status = 1, data_len = 0;
    const uint8_t *data = NULL;
    if (!roundtrip(&rq, &status, &data, &data_len)) { error_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC); return 1; }
    if (type == VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING) {
        error_reply(req, reply, reply_len, status ? VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY : VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    if (data_len < sizeof(struct virtio_gpu_ctrl_hdr) || data_len > VGPU_MAX_REPLY) {
        error_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC);
        return 1;
    }
    memcpy(reply, data, data_len);
    *reply_len = data_len;
    // A 3D resource the guest can bind to scanouts: recorded here too.
    if (type == VIRTIO_GPU_CMD_RESOURCE_CREATE_3D && ((const struct virtio_gpu_ctrl_hdr *)reply)->type == VIRTIO_GPU_RESP_OK_NODATA) {
        const struct virtio_gpu_resource_create_3d *c = (const void *)req;
        resource *r = calloc(1, sizeof *r);
        if (r) {
            r->id = c->resource_id; r->format = c->format; r->width = c->width; r->height = c->height;
            r->is_3d = 1;
            AcquireSRWLockExclusive(&g->res_lock);
            r->next = g->resources[r->id % VGPU_RES_BUCKETS];
            g->resources[r->id % VGPU_RES_BUCKETS] = r;
            ReleaseSRWLockExclusive(&g->res_lock);
        }
    }
    return 1;
}

const uint8_t *vgpu_virgl_cursor(bvgpu *g, uint32_t id, uint32_t *w_out, uint32_t *h_out)
{
    static uint8_t image[256 * 256 * 4];
    request rq;
    if (!g->renderer) return NULL;
    begin(&rq, g, VGPU_WIRE_CURSOR, &id, 4);
    uint32_t status, len;
    const uint8_t *data;
    if (!roundtrip(&rq, &status, &data, &len) || status || len < 8) return NULL;
    uint32_t w, h;
    memcpy(&w, data, 4);
    memcpy(&h, data + 4, 4);
    if (!w || !h || w > 256 || h > 256 || len < 8 + w * h * 4) return NULL;
    memcpy(image, data + 8, (size_t)w * h * 4);
    *w_out = w;
    *h_out = h;
    return image;
}

// The resource's pixels into its BGRA copy (snapshots).
void vgpu_virgl_readback(bvgpu *g, resource *r)
{
    request rq;
    begin(&rq, g, VGPU_WIRE_READBACK, &r->id, 4);
    uint32_t status, len;
    const uint8_t *data;
    if (!roundtrip(&rq, &status, &data, &len) || status || len < 8) return;
    uint32_t w, h;
    memcpy(&w, data, 4);
    memcpy(&h, data + 4, 4);
    if (w != r->width || h != r->height || len < 8 + (uint64_t)w * h * 4) return;
    AcquireSRWLockExclusive(&g->res_lock);
    if (!r->pixels) { r->stride = w * 4; r->pixels = malloc((size_t)r->stride * h); }
    if (r->pixels) memcpy(r->pixels, data + 8, (size_t)w * h * 4);
    ReleaseSRWLockExclusive(&g->res_lock);
}

// Asks the worker to draw the scanout's resource into the shared texture
// (`handle`, already duplicated into the worker).
int vgpu_virgl_present(bvgpu *g, uint32_t res, HANDLE worker_handle, uint32_t w, uint32_t h, uint32_t sx, uint32_t sy)
{
    uint8_t cmd[28];
    uint64_t hv = (uint64_t)(uintptr_t)worker_handle;
    memcpy(cmd, &res, 4); memcpy(cmd + 4, &hv, 8); memcpy(cmd + 12, &w, 4); memcpy(cmd + 16, &h, 4);
    memcpy(cmd + 20, &sx, 4); memcpy(cmd + 24, &sy, 4);
    request rq;
    begin(&rq, g, VGPU_WIRE_PRESENT, cmd, sizeof cmd);
    uint32_t status, len;
    const uint8_t *data;
    return roundtrip(&rq, &status, &data, &len) && !status;
}

HANDLE vgpu_virgl_process(bvgpu *g)
{
    worker *w = g->renderer;
    return w && !w->dead ? w->pi.hProcess : NULL;
}
