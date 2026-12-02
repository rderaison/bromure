// Bromure's virtio-gpu for Hyper-V (HCS) guests: a virtio 1.x PCI device
// emulated in this process through the Host Device Virtualization API
// (HDV: hypervdevicevirtualization.h), the Windows counterpart of the
// macOS 27 custom Virtio GPU. The guest runs stock drivers (virtio_gpu over
// pci-hyperv, Mesa); the host keeps each scanout's pixels and hands them to
// the presenter (the session window) through callbacks.
//
// Lifecycle: bvgpu_create between HcsCreateComputeSystem and
// HcsStartComputeSystem (the HCS document names the device: see
// bvgpu_flexible_iov_json), bvgpu_destroy after the system ends.
#ifndef BROMURE_VGPU_H
#define BROMURE_VGPU_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct bvgpu bvgpu;

enum { BVGPU_MAX_SCANOUTS = 4 };

typedef struct bvgpu_rect { uint32_t x, y, width, height; } bvgpu_rect;

typedef struct bvgpu_callbacks {
    void *context;
    // A scanout's picture changed (damage in scanout coordinates), or its
    // size/binding did (width or height 0: disabled). Called on the
    // device's worker thread; read pixels with bvgpu_lock_scanout.
    void (*scanout_changed)(void *context, uint32_t scanout, bvgpu_rect damage);
    // The guest's cursor image (64x64 BGRA, hotspot) or position changed.
    void (*cursor_changed)(void *context, uint32_t scanout, int32_t x, int32_t y,
                           const uint8_t *image_or_null, uint32_t hot_x, uint32_t hot_y);
    // A line of diagnostics.
    void (*log)(void *context, const char *line);
} bvgpu_callbacks;

typedef struct bvgpu_config {
    uint32_t scanouts;        // 1..BVGPU_MAX_SCANOUTS
    uint32_t width, height;   // the preferred mode of scanout 0
    int enable_virgl;         // advertise VIRTIO_GPU_F_VIRGL (3D through the renderer)
} bvgpu_config;

// The HCS document's FlexibleIov entry for this device, as JSON
// ("<instance guid>": {...}): the caller puts it in VirtualMachine.Devices.FlexibleIov.
const char *bvgpu_flexible_iov_json(void);

// The VM's device host (HDV): one per compute system, made between
// HcsCreateComputeSystem and its start, for every emulated device (the
// GPU, the sound card). Returns 0 or an HRESULT.
int bromure_hdv_host(void *compute_system, void **host);

// `hdv_host` from bromure_hdv_host. Returns NULL on failure (see `error`).
bvgpu *bvgpu_create(void *hdv_host, const bvgpu_config *config, const bvgpu_callbacks *callbacks,
                    char *error, int error_size);
void bvgpu_destroy(bvgpu *gpu);

// The preferred mode of a scanout (a resize of the session window); the
// guest is told through a display-change event.
void bvgpu_set_display(bvgpu *gpu, uint32_t scanout, uint32_t width, uint32_t height, int enabled);

// The scanout's current BGRA pixels (top-down), valid until the unlock,
// which every call needs (whatever it returns). Returns 0 (NULL pixels)
// when the scanout shows nothing.
int bvgpu_lock_scanout(bvgpu *gpu, uint32_t scanout, const uint8_t **pixels, uint32_t *width,
                       uint32_t *height, uint32_t *stride);
void bvgpu_unlock_scanout(bvgpu *gpu, uint32_t scanout);

// Draws scanout 0 into `hwnd` (client size cw x ch) on the GPU when it shows
// a 3D resource: call from the window's thread, on WM_PAINT. Returns 0 when
// it didn't (a 2D scanout, no renderer): the caller blits the BGRA pixels.
// The window class needs CS_OWNDC.
int bvgpu_present(bvgpu *gpu, void *hwnd, uint32_t cw, uint32_t ch);

// The next 3D flush also reads the scanout back into the BGRA copy
// bvgpu_lock_scanout gives (snapshots, while a window presents on the GPU).
void bvgpu_request_readback(bvgpu *gpu);

// The top `rows` of scanout 0 aren't shown (native chrome: the window draws
// its own tab strip and toolbar in place of Chromium's).
void bvgpu_set_crop_top(bvgpu *gpu, uint32_t rows);

// Counters, for diagnostics.
typedef struct bvgpu_stats {
    uint64_t commands, flushes, transfers, transfer_bytes, interrupts, errors;
    uint32_t features_low, features_high, status;
} bvgpu_stats;
void bvgpu_get_stats(bvgpu *gpu, bvgpu_stats *stats);

#ifdef __cplusplus
}
#endif
#endif
