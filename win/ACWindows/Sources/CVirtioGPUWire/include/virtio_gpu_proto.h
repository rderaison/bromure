// The virtio-gpu wire format (virtio 1.2, section 5.7; Linux's
// include/uapi/linux/virtio_gpu.h). Little-endian, as is the host.
#ifndef BROMURE_VIRTIO_GPU_PROTO_H
#define BROMURE_VIRTIO_GPU_PROTO_H
#include <stdint.h>

enum virtio_gpu_ctrl_type {
    VIRTIO_GPU_CMD_GET_DISPLAY_INFO = 0x0100,
    VIRTIO_GPU_CMD_RESOURCE_CREATE_2D,
    VIRTIO_GPU_CMD_RESOURCE_UNREF,
    VIRTIO_GPU_CMD_SET_SCANOUT,
    VIRTIO_GPU_CMD_RESOURCE_FLUSH,
    VIRTIO_GPU_CMD_TRANSFER_TO_HOST_2D,
    VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING,
    VIRTIO_GPU_CMD_RESOURCE_DETACH_BACKING,
    VIRTIO_GPU_CMD_GET_CAPSET_INFO,
    VIRTIO_GPU_CMD_GET_CAPSET,
    VIRTIO_GPU_CMD_GET_EDID,
    VIRTIO_GPU_CMD_RESOURCE_ASSIGN_UUID,
    VIRTIO_GPU_CMD_RESOURCE_CREATE_BLOB,
    VIRTIO_GPU_CMD_SET_SCANOUT_BLOB,

    VIRTIO_GPU_CMD_CTX_CREATE = 0x0200,
    VIRTIO_GPU_CMD_CTX_DESTROY,
    VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE,
    VIRTIO_GPU_CMD_CTX_DETACH_RESOURCE,
    VIRTIO_GPU_CMD_RESOURCE_CREATE_3D,
    VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D,
    VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D,
    VIRTIO_GPU_CMD_SUBMIT_3D,
    VIRTIO_GPU_CMD_RESOURCE_MAP_BLOB,
    VIRTIO_GPU_CMD_RESOURCE_UNMAP_BLOB,

    VIRTIO_GPU_CMD_UPDATE_CURSOR = 0x0300,
    VIRTIO_GPU_CMD_MOVE_CURSOR,

    VIRTIO_GPU_RESP_OK_NODATA = 0x1100,
    VIRTIO_GPU_RESP_OK_DISPLAY_INFO,
    VIRTIO_GPU_RESP_OK_CAPSET_INFO,
    VIRTIO_GPU_RESP_OK_CAPSET,
    VIRTIO_GPU_RESP_OK_EDID,
    VIRTIO_GPU_RESP_OK_RESOURCE_UUID,
    VIRTIO_GPU_RESP_OK_MAP_INFO,

    VIRTIO_GPU_RESP_ERR_UNSPEC = 0x1200,
    VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY,
    VIRTIO_GPU_RESP_ERR_INVALID_SCANOUT_ID,
    VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID,
    VIRTIO_GPU_RESP_ERR_INVALID_CONTEXT_ID,
    VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER,
};

#define VIRTIO_GPU_FLAG_FENCE (1u << 0)
#define VIRTIO_GPU_FLAG_INFO_RING_IDX (1u << 1)

