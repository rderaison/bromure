// bromure-gpu: the browser's VirGL renderer, in a process of its own (the
// Windows counterpart of the macOS renderer XPC worker). The session
// process emulates the virtio-gpu and forwards 3D commands here over
// stdin/stdout (vgpu_wire.h); this process replays them with virglrenderer
// on the host's OpenGL and has no access to the VM, its memory or the
// session's other resources: it runs at low integrity, in a job that ends it
// with its parent, and gets guest bytes only as copies.
//
// Presentation: the session gives it a D3D11 texture (an NT handle with a
// keyed mutex, created by the session's presenter); a scanout flush blits
// the renderer's GL texture into it through WGL_NV_DX_interop2, so frames
// never leave the GPU.
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <fcntl.h>
#include <io.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "virtio_gpu_proto.h"
#include "vgpu_wire.h"

// ---------------------------------------------------------------------------
// virglrenderer's API (virglrenderer.h 1.x), loaded at run time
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

#define VIRGL_API(X) \
    X(int, virgl_renderer_init, (void *, int, struct virgl_renderer_callbacks *)) \
    X(void, virgl_renderer_poll, (void)) \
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
// Logging (stderr: the session copies it to its log)
// ---------------------------------------------------------------------------

static void wlog(const char *fmt, ...)
{
    char line[512];
    va_list a;
    va_start(a, fmt);
    vsnprintf(line, sizeof line, fmt, a);
    va_end(a);
    fprintf(stderr, "bromure-gpu: %s\n", line);
    fflush(stderr);
}

// ---------------------------------------------------------------------------
// GL
// ---------------------------------------------------------------------------

#define WGL_CONTEXT_MAJOR_VERSION_ARB 0x2091
#define WGL_CONTEXT_MINOR_VERSION_ARB 0x2092
#define WGL_CONTEXT_PROFILE_MASK_ARB 0x9126
#define WGL_CONTEXT_CORE_PROFILE_BIT_ARB 0x0001
#define WGL_CONTEXT_COMPATIBILITY_PROFILE_BIT_ARB 0x0002
#define WGL_ACCESS_WRITE_DISCARD_NV 0x0002
#define GL_TEXTURE_2D 0x0DE1
#define GL_READ_FRAMEBUFFER 0x8CA8
#define GL_DRAW_FRAMEBUFFER 0x8CA9
#define GL_COLOR_ATTACHMENT0 0x8CE0
#define GL_COLOR_BUFFER_BIT 0x00004000
#define GL_NEAREST 0x2600

static HGLRC(WINAPI *p_wglCreateContextAttribsARB)(HDC, HGLRC, const int *);
static HANDLE(WINAPI *p_wglDXOpenDeviceNV)(void *);
static HANDLE(WINAPI *p_wglDXRegisterObjectNV)(HANDLE, void *, unsigned, unsigned, unsigned);
static BOOL(WINAPI *p_wglDXUnregisterObjectNV)(HANDLE, HANDLE);
static BOOL(WINAPI *p_wglDXLockObjectsNV)(HANDLE, int, HANDLE *);
static BOOL(WINAPI *p_wglDXUnlockObjectsNV)(HANDLE, int, HANDLE *);
static void(WINAPI *p_glGenFramebuffers)(int, unsigned *);
static void(WINAPI *p_glBindFramebuffer)(unsigned, unsigned);
static void(WINAPI *p_glFramebufferTexture2D)(unsigned, unsigned, unsigned, unsigned, int);
static void(WINAPI *p_glBlitFramebuffer)(int, int, int, int, int, int, int, int, unsigned, unsigned);
static void(WINAPI *p_glGenTextures)(int, unsigned *);
static void(WINAPI *p_glDeleteTextures)(int, const unsigned *);
static void(WINAPI *p_glFlush)(void);

static HWND g_window;
static HDC g_dc;
static HGLRC g_root;
static volatile uint32_t g_last_fence;

static HGLRC create_context(HGLRC share, int major, int minor, int compat)
{
    int attribs[] = {
        WGL_CONTEXT_MAJOR_VERSION_ARB, major, WGL_CONTEXT_MINOR_VERSION_ARB, minor,
        WGL_CONTEXT_PROFILE_MASK_ARB, compat ? WGL_CONTEXT_COMPATIBILITY_PROFILE_BIT_ARB : WGL_CONTEXT_CORE_PROFILE_BIT_ARB,
        0,
    };
    return p_wglCreateContextAttribsARB(g_dc, share, attribs);
}

