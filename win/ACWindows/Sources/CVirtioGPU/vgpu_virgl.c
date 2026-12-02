// The 3D half of the virtio-gpu: VirGL, through virglrenderer on the host's
// OpenGL (WGL) — the Windows counterpart of the macOS worker's
// virglrenderer on ANGLE/Metal. The guest's Mesa virgl driver encodes
// Gallium state; virglrenderer replays it on host GL contexts made here.
//
// virglrenderer is loaded at run time (libvirglrenderer-1.dll with
// libepoxy, from BROMURE_VIRGL_DIR or beside the executable): without it the
// device offers 2D only. Every call runs on the device's worker thread, where
// the contexts are current.
//
// Guest memory is never handed to the renderer: each 3D resource's backing
// is a host shadow buffer, copied from the guest on TRANSFER_TO_HOST_3D and
// back on TRANSFER_FROM_HOST_3D (the macOS worker's immutable-copy rule).
// A scanout of a 3D resource is read back into the resource's BGRA copy on
// RESOURCE_FLUSH, for the presenter.
#define WIN32_LEAN_AND_MEAN
#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vgpu_internal.h"
#include "virtio_gpu_proto.h"

// ---------------------------------------------------------------------------
// virglrenderer's API (virglrenderer.h 1.x), declared here
// ---------------------------------------------------------------------------