#pragma pack(push, 1)
struct virtio_gpu_ctrl_hdr { uint32_t type, flags; uint64_t fence_id; uint32_t ctx_id; uint8_t ring_idx, padding[3]; };
struct virtio_gpu_cursor_pos { uint32_t scanout_id, x, y, padding; };
struct virtio_gpu_update_cursor {
    struct virtio_gpu_ctrl_hdr hdr; struct virtio_gpu_cursor_pos pos; uint32_t resource_id, hot_x, hot_y, padding;
};
struct virtio_gpu_rect { uint32_t x, y, width, height; };
struct virtio_gpu_resource_unref { struct virtio_gpu_ctrl_hdr hdr; uint32_t resource_id, padding; };
struct virtio_gpu_resource_create_2d { struct virtio_gpu_ctrl_hdr hdr; uint32_t resource_id, format, width, height; };
struct virtio_gpu_set_scanout { struct virtio_gpu_ctrl_hdr hdr; struct virtio_gpu_rect r; uint32_t scanout_id, resource_id; };
struct virtio_gpu_resource_flush { struct virtio_gpu_ctrl_hdr hdr; struct virtio_gpu_rect r; uint32_t resource_id, padding; };
struct virtio_gpu_transfer_to_host_2d {
    struct virtio_gpu_ctrl_hdr hdr; struct virtio_gpu_rect r; uint64_t offset; uint32_t resource_id, padding;
};
struct virtio_gpu_mem_entry { uint64_t addr; uint32_t length, padding; };
struct virtio_gpu_resource_attach_backing { struct virtio_gpu_ctrl_hdr hdr; uint32_t resource_id, nr_entries; };
struct virtio_gpu_resource_detach_backing { struct virtio_gpu_ctrl_hdr hdr; uint32_t resource_id, padding; };
struct virtio_gpu_display_one { struct virtio_gpu_rect r; uint32_t enabled, flags; };
struct virtio_gpu_resp_display_info { struct virtio_gpu_ctrl_hdr hdr; struct virtio_gpu_display_one pmodes[16]; };
struct virtio_gpu_cmd_get_edid { struct virtio_gpu_ctrl_hdr hdr; uint32_t scanout, padding; };
struct virtio_gpu_resp_edid { struct virtio_gpu_ctrl_hdr hdr; uint32_t size, padding; uint8_t edid[1024]; };

// 3D
struct virtio_gpu_box { uint32_t x, y, z, w, h, d; };
struct virtio_gpu_transfer_host_3d {
    struct virtio_gpu_ctrl_hdr hdr; struct virtio_gpu_box box; uint64_t offset;
    uint32_t resource_id, level, stride, layer_stride;
};
struct virtio_gpu_resource_create_3d {
    struct virtio_gpu_ctrl_hdr hdr; uint32_t resource_id, target, format, bind, width, height, depth, array_size,
        last_level, nr_samples, flags, padding;
};
struct virtio_gpu_ctx_create { struct virtio_gpu_ctrl_hdr hdr; uint32_t nlen, context_init; char debug_name[64]; };
struct virtio_gpu_ctx_destroy { struct virtio_gpu_ctrl_hdr hdr; };
struct virtio_gpu_ctx_resource { struct virtio_gpu_ctrl_hdr hdr; uint32_t resource_id, padding; };
struct virtio_gpu_cmd_submit { struct virtio_gpu_ctrl_hdr hdr; uint32_t size, num_in_fences; };
struct virtio_gpu_get_capset_info { struct virtio_gpu_ctrl_hdr hdr; uint32_t capset_index, padding; };
struct virtio_gpu_resp_capset_info {
    struct virtio_gpu_ctrl_hdr hdr; uint32_t capset_id, capset_max_version, capset_max_size, padding;
};
struct virtio_gpu_get_capset { struct virtio_gpu_ctrl_hdr hdr; uint32_t capset_id, capset_version; };
struct virtio_gpu_resp_capset { struct virtio_gpu_ctrl_hdr hdr; uint8_t capset_data[]; };
#pragma pack(pop)

enum virtio_gpu_formats {
    VIRTIO_GPU_FORMAT_B8G8R8A8_UNORM = 1,
    VIRTIO_GPU_FORMAT_B8G8R8X8_UNORM = 2,
    VIRTIO_GPU_FORMAT_A8R8G8B8_UNORM = 3,
    VIRTIO_GPU_FORMAT_X8R8G8B8_UNORM = 4,
    VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM = 67,
    VIRTIO_GPU_FORMAT_X8B8G8R8_UNORM = 68,
    VIRTIO_GPU_FORMAT_A8B8G8R8_UNORM = 121,
    VIRTIO_GPU_FORMAT_R8G8B8X8_UNORM = 134,
};

#endif
