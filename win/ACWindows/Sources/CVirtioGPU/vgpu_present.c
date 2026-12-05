// Presentation: the scanout in the session window through Direct3D 11.
//
// - 3D scanouts: a D3D11 texture with a keyed mutex, shared (NT handle)
//   with the renderer worker, which blits the guest's frame into it on each
//   flush (WGL_NV_DX_interop2); the window copies it to its swap chain. No
//   pixel leaves the GPU.
// - 2D scanouts: the device's BGRA copy uploaded to the swap chain.
// The swap chain is the scanout's size and DXGI stretches it to the window
// while the guest catches up with a resize.
//
// Threads: the device's worker makes and shares the texture (ID3D11Device is
// thread-safe); the window's thread alone uses the immediate context.
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <windows.h>
#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <stdlib.h>
#include <string.h>

#include "vgpu_internal.h"

typedef struct present_state {
    ID3D11Device *dev;
    ID3D11DeviceContext *ctx;
    CRITICAL_SECTION lock;
    // The shared texture (device thread makes, window thread reads).
    ID3D11Texture2D *tex;
    IDXGIKeyedMutex *mutex;
    HANDLE worker_handle;
    uint32_t tw, th;
    volatile LONG fresh;  // a 3D frame waits in `tex`
    // The window's.
    HWND hwnd;
    IDXGISwapChain1 *chain;
    uint32_t sw, sh;
    int failed;
} present_state;

static present_state *state(bvgpu *g)
{
    present_state *p = g->present;
    if (p) return p;
    p = calloc(1, sizeof *p);
    if (!p) return NULL;
    InitializeCriticalSection(&p->lock);
    D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT, &fl, 1,
                                   D3D11_SDK_VERSION, &p->dev, NULL, &p->ctx);
    if (FAILED(hr)) {
        vgpu_log(g, "present: no D3D11 device (%08lx): GDI", hr);
        p->failed = 1;
    }
    g->present = p;
    return p;
}

void vgpu_present_destroy(bvgpu *g)
{
    present_state *p = g->present;
    if (!p) return;
    if (p->chain) IDXGISwapChain1_Release(p->chain);
    if (p->mutex) IDXGIKeyedMutex_Release(p->mutex);
    if (p->tex) ID3D11Texture2D_Release(p->tex);
    if (p->ctx) ID3D11DeviceContext_Release(p->ctx);
    if (p->dev) ID3D11Device_Release(p->dev);
    DeleteCriticalSection(&p->lock);
    free(p);
    g->present = NULL;
}

// A shared texture of w x h for the worker (device thread).
static int ensure_texture(bvgpu *g, present_state *p, uint32_t w, uint32_t h)
{
    if (p->tex && p->tw == w && p->th == h && p->worker_handle) return 1;
    HANDLE worker = vgpu_virgl_process(g);
    if (!worker) return 0;
    D3D11_TEXTURE2D_DESC d = {0};
    d.Width = w;
    d.Height = h;
    d.MipLevels = 1;
    d.ArraySize = 1;
    d.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    d.SampleDesc.Count = 1;
    d.Usage = D3D11_USAGE_DEFAULT;
    d.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    d.MiscFlags = D3D11_RESOURCE_MISC_SHARED_NTHANDLE | D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX;
    ID3D11Texture2D *tex = NULL;
    HRESULT hr = ID3D11Device_CreateTexture2D(p->dev, &d, NULL, &tex);
    if (FAILED(hr)) { vgpu_log(g, "present: shared texture %ux%u: %08lx", w, h, hr); return 0; }
    IDXGIResource1 *res = NULL;
    HANDLE mine = NULL, theirs = NULL;
    ID3D11Texture2D_QueryInterface(tex, &IID_IDXGIResource1, (void **)&res);
    hr = res ? IDXGIResource1_CreateSharedHandle(res, NULL, DXGI_SHARED_RESOURCE_READ | DXGI_SHARED_RESOURCE_WRITE, NULL, &mine)
             : E_NOINTERFACE;
    if (res) IDXGIResource1_Release(res);
    if (FAILED(hr) || !DuplicateHandle(GetCurrentProcess(), mine, worker, &theirs, 0, FALSE, DUPLICATE_SAME_ACCESS)) {
        vgpu_log(g, "present: sharing the texture failed (%08lx, %lu)", hr, GetLastError());
        if (mine) CloseHandle(mine);
        ID3D11Texture2D_Release(tex);
        return 0;
    }
    CloseHandle(mine);
    IDXGIKeyedMutex *mutex = NULL;
    ID3D11Texture2D_QueryInterface(tex, &IID_IDXGIKeyedMutex, (void **)&mutex);
    EnterCriticalSection(&p->lock);
    if (p->mutex) IDXGIKeyedMutex_Release(p->mutex);
    if (p->tex) ID3D11Texture2D_Release(p->tex);
    p->tex = tex;
    p->mutex = mutex;
    p->worker_handle = theirs;  // the worker closes the previous one when it opens this
    p->tw = w;
    p->th = h;
    LeaveCriticalSection(&p->lock);
    return 1;
}