struct iovec { void *iov_base; size_t iov_len; };
struct virgl_box { uint32_t x, y, z, w, h, d; };
struct virgl_renderer_gl_ctx_param { int version; bool shared; int major_ver, minor_ver, compat_ctx; };
struct virgl_renderer_callbacks {
    int version;
    void (*write_fence)(void *cookie, uint32_t fence);
    void *(*create_gl_context)(void *cookie, int scanout_idx, struct virgl_renderer_gl_ctx_param *param);
    void (*destroy_gl_context)(void *cookie, void *ctx);
    int (*make_current)(void *cookie, int scanout_idx, void *ctx);
    int (*get_drm_fd)(void *cookie);
    void (*write_context_fence)(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
    int (*get_server_fd)(void *cookie, uint32_t version);
    void *(*get_egl_display)(void *cookie);
};
struct virgl_renderer_resource_create_args {
    uint32_t handle, target, format, bind, width, height, depth, array_size, last_level, nr_samples, flags;
};
struct virgl_renderer_resource_info {
    uint32_t handle, virgl_format, width, height, depth, flags, tex_id, stride;
    int drm_fourcc, fd;
};
enum { VIRGL_LOG_LEVEL_DEBUG, VIRGL_LOG_LEVEL_INFO, VIRGL_LOG_LEVEL_WARNING, VIRGL_LOG_LEVEL_ERROR };

#define VIRGL_API(X) \
    X(int, virgl_renderer_init, (void *, int, struct virgl_renderer_callbacks *)) \
    X(void, virgl_renderer_poll, (void)) \
    X(void, virgl_renderer_cleanup, (void *)) \
    X(void, virgl_renderer_reset, (void)) \
    X(void, virgl_renderer_get_cap_set, (uint32_t, uint32_t *, uint32_t *)) \
    X(void, virgl_renderer_fill_caps, (uint32_t, uint32_t, void *)) \
    X(int, virgl_renderer_context_create, (uint32_t, uint32_t, const char *)) \
    X(void, virgl_renderer_context_destroy, (uint32_t)) \
    X(void, virgl_renderer_ctx_attach_resource, (int, int)) \
    X(void, virgl_renderer_ctx_detach_resource, (int, int)) \
    X(int, virgl_renderer_resource_create, (struct virgl_renderer_resource_create_args *, struct iovec *, uint32_t)) \
    X(void, virgl_renderer_resource_unref, (uint32_t)) \
    X(int, virgl_renderer_resource_attach_iov, (int, struct iovec *, int)) \
    X(void, virgl_renderer_resource_detach_iov, (int, struct iovec **, int *)) \
    X(int, virgl_renderer_resource_get_info, (int, struct virgl_renderer_resource_info *)) \
    X(int, virgl_renderer_submit_cmd, (void *, int, int)) \
    X(int, virgl_renderer_transfer_read_iov, (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, struct virgl_box *, uint64_t, struct iovec *, int)) \
    X(int, virgl_renderer_transfer_write_iov, (uint32_t, uint32_t, int, uint32_t, uint32_t, struct virgl_box *, uint64_t, struct iovec *, unsigned)) \
    X(int, virgl_renderer_create_fence, (int, uint32_t)) \
    X(void *, virgl_renderer_get_cursor_data, (uint32_t, uint32_t *, uint32_t *)) \
    X(void, virgl_set_log_callback, (void (*)(int, const char *, void *), void *, void (*)(void *)))

#define DECLARE(ret, name, args) static ret (*p_##name) args;
VIRGL_API(DECLARE)

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

// virglrenderer keeps the iovec array it's given (not a copy): it lives here.
typedef struct shadow { uint32_t id; uint8_t *data; uint64_t size; struct iovec iov; struct shadow *next; } shadow;

typedef struct virgl_state {
    int initialized, failed;
    HWND window;
    HDC dc;
    HGLRC root;
    volatile uint32_t last_fence;
    shadow *shadows[VGPU_RES_BUCKETS];
} virgl_state;

static HMODULE g_lib;
static bvgpu *g_log_target;

// ---------------------------------------------------------------------------
// Loading
// ---------------------------------------------------------------------------

static int load_library(bvgpu *g)
{
    if (g_lib) return 1;
    wchar_t dir[MAX_PATH] = {0};
    DWORD n = GetEnvironmentVariableW(L"BROMURE_VIRGL_DIR", dir, MAX_PATH);
    if (!n || n >= MAX_PATH) {
        GetModuleFileNameW(NULL, dir, MAX_PATH);
        wchar_t *slash = wcsrchr(dir, L'\\');
        if (slash) *slash = 0;
    }
    wchar_t path[MAX_PATH];
    _snwprintf(path, MAX_PATH, L"%ls\\libvirglrenderer-1.dll", dir);
    // Its dependencies (libepoxy, the MinGW runtime) from the same directory.
    g_lib = LoadLibraryExW(path, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!g_lib) {
        vgpu_log(g, "virgl: %ls not loaded (%lu): 2D only", path, GetLastError());
        return 0;
    }
#define RESOLVE(ret, name, args) \
    p_##name = (ret(*) args)(void *)GetProcAddress(g_lib, #name); \
    if (!p_##name) { vgpu_log(g, "virgl: no " #name); FreeLibrary(g_lib); g_lib = NULL; return 0; }
    VIRGL_API(RESOLVE)
    vgpu_log(g, "virgl: loaded %ls", path);
    return 1;
}

int vgpu_virgl_available(bvgpu *g)
{
    if (!load_library(g)) return 0;
    if (!g->renderer) g->renderer = calloc(1, sizeof(virgl_state));
    return g->renderer != NULL;
}

// ---------------------------------------------------------------------------
// WGL
// ---------------------------------------------------------------------------

#define WGL_CONTEXT_MAJOR_VERSION_ARB 0x2091
#define WGL_CONTEXT_MINOR_VERSION_ARB 0x2092
#define WGL_CONTEXT_FLAGS_ARB 0x2094
#define WGL_CONTEXT_PROFILE_MASK_ARB 0x9126
#define WGL_CONTEXT_CORE_PROFILE_BIT_ARB 0x0001
#define WGL_CONTEXT_COMPATIBILITY_PROFILE_BIT_ARB 0x0002
typedef HGLRC(WINAPI *PFNWGLCREATECONTEXTATTRIBSARBPROC)(HDC, HGLRC, const int *);
static PFNWGLCREATECONTEXTATTRIBSARBPROC p_wglCreateContextAttribsARB;
static void *(WINAPI *p_glFenceSync)(unsigned, unsigned);
static void (WINAPI *p_glWaitSync)(void *, unsigned, unsigned long long);
static void (WINAPI *p_glDeleteSync)(void *);
static void (WINAPI *p_glFlush)(void);
static int (WINAPI *p_wglSwapIntervalEXT)(int);

static HGLRC create_context(virgl_state *s, HGLRC share, int major, int minor, int compat)
{
    static int force_compat = -1;
    if (force_compat < 0) force_compat = getenv("BROMURE_VIRGL_COMPAT") != NULL;
    if (force_compat) compat = 1;
    int attribs[] = {
        WGL_CONTEXT_MAJOR_VERSION_ARB, major, WGL_CONTEXT_MINOR_VERSION_ARB, minor,
        WGL_CONTEXT_PROFILE_MASK_ARB, compat ? WGL_CONTEXT_COMPATIBILITY_PROFILE_BIT_ARB : WGL_CONTEXT_CORE_PROFILE_BIT_ARB,
        0,
    };
    return p_wglCreateContextAttribsARB(s->dc, share, attribs);
}

static int init_wgl(bvgpu *g, virgl_state *s)
{
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"BromureVirglHidden";
    RegisterClassW(&wc);
    s->window = CreateWindowW(wc.lpszClassName, L"", WS_POPUP, 0, 0, 1, 1, NULL, NULL, wc.hInstance, NULL);
    if (!s->window) { vgpu_log(g, "virgl: hidden window failed"); return 0; }
    s->dc = GetDC(s->window);
    PIXELFORMATDESCRIPTOR pfd = {sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER,
                                 PFD_TYPE_RGBA, 32, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 24, 8, 0, PFD_MAIN_PLANE};
    int pf = ChoosePixelFormat(s->dc, &pfd);
    if (!pf || !SetPixelFormat(s->dc, pf, &pfd)) { vgpu_log(g, "virgl: pixel format failed"); return 0; }
    HGLRC dummy = wglCreateContext(s->dc);
    if (!dummy || !wglMakeCurrent(s->dc, dummy)) { vgpu_log(g, "virgl: no OpenGL"); return 0; }
    p_wglCreateContextAttribsARB = (PFNWGLCREATECONTEXTATTRIBSARBPROC)(void *)wglGetProcAddress("wglCreateContextAttribsARB");
    if (!p_wglCreateContextAttribsARB) { vgpu_log(g, "virgl: no wglCreateContextAttribsARB"); return 0; }
    // The root every renderer context shares objects with: the newest core
    // profile the driver gives.
    static const int versions[][2] = {{4, 6}, {4, 5}, {4, 3}, {4, 0}, {3, 3}};
    for (unsigned i = 0; i < sizeof versions / sizeof versions[0] && !s->root; ++i)
        s->root = create_context(s, NULL, versions[i][0], versions[i][1], 0);
    wglMakeCurrent(NULL, NULL);
    wglDeleteContext(dummy);
    if (!s->root || !wglMakeCurrent(s->dc, s->root)) { vgpu_log(g, "virgl: no core OpenGL context"); return 0; }
    typedef const unsigned char *(WINAPI *GetString)(unsigned);
    GetString gs = (GetString)(void *)GetProcAddress(GetModuleHandleW(L"opengl32.dll"), "glGetString");
    if (gs) vgpu_log(g, "virgl: host OpenGL %s on %s", gs(0x1F02), gs(0x1F01));
    p_glFenceSync = (void *(WINAPI *)(unsigned, unsigned))(void *)wglGetProcAddress("glFenceSync");
    p_glWaitSync = (void (WINAPI *)(void *, unsigned, unsigned long long))(void *)wglGetProcAddress("glWaitSync");
    p_glDeleteSync = (void (WINAPI *)(void *))(void *)wglGetProcAddress("glDeleteSync");
    p_glFlush = (void (WINAPI *)(void))(void *)GetProcAddress(GetModuleHandleW(L"opengl32.dll"), "glFlush");
    p_wglSwapIntervalEXT = (int (WINAPI *)(int))(void *)wglGetProcAddress("wglSwapIntervalEXT");
    return 1;
}

static void *cb_create_context(void *cookie, int scanout, struct virgl_renderer_gl_ctx_param *p)
{
    bvgpu *g = cookie;
    virgl_state *s = g->renderer;
    (void)scanout;
    // One share group for all: virglrenderer creates objects in its context
    // 0 and uses them in the guest's contexts.
    HGLRC c = create_context(s, s->root, p->major_ver, p->minor_ver, p->compat_ctx);
    if (!c) vgpu_log(g, "virgl: context %d.%d%s refused", p->major_ver, p->minor_ver, p->compat_ctx ? " compat" : "");
    return c;
}

static void cb_destroy_context(void *cookie, void *ctx)
{
    (void)cookie;
    if (wglGetCurrentContext() == ctx) wglMakeCurrent(NULL, NULL);
    wglDeleteContext(ctx);
}

static int cb_make_current(void *cookie, int scanout, void *ctx)
{
    bvgpu *g = cookie;
    virgl_state *s = g->renderer;
    (void)scanout;
    return wglMakeCurrent(s->dc, ctx) ? 0 : -1;
}

static void cb_write_fence(void *cookie, uint32_t fence)
{
    bvgpu *g = cookie;
    virgl_state *s = g->renderer;
    s->last_fence = fence;
}

static void cb_log(int level, const char *message, void *user)
{
    (void)user;
    if (level < VIRGL_LOG_LEVEL_WARNING) return;
    char line[400];
    snprintf(line, sizeof line, "virgl: %s", message);
    size_t n = strlen(line);
    while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
    vgpu_log(g_log_target, "%s", line);
}

static struct virgl_renderer_callbacks g_callbacks = {
    .version = 1,
    .write_fence = cb_write_fence,
    .create_gl_context = cb_create_context,
    .destroy_gl_context = cb_destroy_context,
    .make_current = cb_make_current,
};

static int ensure_initialized(bvgpu *g)
{
    virgl_state *s = g->renderer;
    if (!s || s->failed) return 0;
    if (s->initialized) return 1;
    g_log_target = g;
    p_virgl_set_log_callback(cb_log, NULL, NULL);
    if (!init_wgl(g, s)) { s->failed = 1; return 0; }
    int rc = p_virgl_renderer_init(g, 0, &g_callbacks);
    if (rc) {
        vgpu_log(g, "virgl: init failed (%d)", rc);
        s->failed = 1;
        return 0;
    }
    s->initialized = 1;
    uint32_t v, size;
    p_virgl_renderer_get_cap_set(2, &v, &size);
    vgpu_log(g, "virgl: renderer up (capset 2 v%u, %u bytes)", v, size);
    return 1;
}

void vgpu_virgl_shutdown(bvgpu *g)
{
    virgl_state *s = g->renderer;
    if (!s) return;
    if (s->initialized) p_virgl_renderer_cleanup(g);
    for (unsigned i = 0; i < VGPU_RES_BUCKETS; ++i) {
        shadow *sh = s->shadows[i];
        while (sh) { shadow *n = sh->next; free(sh->data); free(sh); sh = n; }
    }
    if (s->root) { wglMakeCurrent(NULL, NULL); wglDeleteContext(s->root); }
    if (s->window) { ReleaseDC(s->window, s->dc); DestroyWindow(s->window); }
    free(s);
    g->renderer = NULL;
}

void vgpu_poll(bvgpu *g)
{
    virgl_state *s = g->renderer;
    if (s && s->initialized) p_virgl_renderer_poll();
}

// ---------------------------------------------------------------------------
// Shadows (the 3D resources' host-side backing)
// ---------------------------------------------------------------------------

static shadow *find_shadow(virgl_state *s, uint32_t id)
{
    for (shadow *sh = s->shadows[id % VGPU_RES_BUCKETS]; sh; sh = sh->next)
        if (sh->id == id) return sh;
    return NULL;
}

static void drop_shadow(virgl_state *s, uint32_t id)
{
    shadow **p = &s->shadows[id % VGPU_RES_BUCKETS];
    while (*p) {
        if ((*p)->id == id) { shadow *sh = *p; *p = sh->next; free(sh->data); free(sh); return; }
        p = &(*p)->next;
    }
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

static void hdr_reply(const uint8_t *req, uint8_t *reply, uint32_t *reply_len, uint32_t type)
{
    const struct virtio_gpu_ctrl_hdr *in = (const void *)req;
    struct virtio_gpu_ctrl_hdr *h = (void *)reply;
    memset(h, 0, sizeof *h);
    h->type = type;
    if (in->flags & VIRTIO_GPU_FLAG_FENCE) {
        h->flags = VIRTIO_GPU_FLAG_FENCE;
        h->fence_id = in->fence_id;
        h->ctx_id = in->ctx_id;
    }
    *reply_len = sizeof *h;
}

// A fenced command's reply waits until the host GPU has done the work.
static void wait_fence(bvgpu *g, const struct virtio_gpu_ctrl_hdr *h)
{
    virgl_state *s = g->renderer;
    if (!(h->flags & VIRTIO_GPU_FLAG_FENCE)) return;
    static uint32_t token;
    uint32_t t = ++token;
    if (p_virgl_renderer_create_fence((int)t, h->ctx_id)) return;
    ULONGLONG start = GetTickCount64();
    for (;;) {
        p_virgl_renderer_poll();
        if ((int32_t)(s->last_fence - t) >= 0) return;
        if (GetTickCount64() - start > 10000) { vgpu_log(g, "virgl: fence %u timed out", t); return; }
        SwitchToThread();
    }
}

static uint64_t transfer_extent(const struct virtio_gpu_transfer_host_3d *t, uint64_t avail)
{
    uint64_t n;
    if (t->stride) {
        uint64_t layers = t->box.d ? t->box.d : 1;
        n = (layers - 1) * (uint64_t)t->layer_stride + (uint64_t)(t->box.h ? t->box.h : 1) * t->stride;
    } else {
        n = avail;  // buffers and unknown layouts: the rest of the backing
    }
    return n < avail ? n : avail;
}

static uint32_t virgl_to_bgra_swap(uint32_t format)
{
    // virgl formats: 1 B8G8R8A8, 2 B8G8R8X8 (as BGRA); 67/68/121/134 RGB order.
    return format == 67 || format == 68 || format == 121 || format == 134;
}

// The scanout's pixels, read back into the resource's BGRA copy.
static void readback(bvgpu *g, resource *r)
{
    struct virgl_renderer_resource_info info;
    if (p_virgl_renderer_resource_get_info((int)r->id, &info)) return;
    if (!r->pixels) {
        r->stride = r->width * 4;
        r->pixels = calloc((size_t)r->stride, r->height);
        if (!r->pixels) return;
    }
    struct virgl_box box = {0, 0, 0, r->width, r->height, 1};
    struct iovec iov = {r->pixels, (size_t)r->stride * r->height};
    AcquireSRWLockExclusive(&g->res_lock);
    int rc = p_virgl_renderer_transfer_read_iov(r->id, 0, 0, r->stride, 0, &box, 0, &iov, 1);
    if (!rc && virgl_to_bgra_swap(info.virgl_format)) {
        uint8_t *p = r->pixels;
        for (size_t i = 0; i < (size_t)r->width * r->height; ++i, p += 4) { uint8_t t = p[0]; p[0] = p[2]; p[2] = t; }
    }
    // virglrenderer's readback is top-down already, unless the resource is
    // flagged with its origin at the top (then GL's rows are reversed).
    if (!rc && (info.flags & 1)) {
        uint8_t *tmp = malloc(r->stride);
        if (tmp) {
            for (uint32_t y = 0; y < r->height / 2; ++y) {
                uint8_t *a = r->pixels + (size_t)y * r->stride, *b = r->pixels + (size_t)(r->height - 1 - y) * r->stride;
                memcpy(tmp, a, r->stride); memcpy(a, b, r->stride); memcpy(b, tmp, r->stride);
            }
            free(tmp);
        }
    }
    ReleaseSRWLockExclusive(&g->res_lock);
    if (rc) vgpu_log(g, "virgl: scanout readback of %u failed (%d)", r->id, rc);
}

// The guest's latest bytes for the transfers a command stream does from
// guest memory (on Linux the renderer reads the guest's pages directly;
// here they're shadows): TRANSFER3D to the host (43: res, level, usage,
// stride, layer_stride, x, y, z, w, h, d, data_offset, direction) reads the
// resource's own backing; COPY_TRANSFER3D (45: ..., src_res, src_offset,
// synchronized) a staging resource's.
static void sync_range(bvgpu *g, uint32_t id, uint64_t offset, uint64_t len)
{
    virgl_state *s = g->renderer;
    resource *r = vgpu_find_resource(g, id);
    shadow *sh = r ? find_shadow(s, id) : NULL;
    if (!sh || offset >= sh->size) return;
    if (len > sh->size - offset) len = sh->size - offset;
    if (len) vgpu_backing_read(g, r, offset, sh->data + offset, (uint32_t)len);
}

static uint64_t box_bytes(const uint32_t *t)
{
    uint64_t stride = t[3], layer = t[4], w = t[8], h = t[9] ? t[9] : 1, d = t[10] ? t[10] : 1;
    if (!stride) return w * h * d * 16;  // the format's size isn't known here: generous
    return (d - 1) * layer + h * stride;
}

static void sync_stream_uploads(bvgpu *g, const uint32_t *w, uint32_t nw)
{
    for (uint32_t i = 0; i < nw;) {
        uint32_t op = w[i] & 0xff, len = w[i] >> 16;
        if (i + len >= nw) break;
        const uint32_t *t = w + i + 1;
        if (op == 43 && len >= 13 && t[12] == 1) sync_range(g, t[0], t[11], box_bytes(t));
        else if (op == 45 && len >= 13) sync_range(g, t[11], t[12], box_bytes(t));
        i += len + 1;
    }
}

// After the submit, transfers from the host (43 with direction 2) back to
// the guest's pages.
static void sync_stream_downloads(bvgpu *g, const uint32_t *w, uint32_t nw)
{
    virgl_state *s = g->renderer;
    for (uint32_t i = 0; i < nw;) {
        uint32_t op = w[i] & 0xff, len = w[i] >> 16;
        if (i + len >= nw) break;
        const uint32_t *t = w + i + 1;
        if (op == 43 && len >= 13 && t[12] == 2) {
            resource *r = vgpu_find_resource(g, t[0]);
            shadow *sh = r ? find_shadow(s, t[0]) : NULL;
            uint64_t off = t[11], n = box_bytes(t);
            if (sh && off < sh->size) {
                if (n > sh->size - off) n = sh->size - off;
                vgpu_backing_write(g, r, off, sh->data + off, (uint32_t)n);
            }
        }
        i += len + 1;
    }
}

int vgpu_virgl_command(bvgpu *g, uint32_t type, const uint8_t *req, uint32_t req_len, uint8_t *reply, uint32_t *reply_len)
{
    virgl_state *s = g->renderer;
    const struct virtio_gpu_ctrl_hdr *h = (const void *)req;
    if (!ensure_initialized(g)) { hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC); return 1; }
#define NEED3(T) do { if (req_len < sizeof(T)) { hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return 1; } } while (0)
    switch (type) {
    case VIRTIO_GPU_CMD_GET_CAPSET_INFO: {
        NEED3(struct virtio_gpu_get_capset_info);
        const struct virtio_gpu_get_capset_info *c = (const void *)req;
        struct virtio_gpu_resp_capset_info *r = (void *)reply;
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_CAPSET_INFO);
        uint32_t id = c->capset_index == 0 ? 1 : c->capset_index == 1 ? 2 : 0, v = 0, size = 0;
        if (id) p_virgl_renderer_get_cap_set(id, &v, &size);
        r->capset_id = id;
        r->capset_max_version = v;
        r->capset_max_size = size;
        r->padding = 0;
        *reply_len = sizeof *r;
        return 1;
    }
    case VIRTIO_GPU_CMD_GET_CAPSET: {
        NEED3(struct virtio_gpu_get_capset);
        const struct virtio_gpu_get_capset *c = (const void *)req;
        uint32_t v = 0, size = 0;
        p_virgl_renderer_get_cap_set(c->capset_id, &v, &size);
        if (!size || c->capset_version > v || sizeof(struct virtio_gpu_ctrl_hdr) + size > VGPU_MAX_REPLY) {
            hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
            return 1;
        }
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_CAPSET);
        memset(reply + sizeof(struct virtio_gpu_ctrl_hdr), 0, size);
        p_virgl_renderer_fill_caps(c->capset_id, c->capset_version, reply + sizeof(struct virtio_gpu_ctrl_hdr));
        *reply_len = (uint32_t)sizeof(struct virtio_gpu_ctrl_hdr) + size;
        return 1;
    }
    case VIRTIO_GPU_CMD_CTX_CREATE: {
        NEED3(struct virtio_gpu_ctx_create);
        const struct virtio_gpu_ctx_create *c = (const void *)req;
        uint32_t nlen = c->nlen < 64 ? c->nlen : 63;
        char name[64];
        memcpy(name, c->debug_name, nlen);
        name[nlen] = 0;
        int rc = p_virgl_renderer_context_create(h->ctx_id, nlen, name);
        vgpu_log(g, "virgl: context %u (%s)%s", h->ctx_id, name, rc ? " refused" : "");
        hdr_reply(req, reply, reply_len, rc ? VIRTIO_GPU_RESP_ERR_UNSPEC : VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_CTX_DESTROY:
        p_virgl_renderer_context_destroy(h->ctx_id);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    case VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE:
    case VIRTIO_GPU_CMD_CTX_DETACH_RESOURCE: {
        NEED3(struct virtio_gpu_ctx_resource);
        const struct virtio_gpu_ctx_resource *c = (const void *)req;
        if (type == VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE) p_virgl_renderer_ctx_attach_resource((int)h->ctx_id, (int)c->resource_id);
        else p_virgl_renderer_ctx_detach_resource((int)h->ctx_id, (int)c->resource_id);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_RESOURCE_CREATE_3D: {
        NEED3(struct virtio_gpu_resource_create_3d);
        const struct virtio_gpu_resource_create_3d *c = (const void *)req;
        // Buffers (target 0) measure width in bytes; textures in texels.
        int buffer = c->target == 0;
        if (!c->resource_id || vgpu_find_resource(g, c->resource_id) ||
            (buffer ? c->width > (256u << 20) || c->height > 1 : c->width > 16384 || c->height > 16384) ||
            c->depth > 2048 || c->array_size > 2048) {
            vgpu_log(g, "virgl: resource %u refused (target %u format %u %ux%ux%u, %u layers)", c->resource_id,
                     c->target, c->format, c->width, c->height, c->depth, c->array_size);
            hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
            return 1;
        }
        struct virgl_renderer_resource_create_args a = {c->resource_id, c->target, c->format, c->bind, c->width,
                                                        c->height, c->depth, c->array_size, c->last_level,
                                                        c->nr_samples, c->flags};
        int rc = p_virgl_renderer_resource_create(&a, NULL, 0);
        if (getenv("BROMURE_VGPU_TRACE"))
            vgpu_log(g, "virgl: create %u target %u format %u bind %#x %ux%ux%u layers %u levels %u samples %u flags %#x -> %d",
                     c->resource_id, c->target, c->format, c->bind, c->width, c->height, c->depth, c->array_size,
                     c->last_level, c->nr_samples, c->flags, rc);
        if (rc) { hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC); return 1; }
        resource *r = calloc(1, sizeof *r);
        if (!r) { p_virgl_renderer_resource_unref(c->resource_id); hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY); return 1; }
        r->id = c->resource_id; r->format = c->format; r->width = c->width; r->height = c->height;
        r->is_3d = 1;
        struct virgl_renderer_resource_info info;
        if (!p_virgl_renderer_resource_get_info((int)r->id, &info)) { r->tex_id = info.tex_id; r->y0top = info.flags & 1; }
        AcquireSRWLockExclusive(&g->res_lock);
        r->next = g->resources[r->id % VGPU_RES_BUCKETS];
        g->resources[r->id % VGPU_RES_BUCKETS] = r;
        ReleaseSRWLockExclusive(&g->res_lock);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING: {
        // vgpu_cmd.c recorded the guest entries; the renderer gets a shadow.
        const struct virtio_gpu_resource_attach_backing *a = (const void *)req;
        resource *r = vgpu_find_resource(g, a->resource_id);
        if (!r || !r->backing_size || r->backing_size > (1ull << 30)) { hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return 1; }
        if (find_shadow(s, r->id)) {
            struct iovec *old = NULL;
            int n = 0;
            p_virgl_renderer_resource_detach_iov((int)r->id, &old, &n);
            drop_shadow(s, r->id);
        }
        shadow *sh = calloc(1, sizeof *sh);
        if (sh) sh->data = calloc(1, (size_t)r->backing_size);
        if (!sh || !sh->data) { free(sh); hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY); return 1; }
        sh->id = r->id;
        sh->size = r->backing_size;
        sh->next = s->shadows[r->id % VGPU_RES_BUCKETS];
        s->shadows[r->id % VGPU_RES_BUCKETS] = sh;
        sh->iov.iov_base = sh->data;
        sh->iov.iov_len = (size_t)sh->size;
        p_virgl_renderer_resource_attach_iov((int)r->id, &sh->iov, 1);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_RESOURCE_DETACH_BACKING: {
        const struct virtio_gpu_resource_detach_backing *d = (const void *)req;
        struct iovec *iov = NULL;
        int n = 0;
        p_virgl_renderer_resource_detach_iov((int)d->resource_id, &iov, &n);
        drop_shadow(s, d->resource_id);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_RESOURCE_UNREF: {
        const struct virtio_gpu_resource_unref *u = (const void *)req;
        struct iovec *iov = NULL;
        int n = 0;
        p_virgl_renderer_resource_detach_iov((int)u->resource_id, &iov, &n);
        p_virgl_renderer_resource_unref(u->resource_id);
        drop_shadow(s, u->resource_id);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D:
    case VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D: {
        NEED3(struct virtio_gpu_transfer_host_3d);
        const struct virtio_gpu_transfer_host_3d *t = (const void *)req;
        resource *r = vgpu_find_resource(g, t->resource_id);
        shadow *sh = r ? find_shadow(s, t->resource_id) : NULL;
        if (!r || !sh || t->offset > sh->size) { hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return 1; }
        uint64_t n = transfer_extent(t, sh->size - t->offset);
        struct virgl_box box = {t->box.x, t->box.y, t->box.z, t->box.w, t->box.h, t->box.d};
        int rc;
        if (type == VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D) {
            if (n && !vgpu_backing_read(g, r, t->offset, sh->data + t->offset, (uint32_t)n)) {
                hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
                return 1;
            }
            rc = p_virgl_renderer_transfer_write_iov(t->resource_id, h->ctx_id, (int)t->level, t->stride,
                                                     t->layer_stride, &box, t->offset, NULL, 0);
        } else {
            rc = p_virgl_renderer_transfer_read_iov(t->resource_id, h->ctx_id, t->level, t->stride, t->layer_stride,
                                                    &box, t->offset, NULL, 0);
            if (!rc) wait_fence(g, h);
            if (!rc && n && !vgpu_backing_write(g, r, t->offset, sh->data + t->offset, (uint32_t)n)) rc = -1;
        }
        if (rc == 0 && type == VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D) wait_fence(g, h);
        hdr_reply(req, reply, reply_len, rc ? VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER : VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_SUBMIT_3D: {
        NEED3(struct virtio_gpu_cmd_submit);
        const struct virtio_gpu_cmd_submit *c = (const void *)req;
        if ((uint64_t)sizeof *c + c->size > req_len || (c->size & 3)) {
            hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
            return 1;
        }
        sync_stream_uploads(g, (const uint32_t *)(req + sizeof *c), c->size / 4);
        if (getenv("BROMURE_VGPU_TRACE")) {
            // The transfers in the stream (VIRGL_CCMD_TRANSFER3D 43, COPY_TRANSFER3D 45).
            const uint32_t *w = (const uint32_t *)(req + sizeof *c);
            uint32_t nw = c->size / 4;
            for (uint32_t i = 0; i < nw;) {
                uint32_t op = w[i] & 0xff, len = w[i] >> 16;
                if ((op == 43 || op == 45) && i + len < nw) {
                    char line[300];
                    int o = snprintf(line, sizeof line, "virgl: stream op %u:", op);
                    for (uint32_t k = 1; k <= len && k <= 16 && o < (int)sizeof line - 12; ++k) o += snprintf(line + o, sizeof line - o, " %u", w[i + k]);
                    vgpu_log(g, "%s", line);
                }
                i += len + 1;
            }
        }
        int rc = p_virgl_renderer_submit_cmd((void *)(req + sizeof *c), (int)h->ctx_id, (int)(c->size / 4));
        if (!rc) wait_fence(g, h);
        if (!rc) sync_stream_downloads(g, (const uint32_t *)(req + sizeof *c), c->size / 4);
        hdr_reply(req, reply, reply_len, rc ? VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER : VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    case VIRTIO_GPU_CMD_RESOURCE_FLUSH: {
        const struct virtio_gpu_resource_flush *f = (const void *)req;
        resource *r = vgpu_find_resource(g, f->resource_id);
        if (r && r->is_3d) {
            if (g->gl_presenting && p_glFenceSync) {
                // The presenter waits on this before sampling the texture.
                void *fence = p_glFenceSync(0x9117 /* GL_SYNC_GPU_COMMANDS_COMPLETE */, 0);
                p_glFlush();
                void *old = InterlockedExchangePointer(&g->scanout_fence, fence);
                if (old) p_glDeleteSync(old);
            }
            if (!g->gl_presenting || g->want_readback) { readback(g, r); g->want_readback = 0; }
        }
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return 1;
    }
    default:
        vgpu_log(g, "virgl: unsupported command %#x", type);
        hdr_reply(req, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC);
        return 1;
    }
}

// The cursor image of a 3D resource (64x64 BGRA), or NULL.
const uint8_t *vgpu_virgl_cursor(bvgpu *g, uint32_t id, uint32_t *w, uint32_t *h)
{
    virgl_state *s = g->renderer;
    if (!s || !s->initialized) return NULL;
    return p_virgl_renderer_get_cursor_data(id, w, h);
}

// ---------------------------------------------------------------------------
// Presentation: a 3D scanout drawn from the renderer's own texture into the
// window, on the window's thread with a context in the renderer's share
// group (macOS presents the worker's Metal textures the same way). No pixel
// leaves the GPU.
// ---------------------------------------------------------------------------

#define GL_TEXTURE_2D 0x0DE1
#define GL_QUADS 0x0007
#define GL_COLOR_BUFFER_BIT 0x00004000
#define GL_TEXTURE_MIN_FILTER 0x2801
#define GL_TEXTURE_MAG_FILTER 0x2800
#define GL_LINEAR 0x2601
#define GL_NEAREST 0x2600
#define GL_TIMEOUT_IGNORED 0xFFFFFFFFFFFFFFFFull

typedef struct presenter { HWND hwnd; HDC dc; HGLRC ctx; int failed; } presenter;
static presenter g_presenter;

static void (WINAPI *gl_Viewport)(int, int, int, int);
static void (WINAPI *gl_ClearColor)(float, float, float, float);
static void (WINAPI *gl_Clear)(unsigned);
static void (WINAPI *gl_Enable)(unsigned);
static void (WINAPI *gl_Disable)(unsigned);
static void (WINAPI *gl_BindTexture)(unsigned, unsigned);
static void (WINAPI *gl_TexParameteri)(unsigned, unsigned, int);
static void (WINAPI *gl_Begin)(unsigned);
static void (WINAPI *gl_End)(void);
static void (WINAPI *gl_TexCoord2f)(float, float);
static void (WINAPI *gl_Vertex2f)(float, float);
static void (WINAPI *gl_Color4f)(float, float, float, float);
static void (WINAPI *gl_LoadIdentity)(void);
static void (WINAPI *gl_MatrixMode)(unsigned);

static int presenter_ready(bvgpu *g, HWND hwnd)
{
    virgl_state *s = g->renderer;
    presenter *p = &g_presenter;
    if (p->failed) return 0;
    if (p->hwnd == hwnd && p->ctx) return wglMakeCurrent(p->dc, p->ctx);
    HMODULE gl = GetModuleHandleW(L"opengl32.dll");
#define GLF(var, name) *(FARPROC *)&var = GetProcAddress(gl, name)
    GLF(gl_Viewport, "glViewport"); GLF(gl_ClearColor, "glClearColor"); GLF(gl_Clear, "glClear");
    GLF(gl_Enable, "glEnable"); GLF(gl_Disable, "glDisable"); GLF(gl_BindTexture, "glBindTexture");
    GLF(gl_TexParameteri, "glTexParameteri"); GLF(gl_Begin, "glBegin"); GLF(gl_End, "glEnd");
    GLF(gl_TexCoord2f, "glTexCoord2f"); GLF(gl_Vertex2f, "glVertex2f"); GLF(gl_Color4f, "glColor4f");
    GLF(gl_LoadIdentity, "glLoadIdentity"); GLF(gl_MatrixMode, "glMatrixMode");
    p->hwnd = hwnd;
    p->dc = GetDC(hwnd);
    PIXELFORMATDESCRIPTOR pfd = {sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER,
                                 PFD_TYPE_RGBA, 32, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 24, 8, 0, PFD_MAIN_PLANE};
    int pf = ChoosePixelFormat(p->dc, &pfd);
    if (!pf || !SetPixelFormat(p->dc, pf, &pfd)) { vgpu_log(g, "present: pixel format failed"); p->failed = 1; return 0; }
    // A compatibility context (fixed-function drawing), sharing the
    // renderer's objects.
    p->ctx = create_context(s, s->root, 3, 0, 1);
    if (!p->ctx || !wglMakeCurrent(p->dc, p->ctx)) { vgpu_log(g, "present: no shared context"); p->failed = 1; return 0; }
    if (p_wglSwapIntervalEXT) p_wglSwapIntervalEXT(0);
    vgpu_log(g, "present: drawing 3D scanouts from the GPU");
    return 1;
}

int bvgpu_present(bvgpu *g, void *hwnd_, uint32_t cw, uint32_t ch)
{
    virgl_state *s = g->renderer;
    if (!s || !s->initialized || !cw || !ch) return 0;
    HWND hwnd = hwnd_;
    AcquireSRWLockShared(&g->res_lock);
    scanout *so = &g->scanouts[0];
    resource *r = so->resource_id ? vgpu_find_resource(g, so->resource_id) : NULL;
    if (!r || !r->is_3d || !r->tex_id) {
        ReleaseSRWLockShared(&g->res_lock);
        return 0;
    }
    if (!presenter_ready(g, hwnd)) {
        ReleaseSRWLockShared(&g->res_lock);
        g->gl_presenting = 0;
        return 0;
    }
    g->gl_presenting = 1;
    void *fence = InterlockedExchangePointer(&g->scanout_fence, NULL);
    if (fence) { p_glWaitSync(fence, 0, GL_TIMEOUT_IGNORED); p_glDeleteSync(fence); }
    gl_Viewport(0, 0, (int)cw, (int)ch);
    gl_ClearColor(0, 0, 0, 1);
    gl_Clear(GL_COLOR_BUFFER_BIT);
    gl_MatrixMode(0x1701 /* GL_PROJECTION */); gl_LoadIdentity();
    gl_MatrixMode(0x1700 /* GL_MODELVIEW */); gl_LoadIdentity();
    gl_Enable(GL_TEXTURE_2D);
    gl_BindTexture(GL_TEXTURE_2D, r->tex_id);
    int scaled = cw != so->rect.width || ch != so->rect.height;
    gl_TexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, scaled ? GL_LINEAR : GL_NEAREST);
    gl_TexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, scaled ? GL_LINEAR : GL_NEAREST);
    // The scanout's crop of the texture; row 0 is the picture's top unless
    // the resource is flagged otherwise.
    float u0 = (float)so->rect.x / r->width, u1 = (float)(so->rect.x + so->rect.width) / r->width;
    float v0 = (float)so->rect.y / r->height, v1 = (float)(so->rect.y + so->rect.height) / r->height;
    if (r->y0top) { float t = 1 - v0; v0 = 1 - v1; v1 = t; float tmp = v0; v0 = v1; v1 = tmp; }
    gl_Color4f(1, 1, 1, 1);
    gl_Begin(GL_QUADS);
    gl_TexCoord2f(u0, v0); gl_Vertex2f(-1, 1);
    gl_TexCoord2f(u1, v0); gl_Vertex2f(1, 1);
    gl_TexCoord2f(u1, v1); gl_Vertex2f(1, -1);
    gl_TexCoord2f(u0, v1); gl_Vertex2f(-1, -1);
    gl_End();
    gl_BindTexture(GL_TEXTURE_2D, 0);
    gl_Disable(GL_TEXTURE_2D);
    ReleaseSRWLockShared(&g->res_lock);
    SwapBuffers(g_presenter.dc);
    return 1;
}

void bvgpu_request_readback(bvgpu *g) { g->want_readback = 1; }
