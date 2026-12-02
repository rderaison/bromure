// Internal state of the virtio-gpu device (vgpu.c, vgpu_cmd.c, vgpu_virgl.c).
#ifndef BROMURE_VGPU_INTERNAL_H
#define BROMURE_VGPU_INTERNAL_H

#include <windows.h>
#include <computecore.h>
#include <hypervdevicevirtualization.h>
#include <stdint.h>
#include "bromure_vgpu.h"

typedef struct vqueue {
    uint16_t size, msix_vector, enabled, notify_off;
    uint64_t desc, driver, device_area;
    uint16_t last_avail, used_idx;
} vqueue;

typedef struct msix_entry { uint32_t addr_lo, addr_hi, data, control; } msix_entry;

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
    HDV_HOST host;
    HDV_DEVICE device;
    HANDLE thread, wake;
    volatile int stopping;
    CRITICAL_SECTION lock;      // the transport's state (config space, BAR0, queues' registers)
    uint32_t cfg[64];           // PCI configuration space (256 bytes)
    uint64_t device_features, driver_features;
    uint32_t device_feature_select, driver_feature_select;
    uint16_t config_msix_vector, queue_select;
    uint8_t status, config_generation, isr;
    vqueue queues[2];
    msix_entry msix[3];
    uint32_t msix_pending;
    uint32_t events_read, num_capsets;
    display displays[BVGPU_MAX_SCANOUTS];
    // The GPU (worker thread).
    uint8_t *request, *reply;
    SRWLOCK res_lock;
    resource *resources[VGPU_RES_BUCKETS];
    scanout scanouts[BVGPU_MAX_SCANOUTS];
    int virgl;                  // negotiated
    void *renderer;             // vgpu_remote.c's state (the worker)
    void *present;              // vgpu_present.c's state
    volatile int want_readback; // a snapshot asked for the pixels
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
// A 3D command: fills reply (a header and maybe data); returns 0 when the
// reply waits for a fence (the worker answers it later).
void vgpu_virgl_readback(bvgpu *g, resource *r);
int vgpu_virgl_present(bvgpu *g, uint32_t res, HANDLE worker_handle, uint32_t w, uint32_t h, uint32_t sx, uint32_t sy);
HANDLE vgpu_virgl_process(bvgpu *g);

// vgpu_present.c
void vgpu_present_flush(bvgpu *g, resource *r);
void vgpu_present_destroy(bvgpu *g);

const uint8_t *vgpu_virgl_cursor(bvgpu *g, uint32_t id, uint32_t *w, uint32_t *h);
int vgpu_virgl_command(bvgpu *g, uint32_t type, const uint8_t *req, uint32_t req_len, uint8_t *reply, uint32_t *reply_len);

#endif