// A 3D flush (device thread): the worker draws the scanout into the shared
// texture; without one (no D3D, a failure), the pixels come back to the CPU.
// The scanout's top rows the window doesn't show (native chrome: Chromium's
// own tab strip and toolbar, replaced by the window's).
static uint32_t crop_of(bvgpu *g, uint32_t h) { uint32_t c = g->crop_top; return c < h ? c : 0; }

void vgpu_present_flush(bvgpu *g, resource *r)
{
    scanout *so = &g->scanouts[0];
    present_state *p = state(g);
    int drawn = 0;
    uint32_t crop = crop_of(g, so->rect.height);
    if (p && !p->failed && so->resource_id == r->id && so->rect.width && so->rect.height &&
        ensure_texture(g, p, so->rect.width, so->rect.height - crop)) {
        drawn = vgpu_virgl_present(g, r->id, p->worker_handle, so->rect.width, so->rect.height - crop, so->rect.x,
                                   so->rect.y + crop);
        if (drawn) InterlockedExchange(&p->fresh, 1);
        else vgpu_log(g, "present: the worker didn't draw the scanout");
    }
    if (!drawn || g->want_readback) {
        g->want_readback = 0;
        vgpu_virgl_readback(g, r);
    }
}

static int ensure_chain(bvgpu *g, present_state *p, HWND hwnd, uint32_t w, uint32_t h)
{
    if (p->chain && p->hwnd == hwnd) {
        if (p->sw == w && p->sh == h) return 1;
        HRESULT hr = IDXGISwapChain1_ResizeBuffers(p->chain, 0, w, h, DXGI_FORMAT_UNKNOWN, 0);
        if (SUCCEEDED(hr)) { p->sw = w; p->sh = h; return 1; }
        IDXGISwapChain1_Release(p->chain);
        p->chain = NULL;
    }
    IDXGIDevice *dxgi = NULL;
    IDXGIAdapter *adapter = NULL;
    IDXGIFactory2 *factory = NULL;
    ID3D11Device_QueryInterface(p->dev, &IID_IDXGIDevice, (void **)&dxgi);
    if (dxgi) IDXGIDevice_GetAdapter(dxgi, &adapter);
    if (adapter) IDXGIAdapter_GetParent(adapter, &IID_IDXGIFactory2, (void **)&factory);
    HRESULT hr = E_FAIL;
    if (factory) {
        DXGI_SWAP_CHAIN_DESC1 d = {0};
        d.Width = w;
        d.Height = h;
        d.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        d.SampleDesc.Count = 1;
        d.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        d.BufferCount = 2;
        d.Scaling = DXGI_SCALING_STRETCH;
        d.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        d.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
        hr = IDXGIFactory2_CreateSwapChainForHwnd(factory, (IUnknown *)p->dev, hwnd, &d, NULL, NULL, &p->chain);
        if (SUCCEEDED(hr)) IDXGIFactory2_MakeWindowAssociation(factory, hwnd, DXGI_MWA_NO_ALT_ENTER);
    }
    if (factory) IDXGIFactory2_Release(factory);
    if (adapter) IDXGIAdapter_Release(adapter);
    if (dxgi) IDXGIDevice_Release(dxgi);
    if (FAILED(hr)) { vgpu_log(g, "present: swap chain failed (%08lx): GDI", hr); p->failed = 1; return 0; }
    p->hwnd = hwnd;
    p->sw = w;
    p->sh = h;
    vgpu_log(g, "present: Direct3D 11 swap chain %ux%u", w, h);
    return 1;
}

