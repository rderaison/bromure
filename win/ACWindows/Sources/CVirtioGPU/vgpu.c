// Bromure's virtio-gpu for Hyper-V guests (see bromure_vgpu.h): a virtio
// PCI device (vpci.c) whose requests are virtio-gpu commands (vgpu_cmd.c,
// 2D; vgpu_remote.c, 3D through the renderer worker).
#define WIN32_LEAN_AND_MEAN
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bromure_vgpu.h"
#include "vgpu_internal.h"

#define VIRTIO_GPU_F_VIRGL 0
#define VIRTIO_GPU_F_EDID 1

// {B70E7A3A-5C2B-4C1D-9A8E-2F6B1D0C4E10}: the emulator (class) id.
static const GUID kClassId = {0xb70e7a3a, 0x5c2b, 0x4c1d, {0x9a, 0x8e, 0x2f, 0x6b, 0x1d, 0x0c, 0x4e, 0x10}};
// {B70E7A3A-5C2B-4C1D-9A8E-2F6B1D0C4E11}: the device instance.
static const GUID kInstanceId = {0xb70e7a3a, 0x5c2b, 0x4c1d, {0x9a, 0x8e, 0x2f, 0x6b, 0x1d, 0x0c, 0x4e, 0x11}};

const char *bvgpu_flexible_iov_json(void)
{
    return "\"b70e7a3a-5c2b-4c1d-9a8e-2f6b1d0c4e11\":{\"EmulatorId\":\"b70e7a3a-5c2b-4c1d-9a8e-2f6b1d0c4e10\","
           "\"HostingModel\":\"External\"}";
}

int bromure_hdv_host(void *compute_system, void **host)
{
    HDV_HOST h = NULL;
    HRESULT hr = vpci_host_create(compute_system, &h);
    *host = h;
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

void vgpu_log(bvgpu *g, const char *fmt, ...)
{
    char line[512];
    va_list a;
    va_start(a, fmt);
    vsnprintf(line, sizeof line, fmt, a);
    va_end(a);
    if (g && g->cb.log) g->cb.log(g->cb.context, line);
    else fprintf(stderr, "[vgpu] %s\n", line);
}

int vgpu_read(bvgpu *g, uint64_t gpa, void *dst, uint32_t len) { return vpci_read(g->pci, gpa, dst, len); }
int vgpu_write(bvgpu *g, uint64_t gpa, const void *src, uint32_t len) { return vpci_write(g->pci, gpa, src, len); }
void vgpu_signal_config(bvgpu *g) { vpci_signal_config(g->pci); }

// ---------------------------------------------------------------------------
// The device's side of the transport
// ---------------------------------------------------------------------------

static void devcfg_read(void *ctx, uint32_t off, uint8_t *buf, uint32_t len)
{
    bvgpu *g = ctx;
    // virtio_gpu_config: events_read, events_clear, num_scanouts, num_capsets.
    uint32_t cfg[4] = {g->events_read, 0, g->config.scanouts, g->num_capsets};
    if (off < sizeof cfg) memcpy(buf, (uint8_t *)cfg + off, len <= sizeof cfg - off ? len : sizeof cfg - off);
}

static void devcfg_write(void *ctx, uint32_t off, const uint8_t *buf, uint32_t len)
{
    bvgpu *g = ctx;
    if (off == 4 && len >= 1) {
        uint32_t clear = 0;
        memcpy(&clear, buf, len < 4 ? len : 4);
        g->events_read &= ~clear;  // events_clear
    }
}

static int request(void *ctx, unsigned q, const vpci_chain *c, uint8_t *reply, uint32_t cap)
{
    bvgpu *g = ctx;
    (void)cap;
    uint32_t n = 0;
    vgpu_command(g, q, c->req, c->req_len, reply, &n);
    return (int)n;
}

static void reset(void *ctx) { vgpu_reset_resources(ctx); }

static void features_ok(void *ctx, uint64_t f)
{
    bvgpu *g = ctx;
    g->virgl = (f >> VIRTIO_GPU_F_VIRGL) & 1;
    vgpu_log(g, "features %llx (virgl %d)", (unsigned long long)f, g->virgl);
}

static void poll(void *ctx) { vgpu_poll(ctx); }
static void thread_exit(void *ctx) { vgpu_virgl_shutdown(ctx); }  // the worker's contexts end with its thread
static void log_line(void *ctx, const char *line) { vgpu_log(ctx, "%s", line); }

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

bvgpu *bvgpu_create(void *hdv_host, const bvgpu_config *config, const bvgpu_callbacks *callbacks,
                    char *error, int error_size)
{
    bvgpu *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    g->config = *config;
    if (g->config.scanouts < 1) g->config.scanouts = 1;
    if (g->config.scanouts > BVGPU_MAX_SCANOUTS) g->config.scanouts = BVGPU_MAX_SCANOUTS;
    if (callbacks) g->cb = *callbacks;
    InitializeSRWLock(&g->res_lock);
    InitializeCriticalSection(&g->display_lock);
    vpci_ops ops = {
        .device_id = 0x1050, .subsystem_id = 0x1100, .class_base = 0x03, .class_sub = 0x80,  // display (other)
        .num_queues = 2, .devcfg_len = 16, .features = 1ull << VIRTIO_GPU_F_EDID,
        .devcfg_read = devcfg_read, .devcfg_write = devcfg_write, .request = request, .reset = reset,
        .features_ok = features_ok, .poll = poll, .thread_exit = thread_exit, .log = log_line,
    };
    if (config->enable_virgl && vgpu_virgl_available(g)) {
        ops.features |= 1ull << VIRTIO_GPU_F_VIRGL;
        g->num_capsets = 2;
    }
    for (uint32_t i = 0; i < g->config.scanouts; ++i) {
        g->displays[i].width = i == 0 ? config->width : 1024;
        g->displays[i].height = i == 0 ? config->height : 768;
        g->displays[i].enabled = i == 0;
    }
    g->pci = vpci_create((HDV_HOST)hdv_host, &kClassId, &kInstanceId, &ops, g, error, error_size);
    if (!g->pci) {
        vgpu_virgl_shutdown(g);
        DeleteCriticalSection(&g->display_lock);
        free(g);
        return NULL;
    }
    return g;
}

void bvgpu_destroy(bvgpu *g)
{
    if (!g) return;
    vpci_destroy(g->pci);  // ends the worker thread (and the renderer)
    vgpu_reset_resources(g);
    vgpu_present_destroy(g);
    DeleteCriticalSection(&g->display_lock);
    free(g);
}

void bvgpu_set_display(bvgpu *g, uint32_t scanout, uint32_t width, uint32_t height, int enabled)
{
    if (scanout >= g->config.scanouts) return;
    EnterCriticalSection(&g->display_lock);
    g->displays[scanout].width = width;
    g->displays[scanout].height = height;
    g->displays[scanout].enabled = enabled;
    LeaveCriticalSection(&g->display_lock);
    g->events_read |= 1;  // VIRTIO_GPU_EVENT_DISPLAY
    vgpu_signal_config(g);
}

void bvgpu_set_crop_top(bvgpu *g, uint32_t rows) { g->crop_top = rows; }

void bvgpu_get_stats(bvgpu *g, bvgpu_stats *s)
{
    *s = g->stats;
    uint64_t f = vpci_driver_features(g->pci);
    s->features_low = (uint32_t)f;
    s->features_high = (uint32_t)(f >> 32);
    s->status = vpci_status(g->pci);
    s->interrupts = vpci_interrupts(g->pci);
}
