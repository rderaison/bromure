// The protocol between the virtio-gpu (the session process) and its
// renderer worker (bromure-gpu.exe), over the worker's stdin and stdout.
// The worker never sees guest memory: guest bytes travel as copies
// ("blobs") with the command that needs them, and bytes for the guest come
// back the same way, as the macOS worker's immutable copies.
//
// Request:  u32 size | u32 kind | u32 cmd_len | cmd | u32 nblobs | blob*
// Reply:    u32 size | u32 status | u32 data_len | data | u32 nblobs | blob*
// blob:     u32 resource | u64 offset | u32 len | bytes
// (`size` counts the bytes after itself; all little-endian.)
#ifndef BROMURE_VGPU_WIRE_H
#define BROMURE_VGPU_WIRE_H
#include <stdint.h>
#include <string.h>

enum vgpu_wire_kind {
    // Hello: reply data = u32 capset count.
    VGPU_WIRE_INIT = 1,
    // A virtio-gpu 3D command (the guest's bytes). Request blobs: guest
    // bytes to put in resources' shadows first (a resource's attach: one
    // blob of length 0 whose offset is the backing's size). Reply data:
    // the virtio-gpu reply; reply blobs: shadow bytes for the guest.
    VGPU_WIRE_COMMAND = 2,
    // The scanout into the shared texture: cmd = u32 resource, u64 handle
    // (an NT handle duplicated into the worker), u32 width, u32 height,
    // u32 src_x, u32 src_y. Reply status only.
    VGPU_WIRE_PRESENT = 3,
    // A 3D resource's cursor image: cmd = u32 resource; reply data = u32 w,
    // u32 h, BGRA (at most 64x64).
    VGPU_WIRE_CURSOR = 4,
    // A 3D resource's pixels, BGRA top-down: cmd = u32 resource; reply data
    // = the pixels (snapshots).
    VGPU_WIRE_READBACK = 5,
};

enum { VGPU_WIRE_MAX_MESSAGE = 64u << 20 };

// The transfers inside a VirGL command stream that read or write guest
// memory (on Linux the renderer reads the guest's pages directly):
// TRANSFER3D (43: res, level, usage, stride, layer_stride, x, y, z, w, h,
// d, data_offset, direction 1 = to host, 2 = from host) and COPY_TRANSFER3D
// (45: dst..., src_res at 11, src_offset at 12): `fn` gets each one's
// resource, offset, length and whether it uploads (guest -> host).
static inline uint64_t vgpu_wire_box_bytes(const uint32_t *t)
{
    uint64_t stride = t[3], layer = t[4], w = t[8], h = t[9] ? t[9] : 1, d = t[10] ? t[10] : 1;
    if (!stride) return w * h * d * 16;  // the format's size isn't known here: generous
    return (d - 1) * layer + h * stride;
}

typedef void (*vgpu_wire_range_fn)(void *ctx, uint32_t res, uint64_t offset, uint64_t len, int upload);

static inline void vgpu_wire_stream_ranges(const uint32_t *w, uint32_t nw, vgpu_wire_range_fn fn, void *ctx)
{
    for (uint32_t i = 0; i < nw;) {
        uint32_t op = w[i] & 0xff, len = w[i] >> 16;
        if (i + len >= nw) break;
        const uint32_t *t = w + i + 1;
        if (op == 43 && len >= 13 && (t[12] == 1 || t[12] == 2)) fn(ctx, t[0], t[11], vgpu_wire_box_bytes(t), t[12] == 1);
        else if (op == 45 && len >= 13) fn(ctx, t[11], t[12], vgpu_wire_box_bytes(t), 1);
        i += len + 1;
    }
}

// A growable byte buffer for building messages.
typedef struct vgpu_buf { uint8_t *p; uint32_t len, cap; int failed; } vgpu_buf;

#endif