int bvgpu_present(bvgpu *g, void *hwnd, uint32_t cw, uint32_t ch)
{
    (void)cw; (void)ch;  // DXGI stretches the scanout-sized chain to the window
    present_state *p = state(g);
    if (!p || p->failed) return 0;
    AcquireSRWLockShared(&g->res_lock);
    scanout *so = &g->scanouts[0];
    resource *r = so->resource_id ? vgpu_find_resource(g, so->resource_id) : NULL;
    uint32_t crop = crop_of(g, so->rect.height);
    uint32_t w = so->rect.width, h = so->rect.height - crop;
    int is3d = r && r->is_3d;
    if (!r || !w || !h || (!is3d && !r->pixels) || !ensure_chain(g, p, hwnd, w, h)) {
        ReleaseSRWLockShared(&g->res_lock);
        return 0;
    }
    ID3D11Texture2D *back = NULL;
    IDXGISwapChain1_GetBuffer(p->chain, 0, &IID_ID3D11Texture2D, (void **)&back);
    if (!back) { ReleaseSRWLockShared(&g->res_lock); return 0; }
    int ok = 0;
    if (is3d) {
        ReleaseSRWLockShared(&g->res_lock);
        EnterCriticalSection(&p->lock);
        ID3D11Texture2D *tex = p->tex;
        IDXGIKeyedMutex *mutex = p->mutex;
        uint32_t tw = p->tw, th = p->th;
        if (tex) { ID3D11Texture2D_AddRef(tex); if (mutex) IDXGIKeyedMutex_AddRef(mutex); }
        LeaveCriticalSection(&p->lock);
        if (tex && tw == w && th == h && (!mutex || SUCCEEDED(IDXGIKeyedMutex_AcquireSync(mutex, 0, 100)))) {
            ID3D11DeviceContext_CopyResource(p->ctx, (ID3D11Resource *)back, (ID3D11Resource *)tex);
            if (mutex) IDXGIKeyedMutex_ReleaseSync(mutex, 0);
            InterlockedExchange(&p->fresh, 0);
            ok = 1;
        }
        if (tex) { ID3D11Texture2D_Release(tex); if (mutex) IDXGIKeyedMutex_Release(mutex); }
        if (!ok && r->pixels) {
            // The worker hasn't drawn this size yet: the CPU copy, if any.
            AcquireSRWLockShared(&g->res_lock);
            if (r->pixels && r->width >= so->rect.x + w && r->height >= so->rect.y + crop + h) {
                D3D11_BOX box = {0, 0, 0, w, h, 1};
                ID3D11DeviceContext_UpdateSubresource(p->ctx, (ID3D11Resource *)back, 0, &box,
                                                      r->pixels + (size_t)(so->rect.y + crop) * r->stride + (size_t)so->rect.x * 4,
                                                      r->stride, 0);
                ok = 1;
            }
            ReleaseSRWLockShared(&g->res_lock);
        }
    } else {
        D3D11_BOX box = {0, 0, 0, w, h, 1};
        ID3D11DeviceContext_UpdateSubresource(p->ctx, (ID3D11Resource *)back, 0, &box,
                                              r->pixels + (size_t)(so->rect.y + crop) * r->stride + (size_t)so->rect.x * 4,
                                              r->stride, 0);
        ReleaseSRWLockShared(&g->res_lock);
        ok = 1;
    }
    ID3D11Texture2D_Release(back);
    if (!ok) return 0;
    IDXGISwapChain1_Present(p->chain, 0, 0);
    return 1;
}

void bvgpu_request_readback(bvgpu *g) { g->want_readback = 1; }