static int init_gl(void)
{
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"BromureGpuWorker";
    RegisterClassW(&wc);
    g_window = CreateWindowW(wc.lpszClassName, L"", WS_POPUP, 0, 0, 1, 1, NULL, NULL, wc.hInstance, NULL);
    if (!g_window) { wlog("no window"); return 0; }
    g_dc = GetDC(g_window);
    PIXELFORMATDESCRIPTOR pfd = {sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER,
                                 PFD_TYPE_RGBA, 32, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 24, 8, 0, PFD_MAIN_PLANE};
    int pf = ChoosePixelFormat(g_dc, &pfd);
    if (!pf || !SetPixelFormat(g_dc, pf, &pfd)) { wlog("pixel format failed"); return 0; }
    HGLRC dummy = wglCreateContext(g_dc);
    if (!dummy || !wglMakeCurrent(g_dc, dummy)) { wlog("no OpenGL"); return 0; }
#define WGLF(var, name) *(PROC *)&var = wglGetProcAddress(name)
    WGLF(p_wglCreateContextAttribsARB, "wglCreateContextAttribsARB");
    if (!p_wglCreateContextAttribsARB) { wlog("no wglCreateContextAttribsARB"); return 0; }
    static const int versions[][2] = {{4, 6}, {4, 5}, {4, 3}, {4, 0}, {3, 3}};
    for (unsigned i = 0; i < sizeof versions / sizeof versions[0] && !g_root; ++i)
        g_root = create_context(NULL, versions[i][0], versions[i][1], 0);
    wglMakeCurrent(NULL, NULL);
    wglDeleteContext(dummy);
    if (!g_root || !wglMakeCurrent(g_dc, g_root)) { wlog("no core OpenGL context"); return 0; }
    WGLF(p_wglDXOpenDeviceNV, "wglDXOpenDeviceNV");
    WGLF(p_wglDXRegisterObjectNV, "wglDXRegisterObjectNV");
    WGLF(p_wglDXUnregisterObjectNV, "wglDXUnregisterObjectNV");
    WGLF(p_wglDXLockObjectsNV, "wglDXLockObjectsNV");
    WGLF(p_wglDXUnlockObjectsNV, "wglDXUnlockObjectsNV");
    WGLF(p_glGenFramebuffers, "glGenFramebuffers");
    WGLF(p_glBindFramebuffer, "glBindFramebuffer");
    WGLF(p_glFramebufferTexture2D, "glFramebufferTexture2D");
    WGLF(p_glBlitFramebuffer, "glBlitFramebuffer");
    HMODULE gl = GetModuleHandleW(L"opengl32.dll");
    *(FARPROC *)&p_glGenTextures = GetProcAddress(gl, "glGenTextures");
    *(FARPROC *)&p_glDeleteTextures = GetProcAddress(gl, "glDeleteTextures");
    *(FARPROC *)&p_glFlush = GetProcAddress(gl, "glFlush");
    typedef const unsigned char *(WINAPI *GetString)(unsigned);
    GetString gs = (GetString)(void *)GetProcAddress(gl, "glGetString");
    wlog("OpenGL %s on %s%s", gs(0x1F02), gs(0x1F01), p_wglDXOpenDeviceNV ? ", DX interop" : ", no DX interop");
    return 1;
}

static void *cb_create_context(void *cookie, int scanout, struct virgl_renderer_gl_ctx_param *p)
{
    (void)cookie; (void)scanout;
    // One share group: virglrenderer's context 0 creates what the guest's use.
    HGLRC c = create_context(g_root, p->major_ver, p->minor_ver, p->compat_ctx);
    if (!c) wlog("context %d.%d refused", p->major_ver, p->minor_ver);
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
    (void)cookie; (void)scanout;
    return wglMakeCurrent(g_dc, ctx) ? 0 : -1;
}
static void cb_write_fence(void *cookie, uint32_t fence) { (void)cookie; g_last_fence = fence; }
static void cb_log(int level, const char *message, void *user)
{
    (void)user;
    if (level < 2) return;  // warnings and errors
    char line[400];
    snprintf(line, sizeof line, "%s", message);
    size_t n = strlen(line);
    while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
    wlog("virgl: %s", line);
}
static struct virgl_renderer_callbacks g_callbacks = {
    .version = 1, .write_fence = cb_write_fence, .create_gl_context = cb_create_context,
    .destroy_gl_context = cb_destroy_context, .make_current = cb_make_current,
};

