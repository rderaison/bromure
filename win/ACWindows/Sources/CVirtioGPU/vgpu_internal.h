// Internal state of the virtio-gpu (vgpu.c, vgpu_cmd.c, vgpu_remote.c, vgpu_present.c).
#ifndef BROMURE_VGPU_INTERNAL_H
#define BROMURE_VGPU_INTERNAL_H

#include <windows.h>
#include <computecore.h>
#include <hypervdevicevirtualization.h>
#include <stdint.h>
#include "bromure_vgpu.h"
#include "vpci.h"

typedef struct backing_entry { uint64_t addr; uint32_t length; uint64_t start; } backing_entry;

typedef struct resource {
    uint32_t id, format, width, height, stride;
    uint8_t *pixels;            // host copy, BGRA, stride bytes per row (2D resources)
    backing_entry *backing;     // guest pages, in order
    uint32_t nbacking;
    uint64_t backing_size;
    int is_3d;
    struct resource *next;
} resource;

typedef struct scanout {
    uint32_t resource_id;
    bvgpu_rect rect;
    SRWLOCK lock;               // held shared by the presenter while it reads
} scanout;

typedef struct display { uint32_t width, height, enabled; } display;

enum { VGPU_MAX_REPLY = 64 * 1024, VGPU_RES_BUCKETS = 256 };

struct bvgpu {
    bvgpu_config config;
    bvgpu_callbacks cb;
    vpci *pci;                  // the transport (vpci.c)
    uint32_t events_read, num_capsets;
    CRITICAL_SECTION display_lock;  // displays[]: the window asks, the guest reads
    display displays[BVGPU_MAX_SCANOUTS];
    // The GPU (the transport's worker thread).
    SRWLOCK res_lock;
    resource *resources[VGPU_RES_BUCKETS];
    scanout scanouts[BVGPU_MAX_SCANOUTS];
    int virgl;                  // negotiated
    void *renderer;             // vgpu_remote.c's state (the worker)
    void *present;              // vgpu_present.c's state
    volatile int want_readback; // a snapshot asked for the pixels
    volatile uint32_t crop_top; // scanout rows the window hides (native chrome)
    bvgpu_stats stats;
};

void vgpu_log(bvgpu *g, const char *fmt, ...);
int vgpu_read(bvgpu *g, uint64_t gpa, void *dst, uint32_t len);
int vgpu_write(bvgpu *g, uint64_t gpa, const void *src, uint32_t len);
void vgpu_signal_config(bvgpu *g);

// vgpu_cmd.c
void vgpu_command(bvgpu *g, unsigned queue, const uint8_t *req, uint32_t req_len, uint8_t *reply, uint32_t *reply_len);
void vgpu_reset_resources(bvgpu *g);
resource *vgpu_find_resource(bvgpu *g, uint32_t id);
int vgpu_backing_read(bvgpu *g, resource *r, uint64_t offset, void *dst, uint32_t len);
int vgpu_backing_write(bvgpu *g, resource *r, uint64_t offset, const void *src, uint32_t len);

// vgpu_remote.c (3D through the renderer worker, bromure-gpu.exe)
int vgpu_virgl_available(bvgpu *g);
void vgpu_virgl_shutdown(bvgpu *g);
void vgpu_poll(bvgpu *g);
void vgpu_virgl_readback(bvgpu *g, resource *r);
int vgpu_virgl_present(bvgpu *g, uint32_t res, HANDLE worker_handle, uint32_t w, uint32_t h, uint32_t sx, uint32_t sy);
HANDLE vgpu_virgl_process(bvgpu *g);

// vgpu_present.c
void vgpu_present_flush(bvgpu *g, resource *r);
void vgpu_present_destroy(bvgpu *g);

const uint8_t *vgpu_virgl_cursor(bvgpu *g, uint32_t id, uint32_t *w, uint32_t *h);
// A 3D command: fills reply (a header and maybe data).
int vgpu_virgl_command(bvgpu *g, uint32_t type, const uint8_t *req, uint32_t req_len, uint8_t *reply, uint32_t *reply_len);

#endif