static int load_virgl(void)
{
    wchar_t dir[MAX_PATH] = {0}, path[MAX_PATH];
    GetModuleFileNameW(NULL, dir, MAX_PATH);
    wchar_t *slash = wcsrchr(dir, L'\\');
    if (slash) *slash = 0;
    _snwprintf(path, MAX_PATH, L"%ls\\libvirglrenderer-1.dll", dir);
    HMODULE lib = LoadLibraryExW(path, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (!lib) { wlog("%ls not loaded (%lu)", path, GetLastError()); return 0; }
#define RESOLVE(ret, name, args) \
    p_##name = (ret(*) args)(void *)GetProcAddress(lib, #name); \
    if (!p_##name) { wlog("no " #name); return 0; }
    VIRGL_API(RESOLVE)
    return 1;
}

// ---------------------------------------------------------------------------
// Resources: the shadows (3D resources' backing copies)
// ---------------------------------------------------------------------------

enum { BUCKETS = 512 };
// virglrenderer keeps the iovec it's given: it lives here.
typedef struct shadow { uint32_t id; uint8_t *data; uint64_t size; struct iovec iov; struct shadow *next; } shadow;
static shadow *g_shadows[BUCKETS];
static uint32_t g_live_resources;

static shadow *find_shadow(uint32_t id)
{
    for (shadow *s = g_shadows[id % BUCKETS]; s; s = s->next) if (s->id == id) return s;
    return NULL;
}
static void drop_shadow(uint32_t id)
{
    for (shadow **p = &g_shadows[id % BUCKETS]; *p; p = &(*p)->next) {
        if ((*p)->id == id) {
            shadow *s = *p;
            struct iovec *old = NULL;
            int n = 0;
            p_virgl_renderer_resource_detach_iov((int)id, &old, &n);
            *p = s->next;
            free(s->data);
            free(s);
            return;
        }
    }
}
static int attach_shadow(uint32_t id, uint64_t size)
{
    if (!size || size > (1ull << 30)) return 0;
    drop_shadow(id);
    shadow *s = calloc(1, sizeof *s);
    if (s) s->data = calloc(1, (size_t)size);
    if (!s || !s->data) { free(s); return 0; }
    s->id = id;
    s->size = size;
    s->iov.iov_base = s->data;
    s->iov.iov_len = (size_t)size;
    s->next = g_shadows[id % BUCKETS];
    g_shadows[id % BUCKETS] = s;
    p_virgl_renderer_resource_attach_iov((int)id, &s->iov, 1);
    return 1;
}

// ---------------------------------------------------------------------------
// The pipe
// ---------------------------------------------------------------------------

static HANDLE g_in, g_out;

static int read_all(void *p, uint32_t n)
{
    uint8_t *b = p;
    while (n) {
        DWORD got = 0;
        if (!ReadFile(g_in, b, n, &got, NULL) || !got) return 0;
        b += got;
        n -= got;
    }
    return 1;
}
static int write_all(const void *p, uint32_t n)
{
    const uint8_t *b = p;
    while (n) {
        DWORD put = 0;
        if (!WriteFile(g_out, b, n, &put, NULL) || !put) return 0;
        b += put;
        n -= put;
    }
    return 1;
}

static void buf_put(vgpu_buf *b, const void *p, uint32_t n)
{
    if (b->failed) return;
    if (b->len + n > b->cap) {
        uint32_t cap = b->cap ? b->cap : 4096;
        while (cap < b->len + n) cap *= 2;
        uint8_t *q = realloc(b->p, cap);
        if (!q) { b->failed = 1; return; }
        b->p = q;
        b->cap = cap;
    }
    memcpy(b->p + b->len, p, n);
    b->len += n;
}
static void buf_u32(vgpu_buf *b, uint32_t v) { buf_put(b, &v, 4); }
static void buf_u64(vgpu_buf *b, uint64_t v) { buf_put(b, &v, 8); }

// The reply under construction.
static vgpu_buf g_data, g_blobs;
static uint32_t g_nblobs;

static void reply_blob(uint32_t res, uint64_t offset, const void *p, uint32_t len)
{
    buf_u32(&g_blobs, res);
    buf_u64(&g_blobs, offset);
    buf_u32(&g_blobs, len);
    buf_put(&g_blobs, p, len);
    g_nblobs++;
}

static int send_reply(uint32_t status)
{
    uint32_t size = 4 + 4 + g_data.len + 4 + g_blobs.len;
    int ok = write_all(&size, 4) && write_all(&status, 4) && write_all(&g_data.len, 4) &&
             (!g_data.len || write_all(g_data.p, g_data.len)) && write_all(&g_nblobs, 4) &&
             (!g_blobs.len || write_all(g_blobs.p, g_blobs.len));
    g_data.len = g_blobs.len = 0;
    g_nblobs = 0;
    return ok;
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

static void hdr_reply(const uint8_t *req, uint32_t type)
{
    const struct virtio_gpu_ctrl_hdr *in = (const void *)req;
    struct virtio_gpu_ctrl_hdr h = {0};
    h.type = type;
    if (in->flags & VIRTIO_GPU_FLAG_FENCE) {
        h.flags = VIRTIO_GPU_FLAG_FENCE;
        h.fence_id = in->fence_id;
        h.ctx_id = in->ctx_id;
    }
    g_data.len = 0;
    buf_put(&g_data, &h, sizeof h);
}

static void wait_fence(const struct virtio_gpu_ctrl_hdr *h)
{
    if (!(h->flags & VIRTIO_GPU_FLAG_FENCE)) return;
    static uint32_t token;
    uint32_t t = ++token;
    if (p_virgl_renderer_create_fence((int)t, h->ctx_id)) return;
    ULONGLONG start = GetTickCount64();
    for (;;) {
        p_virgl_renderer_poll();
        if ((int32_t)(g_last_fence - t) >= 0) return;
        if (GetTickCount64() - start > 10000) { wlog("fence %u timed out", t); return; }
        SwitchToThread();
    }
}

static void download_range(void *ctx, uint32_t res, uint64_t offset, uint64_t len, int upload)
{
    (void)ctx;
    if (upload) return;
    shadow *s = find_shadow(res);
    if (!s || offset >= s->size) return;
    if (len > s->size - offset) len = s->size - offset;
    if (len) reply_blob(res, offset, s->data + offset, (uint32_t)len);
}

#define NEED(T) do { if (len < sizeof(T)) { hdr_reply(req, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return; } } while (0)

static void command(const uint8_t *req, uint32_t len)
{
    if (len < sizeof(struct virtio_gpu_ctrl_hdr)) { hdr_reply(req, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return; }
    const struct virtio_gpu_ctrl_hdr *h = (const void *)req;
    switch (h->type) {
    case VIRTIO_GPU_CMD_GET_CAPSET_INFO: {
        NEED(struct virtio_gpu_get_capset_info);
        const struct virtio_gpu_get_capset_info *c = (const void *)req;
        struct virtio_gpu_resp_capset_info r = {0};
        uint32_t id = c->capset_index == 0 ? 1 : c->capset_index == 1 ? 2 : 0, v = 0, size = 0;
        if (id) p_virgl_renderer_get_cap_set(id, &v, &size);
        hdr_reply(req, VIRTIO_GPU_RESP_OK_CAPSET_INFO);
        memcpy(&r.hdr, g_data.p, sizeof r.hdr);
        r.capset_id = id; r.capset_max_version = v; r.capset_max_size = size;
        g_data.len = 0;
        buf_put(&g_data, &r, sizeof r);
        return;
    }
    case VIRTIO_GPU_CMD_GET_CAPSET: {
        NEED(struct virtio_gpu_get_capset);
        const struct virtio_gpu_get_capset *c = (const void *)req;
        uint32_t v = 0, size = 0;
        p_virgl_renderer_get_cap_set(c->capset_id, &v, &size);
        if (!size || c->capset_version > v || size > 60000) { hdr_reply(req, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return; }
        hdr_reply(req, VIRTIO_GPU_RESP_OK_CAPSET);
        uint8_t *caps = calloc(1, size);
        if (!caps) { hdr_reply(req, VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY); return; }
        p_virgl_renderer_fill_caps(c->capset_id, c->capset_version, caps);
        buf_put(&g_data, caps, size);
        free(caps);
        return;
    }
    case VIRTIO_GPU_CMD_CTX_CREATE: {
        NEED(struct virtio_gpu_ctx_create);
        const struct virtio_gpu_ctx_create *c = (const void *)req;
        uint32_t nlen = c->nlen < 64 ? c->nlen : 63;
        char name[64];
        memcpy(name, c->debug_name, nlen);
        name[nlen] = 0;
        int rc = p_virgl_renderer_context_create(h->ctx_id, nlen, name);
        wlog("context %u (%s)%s", h->ctx_id, name, rc ? " refused" : "");
        hdr_reply(req, rc ? VIRTIO_GPU_RESP_ERR_UNSPEC : VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    case VIRTIO_GPU_CMD_CTX_DESTROY:
        p_virgl_renderer_context_destroy(h->ctx_id);
        hdr_reply(req, VIRTIO_GPU_RESP_OK_NODATA);
        return;
    case VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE:
    case VIRTIO_GPU_CMD_CTX_DETACH_RESOURCE: {
        NEED(struct virtio_gpu_ctx_resource);
        const struct virtio_gpu_ctx_resource *c = (const void *)req;
        if (h->type == VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE) p_virgl_renderer_ctx_attach_resource((int)h->ctx_id, (int)c->resource_id);
        else p_virgl_renderer_ctx_detach_resource((int)h->ctx_id, (int)c->resource_id);
        hdr_reply(req, VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    case VIRTIO_GPU_CMD_RESOURCE_CREATE_3D: {
        NEED(struct virtio_gpu_resource_create_3d);
        const struct virtio_gpu_resource_create_3d *c = (const void *)req;
        int buffer = c->target == 0;
        if (!c->resource_id || g_live_resources >= 16384 ||
            (buffer ? c->width > (256u << 20) || c->height > 1 : c->width > 16384 || c->height > 16384) ||
            c->depth > 2048 || c->array_size > 2048) {
            wlog("resource %u refused", c->resource_id);
            hdr_reply(req, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
            return;
        }
        struct virgl_renderer_resource_create_args a = {c->resource_id, c->target, c->format, c->bind, c->width,
                                                        c->height, c->depth, c->array_size, c->last_level,
                                                        c->nr_samples, c->flags};
        int rc = p_virgl_renderer_resource_create(&a, NULL, 0);
        if (!rc) g_live_resources++;
        hdr_reply(req, rc ? VIRTIO_GPU_RESP_ERR_UNSPEC : VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    case VIRTIO_GPU_CMD_RESOURCE_DETACH_BACKING: {
        NEED(struct virtio_gpu_resource_detach_backing);
        drop_shadow(((const struct virtio_gpu_resource_detach_backing *)req)->resource_id);
        hdr_reply(req, VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    case VIRTIO_GPU_CMD_RESOURCE_UNREF: {
        NEED(struct virtio_gpu_resource_unref);
        uint32_t id = ((const struct virtio_gpu_resource_unref *)req)->resource_id;
        drop_shadow(id);
        p_virgl_renderer_resource_unref(id);
        if (g_live_resources) g_live_resources--;
        hdr_reply(req, VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    case VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D:
    case VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D: {
        NEED(struct virtio_gpu_transfer_host_3d);
        const struct virtio_gpu_transfer_host_3d *t = (const void *)req;
        shadow *s = find_shadow(t->resource_id);
        if (!s || t->offset > s->size) { hdr_reply(req, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return; }
        struct virgl_box box = {t->box.x, t->box.y, t->box.z, t->box.w, t->box.h, t->box.d};
        int rc;
        if (h->type == VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D) {
            rc = p_virgl_renderer_transfer_write_iov(t->resource_id, h->ctx_id, (int)t->level, t->stride,
                                                     t->layer_stride, &box, t->offset, NULL, 0);
            if (!rc) wait_fence(h);
        } else {
            rc = p_virgl_renderer_transfer_read_iov(t->resource_id, h->ctx_id, t->level, t->stride, t->layer_stride,
                                                    &box, t->offset, NULL, 0);
            if (!rc) {
                wait_fence(h);
                uint64_t avail = s->size - t->offset, n = avail;
                if (t->stride) {
                    uint64_t layers = t->box.d ? t->box.d : 1;
                    n = (layers - 1) * (uint64_t)t->layer_stride + (uint64_t)(t->box.h ? t->box.h : 1) * t->stride;
                    if (n > avail) n = avail;
                }
                if (n) reply_blob(t->resource_id, t->offset, s->data + t->offset, (uint32_t)n);
            }
        }
        hdr_reply(req, rc ? VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER : VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    case VIRTIO_GPU_CMD_SUBMIT_3D: {
        NEED(struct virtio_gpu_cmd_submit);
        const struct virtio_gpu_cmd_submit *c = (const void *)req;
        if ((uint64_t)sizeof *c + c->size > len || (c->size & 3)) { hdr_reply(req, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return; }
        int rc = p_virgl_renderer_submit_cmd((void *)(req + sizeof *c), (int)h->ctx_id, (int)(c->size / 4));
        if (!rc) {
            wait_fence(h);
            vgpu_wire_stream_ranges((const uint32_t *)(req + sizeof *c), c->size / 4, download_range, NULL);
        }
        hdr_reply(req, rc ? VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER : VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    default:
        hdr_reply(req, VIRTIO_GPU_RESP_ERR_UNSPEC);
        return;
    }
}

// ---------------------------------------------------------------------------
// Presentation through a shared D3D11 texture
// ---------------------------------------------------------------------------

static ID3D11Device *g_d3d;
static ID3D11Device1 *g_d3d1;
static HANDLE g_interop;
static unsigned g_read_fbo, g_draw_fbo;

// The session's shared texture (opened from its handle), and a private one
// the same size registered with GL: GL blits into the private texture, D3D
// copies that into the shared one under its keyed mutex. (This Intel driver
// won't register a shared keyed-mutex texture with the interop.)
typedef struct target {
    HANDLE handle;            // the session's NT handle, duplicated into this process
    ID3D11Texture2D *shared;
    IDXGIKeyedMutex *mutex;
    ID3D11Texture2D *local;
    unsigned gl_tex;
    HANDLE gl_object;
    uint32_t width, height;
} target;
static target g_target;
static ID3D11DeviceContext *g_d3d_ctx;

static void drop_local(void)
{
    if (g_target.gl_object) p_wglDXUnregisterObjectNV(g_interop, g_target.gl_object);
    if (g_target.gl_tex) p_glDeleteTextures(1, &g_target.gl_tex);
    if (g_target.local) ID3D11Texture2D_Release(g_target.local);
    g_target.gl_object = NULL;
    g_target.gl_tex = 0;
    g_target.local = NULL;
}

static void drop_target(void)
{
    drop_local();
    if (g_target.mutex) IDXGIKeyedMutex_Release(g_target.mutex);
    if (g_target.shared) ID3D11Texture2D_Release(g_target.shared);
    if (g_target.handle) CloseHandle(g_target.handle);
    memset(&g_target, 0, sizeof g_target);
}

static int init_d3d(void)
{
    if (!p_wglDXOpenDeviceNV) return 0;
    D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT, &fl, 1,
                                   D3D11_SDK_VERSION, &g_d3d, NULL, &g_d3d_ctx);
    if (FAILED(hr)) { wlog("D3D11 device: %08lx", hr); return 0; }
    ID3D11Device_QueryInterface(g_d3d, &IID_ID3D11Device1, (void **)&g_d3d1);
    g_interop = p_wglDXOpenDeviceNV(g_d3d);
    if (!g_interop) { wlog("wglDXOpenDeviceNV failed (%lu)", GetLastError()); return 0; }
    p_glGenFramebuffers(1, &g_read_fbo);
    p_glGenFramebuffers(1, &g_draw_fbo);
    return 1;
}

static int open_target(HANDLE handle, uint32_t w, uint32_t h)
{
    if (g_target.handle != handle) {
        // A new texture from the session (the first, or a resize): the
        // previous handle is done with.
        drop_target();
        if (!g_d3d1) { CloseHandle(handle); return 0; }
        g_target.handle = handle;
        HRESULT hr = ID3D11Device1_OpenSharedResource1(g_d3d1, handle, &IID_ID3D11Texture2D, (void **)&g_target.shared);
        if (FAILED(hr)) { wlog("shared texture: %08lx", hr); return 0; }
        ID3D11Texture2D_QueryInterface(g_target.shared, &IID_IDXGIKeyedMutex, (void **)&g_target.mutex);
    }
    if (!g_target.shared) return 0;
    if (g_target.local && g_target.width == w && g_target.height == h) return 1;
    drop_local();
    D3D11_TEXTURE2D_DESC d = {0};
    d.Width = w;
    d.Height = h;
    d.MipLevels = 1;
    d.ArraySize = 1;
    d.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    d.SampleDesc.Count = 1;
    d.Usage = D3D11_USAGE_DEFAULT;
    d.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    HRESULT hr = ID3D11Device_CreateTexture2D(g_d3d, &d, NULL, &g_target.local);
    if (FAILED(hr)) { wlog("local texture: %08lx", hr); return 0; }
    p_glGenTextures(1, &g_target.gl_tex);
    g_target.gl_object = p_wglDXRegisterObjectNV(g_interop, g_target.local, g_target.gl_tex, GL_TEXTURE_2D,
                                                 WGL_ACCESS_WRITE_DISCARD_NV);
    if (!g_target.gl_object) { wlog("wglDXRegisterObjectNV failed (%lu)", GetLastError()); drop_local(); return 0; }
    g_target.width = w;
    g_target.height = h;
    return 1;
}

// Blits the resource's texture (the scanout's crop at src) into the target.
static int present(uint32_t res, HANDLE handle, uint32_t w, uint32_t h, uint32_t sx, uint32_t sy)
{
    struct virgl_renderer_resource_info info;
    if (p_virgl_renderer_resource_get_info((int)res, &info) || !info.tex_id) return 0;
    wglMakeCurrent(g_dc, g_root);
    if (!open_target(handle, w, h)) return 0;
    if (!p_wglDXLockObjectsNV(g_interop, 1, &g_target.gl_object)) return 0;
    p_glBindFramebuffer(GL_READ_FRAMEBUFFER, g_read_fbo);
    p_glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, info.tex_id, 0);
    p_glBindFramebuffer(GL_DRAW_FRAMEBUFFER, g_draw_fbo);
    p_glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, g_target.gl_tex, 0);
    // Row 0 is the picture's top, unless the resource is flagged
    // otherwise; D3D's row 0 is the top.
    int y0 = (int)sy, y1 = (int)(sy + h);
    if (info.flags & 1) { y0 = (int)(info.height - sy); y1 = (int)(info.height - sy - h); }
    p_glBlitFramebuffer((int)sx, y0, (int)(sx + w), y1, 0, 0, (int)w, (int)h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    p_glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    p_glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
    p_wglDXUnlockObjectsNV(g_interop, 1, &g_target.gl_object);
    // Into the session's texture.
    if (g_target.mutex && FAILED(IDXGIKeyedMutex_AcquireSync(g_target.mutex, 0, 100))) return 0;
    ID3D11DeviceContext_CopyResource(g_d3d_ctx, (ID3D11Resource *)g_target.shared, (ID3D11Resource *)g_target.local);
    if (g_target.mutex) IDXGIKeyedMutex_ReleaseSync(g_target.mutex, 0);
    else ID3D11DeviceContext_Flush(g_d3d_ctx);
    return 1;
}

static void readback(uint32_t res)
{
    struct virgl_renderer_resource_info info;
    if (p_virgl_renderer_resource_get_info((int)res, &info) || !info.width || !info.height ||
        (uint64_t)info.width * info.height > 33554432) return;
    uint32_t stride = info.width * 4;
    uint8_t *px = malloc((size_t)stride * info.height);
    if (!px) return;
    struct virgl_box box = {0, 0, 0, info.width, info.height, 1};
    struct iovec iov = {px, (size_t)stride * info.height};
    if (!p_virgl_renderer_transfer_read_iov(res, 0, 0, stride, 0, &box, 0, &iov, 1)) {
        uint32_t f = info.virgl_format;
        if (f == 67 || f == 68 || f == 121 || f == 134)
            for (size_t i = 0; i < (size_t)info.width * info.height; ++i) { uint8_t t = px[i * 4]; px[i * 4] = px[i * 4 + 2]; px[i * 4 + 2] = t; }
        if (info.flags & 1)
            for (uint32_t y = 0; y < info.height / 2; ++y)
                for (uint32_t x = 0; x < stride; ++x) {
                    uint8_t *a = px + (size_t)y * stride + x, *b = px + (size_t)(info.height - 1 - y) * stride + x, t = *a;
                    *a = *b; *b = t;
                }
        buf_u32(&g_data, info.width);
        buf_u32(&g_data, info.height);
        buf_put(&g_data, px, stride * info.height);
    }
    free(px);
}

// ---------------------------------------------------------------------------
// Main loop
// ---------------------------------------------------------------------------

int main(void)
{
    g_in = GetStdHandle(STD_INPUT_HANDLE);
    g_out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!load_virgl() || !init_gl()) return 2;
    p_virgl_set_log_callback(cb_log, NULL, NULL);
    // Any cookie but NULL (it refuses that).
    // Video: H.264 decoded by the host GPU (virgl_video_mf.c), offered to the
    // guest's VA-API (BROMURE_NO_VIDEO_DECODE: not offered).
    int flags = getenv("BROMURE_NO_VIDEO_DECODE") ? 0 : (1 << 11) /* VIRGL_RENDERER_USE_VIDEO */;
    if (p_virgl_renderer_init(&g_callbacks, flags, &g_callbacks)) { wlog("virglrenderer init failed"); return 3; }
    int d3d = init_d3d();
    wlog("ready (pid %lu, %s)", GetCurrentProcessId(), d3d ? "GPU presentation" : "no GPU presentation");
    uint8_t *msg = NULL;
    uint32_t cap = 0;
    for (;;) {
        uint32_t size;
        if (!read_all(&size, 4)) break;
        if (size < 12 || size > VGPU_WIRE_MAX_MESSAGE) { wlog("bad message size %u", size); break; }
        if (size > cap) {
            uint8_t *m = realloc(msg, size);
            if (!m) break;
            msg = m;
            cap = size;
        }
        if (!read_all(msg, size)) break;
        uint32_t kind, cmd_len;
        memcpy(&kind, msg, 4);
        memcpy(&cmd_len, msg + 4, 4);
        if (cmd_len > size - 12) { wlog("bad command length"); break; }
        // The command, 8-byte aligned for virglrenderer (it copies otherwise).
        const uint8_t *cmd = msg + 8;
        uint8_t *aligned = NULL;
        if (((uintptr_t)cmd & 7) && cmd_len) {
            aligned = malloc(cmd_len);
            if (!aligned) break;
            memcpy(aligned, cmd, cmd_len);
            cmd = aligned;
        }
        // Guest bytes for the shadows (or a shadow's size: an attach).
        uint32_t nblobs;
        memcpy(&nblobs, msg + 8 + cmd_len, 4);
        uint32_t at = 12 + cmd_len, status = 0;
        for (uint32_t i = 0; i < nblobs; ++i) {
            uint32_t res, blen;
            uint64_t off;
            if (at + 16 > size) { status = 1; break; }
            memcpy(&res, msg + at, 4);
            memcpy(&off, msg + at + 4, 8);
            memcpy(&blen, msg + at + 12, 4);
            at += 16;
            if (blen > size - at) { status = 1; break; }
            if (blen == 0) {
                if (!attach_shadow(res, off)) status = 1;
            } else {
                shadow *s = find_shadow(res);
                if (s && off <= s->size && blen <= s->size - off) memcpy(s->data + off, msg + at, blen);
            }
            at += blen;
        }
        switch (kind) {
        case VGPU_WIRE_INIT: {
            uint32_t n = 2;
            buf_u32(&g_data, n);
            break;
        }
        case VGPU_WIRE_COMMAND:
            command(cmd, cmd_len);
            break;
        case VGPU_WIRE_PRESENT: {
            uint32_t res, w, h, sx, sy;
            uint64_t handle;
            if (cmd_len < 28) { status = 1; break; }
            memcpy(&res, cmd, 4); memcpy(&handle, cmd + 4, 8); memcpy(&w, cmd + 12, 4); memcpy(&h, cmd + 16, 4);
            memcpy(&sx, cmd + 20, 4); memcpy(&sy, cmd + 24, 4);
            if (!present(res, (HANDLE)(uintptr_t)handle, w, h, sx, sy)) status = 1;
            break;
        }
        case VGPU_WIRE_CURSOR: {
            uint32_t res, w = 0, h = 0;
            if (cmd_len < 4) { status = 1; break; }
            memcpy(&res, cmd, 4);
            void *data = p_virgl_renderer_get_cursor_data(res, &w, &h);
            if (data && w && h && w <= 256 && h <= 256) {
                buf_u32(&g_data, w);
                buf_u32(&g_data, h);
                buf_put(&g_data, data, w * h * 4);
            }
            free(data);
            break;
        }
        case VGPU_WIRE_READBACK: {
            uint32_t res;
            if (cmd_len < 4) { status = 1; break; }
            memcpy(&res, cmd, 4);
            readback(res);
            break;
        }
        default:
            status = 1;
            break;
        }
        free(aligned);
        p_virgl_renderer_poll();
        if (g_data.failed || g_blobs.failed || !send_reply(status)) break;
    }
    wlog("session gone; exiting");
    return 0;
}
