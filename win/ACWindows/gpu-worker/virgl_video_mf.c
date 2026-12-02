// Hardware H.264 decode for the browser's VirGL renderer on Windows (macOS:
// tools/gpu/virgl-video-videotoolbox.m, whose structure and bounds this
// follows): Windows' H.264 decoder (Media Foundation) on a hardware D3D11
// device, so the GPU's video engine decodes; each picture is read back and
// handed to vrend_video.c, which uploads its planes into the guest's
// textures. Built into virglrenderer by scripts/build-virgl.sh.
//
// Guest addresses never enter this backend: compressed data and the picture
// descriptions were already copied into renderer-owned memory, and every
// size and count from the guest is bounded before use.
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include "virgl_video.h"
#include "virgl_video_hw.h"
#include "virgl_hw.h"
#include "virgl_util.h"

#define VIDEO_MAX_BYTES (8u * 1024u * 1024u)
#define VIDEO_MAX_DIMENSION 4096u

// The GUIDs used (rather than depending on which import libraries define them).
static const GUID kCLSID_MSH264Decoder = {0x62CE7E72, 0x4C71, 0x4d20, {0xB1, 0x5D, 0x45, 0x28, 0x31, 0xA8, 0x7D, 0x9D}};
static const GUID kIID_IMFTransform = {0xbf94c121, 0x5b05, 0x4e6f, {0x80, 0x00, 0xba, 0x59, 0x89, 0x61, 0x41, 0x4d}};
static const GUID kMFMediaType_Video = {0x73646976, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};
static const GUID kMFVideoFormat_H264 = {0x34363248, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};
static const GUID kMFVideoFormat_NV12 = {0x3231564E, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};
static const GUID kMF_MT_MAJOR_TYPE = {0x48eba18e, 0xf8c9, 0x4687, {0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f}};
static const GUID kMF_MT_SUBTYPE = {0xf7e34c9a, 0x42e8, 0x4714, {0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5}};
static const GUID kMF_MT_FRAME_SIZE = {0x1652c33d, 0xd6b2, 0x4012, {0xb8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xa3, 0x7d}};
static const GUID kMF_MT_INTERLACE_MODE = {0xe2724bb8, 0xe676, 0x4806, {0xb4, 0xb2, 0xa8, 0xd6, 0xef, 0xb4, 0x4c, 0xcd}};
static const GUID kMF_MT_DEFAULT_STRIDE = {0x644b4e48, 0x1e02, 0x4516, {0xb0, 0xeb, 0xc0, 0x1c, 0xa9, 0xd4, 0x9a, 0xc6}};
static const GUID kMF_LOW_LATENCY = {0x9c27891a, 0xed7a, 0x40e1, {0x88, 0xe8, 0xb2, 0x27, 0x27, 0xa0, 0x24, 0xee}};
static const GUID kMF_SA_D3D11_AWARE = {0x206b4fc8, 0xfcf9, 0x4c51, {0xaf, 0xe3, 0x97, 0x64, 0x36, 0x9e, 0x33, 0xa0}};
static const GUID kIID_IMFDXGIBuffer = {0xe7174cfa, 0x1c9e, 0x48b1, {0x88, 0x66, 0x62, 0x62, 0x26, 0xbf, 0xc2, 0x58}};
static const GUID kIID_IMF2DBuffer = {0x7DC9D5F9, 0x9ED9, 0x44ec, {0x9B, 0xBF, 0x06, 0x00, 0xBB, 0x58, 0x9F, 0xBB}};
static const GUID kIID_ID3D11Texture2D = {0x6f15aaf2, 0xd208, 0x4e89, {0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c}};
static const GUID kIID_ID3D10Multithread = {0x9B7E4E00, 0x342C, 0x4106, {0xA1, 0x9F, 0x4F, 0x27, 0x04, 0xF6, 0x89, 0xF0}};
static const GUID kIID_ID3D11VideoDevice = {0x10EC4D5B, 0x975A, 0x4689, {0xB9, 0xE4, 0xD0, 0xAA, 0xC3, 0x0F, 0xE3, 0x33}};
static const GUID kD3D11_DECODER_PROFILE_H264_VLD_NOFGT = {0x1b81be68, 0xa0c7, 0x11d3, {0xb9, 0x84, 0x00, 0xc0, 0x4f, 0x2e, 0x73, 0xc5}};

struct virgl_video_codec {
    struct virgl_video_create_codec_args args;
    IMFTransform *mft;
    bool hardware, broken;  // broken: no decoder could be made (not retried)
    unsigned char parameters[8192];
    size_t parameters_length;
    int error;
    uint32_t diagnostic_id;
    unsigned frame_count;
    LONGLONG time;
    UINT32 out_width, out_height, out_stride;  // the decoder's output (aligned)
};
struct virgl_video_buffer {
    struct virgl_video_create_buffer_args args;
    uint8_t *frame;  // NV12, width x height, tightly packed
    bool has_frame;
    uint32_t id;
    uint64_t reserved_bytes;
};

static struct virgl_video_callbacks callbacks;
static unsigned codec_count, buffer_count;
static uint64_t video_buffer_bytes;
static uint32_t next_buffer_id, next_codec_id;
static unsigned decoded_frames;
static bool initialized;
static ID3D11Device *device;
static ID3D11DeviceContext *immediate;
static IMFDXGIDeviceManager *manager;
static UINT manager_token;
static ID3D11Texture2D *staging;
static D3D11_TEXTURE2D_DESC staging_desc;

static uint64_t video_buffer_reservation(unsigned width, unsigned height) {
    return (uint64_t)width * height * 3 / 2;
}
static uint64_t video_buffer_budget(void) {
    MEMORYSTATUSEX m = {.dwLength = sizeof m};
    uint64_t budget = GlobalMemoryStatusEx(&m) ? m.ullTotalPhys / 32 : (UINT64_C(256) << 20);
    if (budget < (UINT64_C(128) << 20)) budget = UINT64_C(128) << 20;
    if (budget > (UINT64_C(512) << 20)) budget = UINT64_C(512) << 20;
    return budget;
}
static bool supported(enum pipe_video_profile profile) {
    return profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_BASELINE ||
           profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_CONSTRAINED_BASELINE ||
           profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN ||
           profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH;
}

// --- H.264 parameter sets (the guest's VA-API gives parsed fields) -----------
// Finite RBSP encoder: all guest-derived variable-length integers are bounded
// before encoding; a failed writer never yields parameter sets.
struct bits { uint8_t data[4096]; size_t pos; bool failed; };
static void bit(struct bits *b, unsigned value) {
    if (b->pos >= sizeof(b->data) * 8) { b->failed = true; return; }
    if (value & 1) b->data[b->pos / 8] |= 1u << (7 - b->pos % 8);
    ++b->pos;
}
static void fixed(struct bits *b, uint32_t value, unsigned count) {
    for (unsigned i = count; i; --i) bit(b, value >> (i - 1));
}
static void ue(struct bits *b, uint32_t value) {
    if (value == UINT32_MAX) { b->failed = true; return; }
    uint32_t code = value + 1; unsigned count = 0;
    for (uint32_t n = code; n > 1; n >>= 1) ++count;
    for (unsigned i = 0; i < count; ++i) bit(b, 0);
    fixed(b, code, count + 1);
}
static void se(struct bits *b, int32_t value) {
    if (value < -32767 || value > 32767) { b->failed = true; return; }
    ue(b, value <= 0 ? (uint32_t)(-value * 2) : (uint32_t)(value * 2 - 1));
}
static size_t finish_nal(struct bits *b, uint8_t header, uint8_t *out, size_t capacity) {
    bit(b, 1); while (b->pos % 8) bit(b, 0);
    if (b->failed || !capacity) return 0;
    size_t length = 1; unsigned zeros = 0; out[0] = header;
    for (size_t i = 0; i < b->pos / 8; ++i) {
        uint8_t value = b->data[i];
        if (zeros == 2 && value <= 3) {
            if (length >= capacity) return 0;
            out[length++] = 3; zeros = 0;
        }
        if (length >= capacity) return 0;
        out[length++] = value; zeros = value ? 0 : zeros + 1;
    }
    return length;
}
struct reader { uint8_t bytes[128]; size_t length, pos; bool failed; };
static unsigned readbit(struct reader *r) {
    if (r->pos >= r->length * 8) { r->failed = true; return 0; }
    unsigned result = (r->bytes[r->pos / 8] >> (7 - r->pos % 8)) & 1;
    ++r->pos; return result;
}
static uint32_t readue(struct reader *r) {
    unsigned count = 0;
    while (!readbit(r) && !r->failed) if (++count > 16) { r->failed = true; break; }
    uint32_t value = 1;
    for (unsigned i = 0; i < count; ++i) value = (value << 1) | readbit(r);
    return value - 1;
}
static bool slice_pps_id(const uint8_t *nal, size_t length, uint32_t *id) {
    struct reader r = {0}; unsigned zeros = 0;
    for (size_t i = 1; i < length && r.length < sizeof(r.bytes); ++i) {
        uint8_t v = nal[i];
        if (zeros == 2 && v == 3) { zeros = 0; continue; }
        r.bytes[r.length++] = v; zeros = v ? 0 : zeros + 1;
    }
    (void)readue(&r); (void)readue(&r); *id = readue(&r);
    return !r.failed && *id <= 255;
}
// VA/Gallium IQ matrices use raster order; H.264 writes diagonal scan order.
static bool scaling_list(struct bits *b, const uint8_t *values, unsigned width, bool required) {
    unsigned count = width * width; bool empty = true;
    for (unsigned i = 0; i < count; ++i) if (values[i]) empty = false;
    if (empty && required) return false;
    bit(b, 1); int last = 8;
    for (unsigned diagonal = 0; diagonal < 2 * width - 1; ++diagonal) {
        unsigned low = diagonal >= width ? diagonal - width + 1 : 0;
        unsigned high = diagonal < width ? diagonal : width - 1;
        for (unsigned n = low; n <= high; ++n) {
            unsigned row = diagonal & 1 ? n : high - (n - low);
            unsigned col = diagonal - row;
            int value = empty ? 16 : values[row * width + col];
            if (!value) return false;
            int delta = ((value - last + 128) & 255) - 128;
            se(b, delta); last = value;
        }
    }
    return !b->failed;
}
static bool build_parameters(struct virgl_video_codec *c, const struct virgl_h264_picture_desc *d, uint32_t pps_id,
                             uint8_t *sps, size_t *sps_size, uint8_t *pps, size_t *pps_size) {
    const struct virgl_h264_sps *s = &d->pps.sps;
    const struct virgl_h264_pps *p = &d->pps;
    if (s->chroma_format_idc != 1 || s->bit_depth_luma_minus8 || s->bit_depth_chroma_minus8 ||
        !s->frame_mbs_only_flag || s->separate_colour_plane_flag ||
        s->pic_order_cnt_type > 2 || s->log2_max_frame_num_minus4 > 12 ||
        s->log2_max_pic_order_cnt_lsb_minus4 > 12 || s->max_num_ref_frames > 16 || d->num_ref_frames > 16 ||
        d->num_ref_idx_l0_active_minus1 > 31 || d->num_ref_idx_l1_active_minus1 > 31 ||
        p->num_slice_groups_minus1 || p->weighted_bipred_idc > 2 ||
        p->num_ref_idx_l0_default_active_minus1 > 31 || p->num_ref_idx_l1_default_active_minus1 > 31)
        return false;
    unsigned profile = c->args.profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH ? 100 :
                       c->args.profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN ? 77 : 66;
    struct bits b = {0}; fixed(&b, profile, 8);
    fixed(&b, c->args.profile == PIPE_VIDEO_PROFILE_MPEG4_AVC_CONSTRAINED_BASELINE ? 0xc0 : 0, 8);
    fixed(&b, s->level_idc ? s->level_idc : 51, 8); ue(&b, 0);
    if (profile == 100) { ue(&b, 1); ue(&b, 0); ue(&b, 0); bit(&b, 0); bit(&b, 0); }
    ue(&b, s->log2_max_frame_num_minus4); ue(&b, s->pic_order_cnt_type);
    if (!s->pic_order_cnt_type) ue(&b, s->log2_max_pic_order_cnt_lsb_minus4);
    else if (s->pic_order_cnt_type == 1) {
        bit(&b, s->delta_pic_order_always_zero_flag); se(&b, s->offset_for_non_ref_pic);
        se(&b, s->offset_for_top_to_bottom_field); ue(&b, s->num_ref_frames_in_pic_order_cnt_cycle);
        for (unsigned i = 0; i < s->num_ref_frames_in_pic_order_cnt_cycle; ++i) se(&b, s->offset_for_ref_frame[i]);
    }
    ue(&b, d->num_ref_frames ? d->num_ref_frames : s->max_num_ref_frames); bit(&b, 0);
    unsigned mbw = (c->args.width + 15) / 16, mbh = (c->args.height + 15) / 16;
    ue(&b, mbw - 1); ue(&b, mbh - 1); bit(&b, 1); bit(&b, s->direct_8x8_inference_flag);
    unsigned right = mbw * 16 - c->args.width, bottom = mbh * 16 - c->args.height;
    bit(&b, right || bottom);
    if (right || bottom) { ue(&b, 0); ue(&b, right / 2); ue(&b, 0); ue(&b, bottom / 2); }
    // VUI with only the bitstream restriction: no reordering, so Windows'
    // decoder hands each picture back as soon as it's decoded (VA-API's
    // model; the guest orders the pictures). Without it, the decoder
    // assumes the deepest reorder buffer and holds pictures back.
    unsigned refs = d->num_ref_frames ? d->num_ref_frames : s->max_num_ref_frames;
    bit(&b, 1);
    bit(&b, 0); bit(&b, 0); bit(&b, 0); bit(&b, 0); bit(&b, 0);  // aspect, overscan, signal, chroma loc, timing
    bit(&b, 0); bit(&b, 0); bit(&b, 0);                          // NAL HRD, VCL HRD, pic_struct
    bit(&b, 1);                                                   // bitstream_restriction_flag
    bit(&b, 1); ue(&b, 2); ue(&b, 1); ue(&b, 16); ue(&b, 16);     // mv over boundaries, bytes/bits limits, mv lengths
    ue(&b, 0); ue(&b, refs ? refs : 1);                           // max_num_reorder_frames, max_dec_frame_buffering
    *sps_size = finish_nal(&b, 0x67, sps, 4096);
    memset(&b, 0, sizeof(b)); ue(&b, pps_id); ue(&b, 0);
    bit(&b, p->entropy_coding_mode_flag); bit(&b, p->bottom_field_pic_order_in_frame_present_flag);
    // VA-API supplies effective slice reference counts rather than PPS defaults.
    ue(&b, 0); ue(&b, d->num_ref_idx_l0_active_minus1); ue(&b, d->num_ref_idx_l1_active_minus1);
    bit(&b, p->weighted_pred_flag); fixed(&b, p->weighted_bipred_idc, 2);
    se(&b, p->pic_init_qp_minus26); se(&b, p->pic_init_qs_minus26); se(&b, p->chroma_qp_index_offset);
    bit(&b, p->deblocking_filter_control_present_flag); bit(&b, p->constrained_intra_pred_flag);
    bit(&b, p->redundant_pic_cnt_present_flag);
    if (profile == 100) {
        bit(&b, p->transform_8x8_mode_flag); bit(&b, 1);
        for (unsigned i = 0; i < 6; ++i)
            if (!scaling_list(&b, p->ScalingList4x4[i], 4, s->seq_scaling_matrix_present_flag)) return false;
        if (p->transform_8x8_mode_flag)
            for (unsigned i = 0; i < 2; ++i)
                if (!scaling_list(&b, p->ScalingList8x8[i], 8, s->seq_scaling_matrix_present_flag)) return false;
        se(&b, p->second_chroma_qp_index_offset);
    }
    *pps_size = finish_nal(&b, 0x68, pps, 4096);
    return *sps_size && *pps_size;
}

// --- Windows' decoder ---------------------------------------------------------
static bool d3d_init(void) {
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1};
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL,
                                   D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels, 3,
                                   D3D11_SDK_VERSION, &device, NULL, &immediate);
    if (FAILED(hr)) { virgl_warn("video: no hardware D3D11 video device (%08lx)\n", hr); return false; }
    // The decoder uses the device from its own threads.
    ID3D10Multithread *mt = NULL;
    if (SUCCEEDED(ID3D11Device_QueryInterface(device, &kIID_ID3D10Multithread, (void **)&mt))) {
        ID3D10Multithread_SetMultithreadProtected(mt, TRUE);
        ID3D10Multithread_Release(mt);
    }
    // The GPU must decode H.264 itself (no point in a software decoder here).
    ID3D11VideoDevice *video = NULL;
    bool h264 = false;
    if (SUCCEEDED(ID3D11Device_QueryInterface(device, &kIID_ID3D11VideoDevice, (void **)&video))) {
        UINT n = ID3D11VideoDevice_GetVideoDecoderProfileCount(video);
        for (UINT i = 0; i < n && !h264; ++i) {
            GUID g;
            if (SUCCEEDED(ID3D11VideoDevice_GetVideoDecoderProfile(video, i, &g)) &&
                IsEqualGUID(&g, &kD3D11_DECODER_PROFILE_H264_VLD_NOFGT)) {
                BOOL ok = FALSE;
                ID3D11VideoDevice_CheckVideoDecoderFormat(video, &g, DXGI_FORMAT_NV12, &ok);
                h264 = ok;
            }
        }
        ID3D11VideoDevice_Release(video);
    }
    if (!h264) { virgl_warn("video: this GPU has no H.264 decoder\n"); return false; }
    if (FAILED(MFCreateDXGIDeviceManager(&manager_token, &manager)) ||
        FAILED(IMFDXGIDeviceManager_ResetDevice(manager, (IUnknown *)device, manager_token))) {
        virgl_warn("video: no DXGI device manager\n");
        return false;
    }
    return true;
}

static void d3d_release(void) {
    if (staging) { ID3D11Texture2D_Release(staging); staging = NULL; }
    if (manager) { IMFDXGIDeviceManager_Release(manager); manager = NULL; }
    if (immediate) { ID3D11DeviceContext_Release(immediate); immediate = NULL; }
    if (device) { ID3D11Device_Release(device); device = NULL; }
}

static HRESULT set_output_type(struct virgl_video_codec *c) {
    for (DWORD i = 0;; ++i) {
        IMFMediaType *t = NULL;
        HRESULT hr = IMFTransform_GetOutputAvailableType(c->mft, 0, i, &t);
        if (FAILED(hr)) return hr;
        GUID sub;
        if (SUCCEEDED(IMFMediaType_GetGUID(t, &kMF_MT_SUBTYPE, &sub)) && IsEqualGUID(&sub, &kMFVideoFormat_NV12)) {
            hr = IMFTransform_SetOutputType(c->mft, 0, t, 0);
            UINT64 size = 0;
            if (SUCCEEDED(hr) && SUCCEEDED(IMFMediaType_GetUINT64(t, &kMF_MT_FRAME_SIZE, &size))) {
                c->out_width = (UINT32)(size >> 32);
                c->out_height = (UINT32)size;
            }
            UINT32 stride = 0;
            c->out_stride = SUCCEEDED(IMFMediaType_GetUINT32(t, &kMF_MT_DEFAULT_STRIDE, &stride)) && (int)stride > 0
                ? stride : c->out_width;
            IMFMediaType_Release(t);
            return hr;
        }
        IMFMediaType_Release(t);
    }
}

// Windows' synchronous H.264 decoder (the one that takes a D3D11 device),
// as Media Foundation lists it; COM activation of its class as a fallback.
static HRESULT create_transform(IMFTransform **out) {
    MFT_REGISTER_TYPE_INFO in = {kMFMediaType_Video, kMFVideoFormat_H264};
    IMFActivate **list = NULL;
    UINT32 n = 0;
    HRESULT hr = MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, &in, NULL,
                           &list, &n);
    if (SUCCEEDED(hr)) {
        hr = E_FAIL;
        for (UINT32 i = 0; i < n; ++i) {
            if (FAILED(hr)) hr = IMFActivate_ActivateObject(list[i], &kIID_IMFTransform, (void **)out);
            IMFActivate_Release(list[i]);
        }
        CoTaskMemFree(list);
    }
    if (FAILED(hr)) hr = CoCreateInstance(&kCLSID_MSH264Decoder, NULL, CLSCTX_INPROC_SERVER, &kIID_IMFTransform, (void **)out);
    return hr;
}

static bool open_decoder(struct virgl_video_codec *c) {
    CoInitializeEx(NULL, COINIT_MULTITHREADED);  // this thread may be new to COM
    HRESULT hr = create_transform(&c->mft);
    if (FAILED(hr)) { virgl_warn("video: no H.264 decoder (%08lx)\n", hr); c->mft = NULL; return false; }
    IMFAttributes *attrs = NULL;
    if (SUCCEEDED(IMFTransform_GetAttributes(c->mft, &attrs)) && attrs) {
        // One picture out for each in, in decoding order (VA-API's model:
        // each decode fills the surface it names).
        IMFAttributes_SetUINT32(attrs, &kMF_LOW_LATENCY, TRUE);
        UINT32 aware = 0;
        if (SUCCEEDED(IMFAttributes_GetUINT32(attrs, &kMF_SA_D3D11_AWARE, &aware)) && aware &&
            SUCCEEDED(IMFTransform_ProcessMessage(c->mft, MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)manager)))
            c->hardware = true;
        IMFAttributes_Release(attrs);
    }
    if (!c->hardware) {
        // Decoding on the CPU would gain nothing over the guest's own decoder.
        virgl_warn("video: the decoder won't use the GPU\n");
        return false;
    }
    IMFMediaType *in = NULL;
    hr = MFCreateMediaType(&in);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(in, &kMF_MT_MAJOR_TYPE, &kMFMediaType_Video);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(in, &kMF_MT_SUBTYPE, &kMFVideoFormat_H264);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetUINT64(in, &kMF_MT_FRAME_SIZE, ((UINT64)c->args.width << 32) | c->args.height);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetUINT32(in, &kMF_MT_INTERLACE_MODE, 2 /* MFVideoInterlace_Progressive */);
    if (SUCCEEDED(hr)) hr = IMFTransform_SetInputType(c->mft, 0, in, 0);
    if (in) IMFMediaType_Release(in);
    if (SUCCEEDED(hr)) hr = set_output_type(c);
    if (SUCCEEDED(hr)) hr = IMFTransform_ProcessMessage(c->mft, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    if (SUCCEEDED(hr)) hr = IMFTransform_ProcessMessage(c->mft, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    if (FAILED(hr)) { virgl_warn("video: the decoder refused %ux%u H.264 (%08lx)\n", c->args.width, c->args.height, hr); return false; }
    virgl_warn("video: hardware H.264 decoder active (%ux%u) codec=%u\n", c->args.width, c->args.height, c->diagnostic_id);
    return true;
}

static void close_decoder(struct virgl_video_codec *c) {
    if (!c->mft) return;
    IMFTransform_ProcessMessage(c->mft, MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
    IMFTransform_Release(c->mft);
    c->mft = NULL;
    c->parameters_length = 0;
}

// The decoded picture (an NV12 texture, or system memory) into b's frame.
static bool take_output(struct virgl_video_codec *c, struct virgl_video_buffer *b, IMFSample *sample) {
    IMFMediaBuffer *mb = NULL;
    if (FAILED(IMFSample_ConvertToContiguousBuffer(sample, &mb)) && FAILED(IMFSample_GetBufferByIndex(sample, 0, &mb)))
        return false;
    const uint32_t w = b->args.width, h = b->args.height;
    bool ok = false;
    IMFDXGIBuffer *dx = NULL;
    if (SUCCEEDED(IMFMediaBuffer_QueryInterface(mb, &kIID_IMFDXGIBuffer, (void **)&dx))) {
        ID3D11Texture2D *tex = NULL;
        UINT index = 0;
        if (SUCCEEDED(IMFDXGIBuffer_GetResource(dx, &kIID_ID3D11Texture2D, (void **)&tex)) &&
            SUCCEEDED(IMFDXGIBuffer_GetSubresourceIndex(dx, &index))) {
            D3D11_TEXTURE2D_DESC d;
            ID3D11Texture2D_GetDesc(tex, &d);
            if (d.Format == DXGI_FORMAT_NV12 && d.Width >= w && d.Height >= h) {
                if (!staging || staging_desc.Width != d.Width || staging_desc.Height != d.Height) {
                    if (staging) ID3D11Texture2D_Release(staging);
                    staging = NULL;
                    D3D11_TEXTURE2D_DESC s = {.Width = d.Width, .Height = d.Height, .MipLevels = 1, .ArraySize = 1,
                                              .Format = DXGI_FORMAT_NV12, .SampleDesc = {1, 0},
                                              .Usage = D3D11_USAGE_STAGING, .CPUAccessFlags = D3D11_CPU_ACCESS_READ};
                    if (SUCCEEDED(ID3D11Device_CreateTexture2D(device, &s, NULL, &staging))) staging_desc = s;
                }
                if (staging) {
                    ID3D11DeviceContext_CopySubresourceRegion(immediate, (ID3D11Resource *)staging, 0, 0, 0, 0,
                                                              (ID3D11Resource *)tex, index, NULL);
                    D3D11_MAPPED_SUBRESOURCE m;
                    if (SUCCEEDED(ID3D11DeviceContext_Map(immediate, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &m))) {
                        const uint8_t *src = m.pData;
                        for (uint32_t y = 0; y < h; ++y) memcpy(b->frame + (size_t)y * w, src + (size_t)y * m.RowPitch, w);
                        const uint8_t *uv = src + (size_t)m.RowPitch * staging_desc.Height;
                        for (uint32_t y = 0; y < h / 2; ++y)
                            memcpy(b->frame + (size_t)w * h + (size_t)y * w, uv + (size_t)y * m.RowPitch, w);
                        ID3D11DeviceContext_Unmap(immediate, (ID3D11Resource *)staging, 0);
                        ok = true;
                    }
                }
            }
        }
        if (tex) ID3D11Texture2D_Release(tex);
        IMFDXGIBuffer_Release(dx);
    } else {
        BYTE *p = NULL;
        DWORD len = 0;
        UINT32 stride = c->out_stride, rows = c->out_height;
        if (stride >= w && rows >= h && SUCCEEDED(IMFMediaBuffer_Lock(mb, &p, NULL, &len))) {
            if ((uint64_t)stride * rows * 3 / 2 <= len) {
                for (uint32_t y = 0; y < h; ++y) memcpy(b->frame + (size_t)y * w, p + (size_t)y * stride, w);
                for (uint32_t y = 0; y < h / 2; ++y)
                    memcpy(b->frame + (size_t)w * h + (size_t)y * w, p + (size_t)stride * rows + (size_t)y * stride, w);
                ok = true;
            }
            IMFMediaBuffer_Unlock(mb);
        }
    }
    IMFMediaBuffer_Release(mb);
    return ok;
}

// Pulls what the decoder has: true when a picture went into b.
static bool drain(struct virgl_video_codec *c, struct virgl_video_buffer *b) {
    bool got = false;
    for (int guard = 0; guard < 8; ++guard) {
        MFT_OUTPUT_STREAM_INFO info = {0};
        if (FAILED(IMFTransform_GetOutputStreamInfo(c->mft, 0, &info))) return got;
        MFT_OUTPUT_DATA_BUFFER out = {0};
        IMFSample *own = NULL;
        if (!(info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
            IMFMediaBuffer *mb = NULL;
            if (FAILED(MFCreateSample(&own)) || FAILED(MFCreateMemoryBuffer(info.cbSize, &mb))) {
                if (own) IMFSample_Release(own);
                return got;
            }
            IMFSample_AddBuffer(own, mb);
            IMFMediaBuffer_Release(mb);
            out.pSample = own;
        }
        DWORD status = 0;
        HRESULT hr = IMFTransform_ProcessOutput(c->mft, 0, 1, &out, &status);
        if (out.pEvents) IMFCollection_Release(out.pEvents);
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            if (own) IMFSample_Release(own);
            if (FAILED(set_output_type(c))) return got;
            continue;
        }
        if (FAILED(hr)) {  // MF_E_TRANSFORM_NEED_MORE_INPUT: nothing more now
            if (own) IMFSample_Release(own);
            return got;
        }
        if (out.pSample) {
            if (take_output(c, b, out.pSample)) got = true;
            if (out.pSample != own) IMFSample_Release(out.pSample);
        }
        if (own) IMFSample_Release(own);
    }
    return got;
}

static bool feed(struct virgl_video_codec *c, const uint8_t *data, size_t n) {
    IMFSample *s = NULL;
    IMFMediaBuffer *mb = NULL;
    BYTE *p = NULL;
    HRESULT hr = MFCreateMemoryBuffer((DWORD)n, &mb);
    if (SUCCEEDED(hr)) hr = IMFMediaBuffer_Lock(mb, &p, NULL, NULL);
    if (SUCCEEDED(hr)) {
        memcpy(p, data, n);
        IMFMediaBuffer_Unlock(mb);
        hr = IMFMediaBuffer_SetCurrentLength(mb, (DWORD)n);
    }
    if (SUCCEEDED(hr)) hr = MFCreateSample(&s);
    if (SUCCEEDED(hr)) hr = IMFSample_AddBuffer(s, mb);
    if (SUCCEEDED(hr)) {
        IMFSample_SetSampleTime(s, c->time);
        IMFSample_SetSampleDuration(s, 333333);
        c->time += 333333;
        hr = IMFTransform_ProcessInput(c->mft, 0, s, 0);
    }
    if (s) IMFSample_Release(s);
    if (mb) IMFMediaBuffer_Release(mb);
    return SUCCEEDED(hr);
}

// --- virgl_video.h ------------------------------------------------------------
int virgl_video_init(int drm_fd, struct virgl_video_callbacks *cbs, unsigned flags) {
    (void)drm_fd; (void)flags;
    if (!cbs) return -1;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(MFStartup(MF_VERSION, MFSTARTUP_LITE))) { virgl_warn("video: Media Foundation didn't start\n"); return -1; }
    if (!d3d_init()) { d3d_release(); MFShutdown(); return -1; }
    callbacks = *cbs;
    initialized = true;
    virgl_warn("video: hardware H.264 decoding available\n");
    return 0;
}
void virgl_video_destroy(void) {
    if (!initialized) return;
    initialized = false;
    memset(&callbacks, 0, sizeof(callbacks));
    d3d_release();
    MFShutdown();
}
int virgl_video_fill_caps(union virgl_caps *caps) {
    if (!initialized || !caps) return -1;
    caps->v2.num_video_caps = 0;
    enum pipe_video_profile profiles[] = {PIPE_VIDEO_PROFILE_MPEG4_AVC_BASELINE, PIPE_VIDEO_PROFILE_MPEG4_AVC_CONSTRAINED_BASELINE,
                                          PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN, PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH};
    for (unsigned i = 0; i < 4; ++i) {
        struct virgl_video_caps *v = &caps->v2.video_caps[caps->v2.num_video_caps++];
        memset(v, 0, sizeof(*v));
        v->profile = profiles[i]; v->entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM;
        v->max_level = 51; v->max_width = VIDEO_MAX_DIMENSION; v->max_height = VIDEO_MAX_DIMENSION;
        v->prefered_format = VIRGL_FORMAT_NV12; v->max_macroblocks = 36864;
        v->npot_texture = 1; v->supports_progressive = 1;
    }
    return 0;
}
struct virgl_video_codec *virgl_video_create_codec(const struct virgl_video_create_codec_args *args) {
    if (!initialized || !args || !supported(args->profile) || args->entrypoint != PIPE_VIDEO_ENTRYPOINT_BITSTREAM ||
        args->chroma_format != PIPE_VIDEO_CHROMA_FORMAT_420 || !args->width || !args->height ||
        args->width > VIDEO_MAX_DIMENSION || args->height > VIDEO_MAX_DIMENSION ||
        ((args->width + 15) / 16) * ((args->height + 15) / 16) > 36864 ||
        (args->width & 1) || (args->height & 1) || args->max_references > 16 || codec_count >= 16) {
        virgl_warn("video: codec rejected (live codecs %u)\n", codec_count);
        return NULL;
    }
    struct virgl_video_codec *c = calloc(1, sizeof(*c));
    if (!c) return NULL;
    c->args = *args;
    if (++next_codec_id == 0) ++next_codec_id;
    c->diagnostic_id = next_codec_id;
    ++codec_count;
    return c;
}
void virgl_video_destroy_codec(struct virgl_video_codec *c) {
    if (!c) return;
    close_decoder(c);
    free(c);
    if (codec_count) --codec_count;
}
enum pipe_video_profile virgl_video_codec_profile(const struct virgl_video_codec *c) {
    return c ? c->args.profile : PIPE_VIDEO_PROFILE_UNKNOWN;
}
void *virgl_video_codec_opaque_data(struct virgl_video_codec *c) { return c ? c->args.opaque : NULL; }
struct virgl_video_buffer *virgl_video_create_buffer(const struct virgl_video_create_buffer_args *args) {
    if (!initialized || !args ||
        (args->format != PIPE_FORMAT_NV12 && args->format != PIPE_FORMAT_IYUV && args->format != PIPE_FORMAT_YV12) ||
        args->interlaced || !args->width || !args->height || args->width > VIDEO_MAX_DIMENSION ||
        args->height > VIDEO_MAX_DIMENSION || ((args->width + 15) / 16) * ((args->height + 15) / 16) > 36864 ||
        (args->width & 1) || (args->height & 1) || buffer_count >= 512)
        return NULL;
    uint64_t reservation = video_buffer_reservation(args->width, args->height);
    uint64_t budget = video_buffer_budget();
    if (video_buffer_bytes > budget || reservation > budget - video_buffer_bytes) {
        virgl_warn("video: buffer budget reached (%u buffers)\n", buffer_count);
        return NULL;
    }
    struct virgl_video_buffer *b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    b->frame = malloc((size_t)reservation);
    if (!b->frame) { free(b); return NULL; }
    b->args = *args;
    b->reserved_bytes = reservation;
    video_buffer_bytes += reservation;
    if (++next_buffer_id == 0) ++next_buffer_id;
    b->id = next_buffer_id;
    ++buffer_count;
    return b;
}
void virgl_video_destroy_buffer(struct virgl_video_buffer *b) {
    if (!b) return;
    free(b->frame);
    video_buffer_bytes -= b->reserved_bytes;
    free(b);
    if (buffer_count) --buffer_count;
}
uint32_t virgl_video_buffer_id(const struct virgl_video_buffer *b) { return b ? b->id : UINT32_MAX; }
void *virgl_video_buffer_opaque_data(struct virgl_video_buffer *b) { return b ? b->args.opaque : NULL; }
int virgl_video_begin_frame(struct virgl_video_codec *c, struct virgl_video_buffer *b) {
    if (!c || !b || c->args.width != b->args.width || c->args.height != b->args.height) return -1;
    c->error = 0;
    b->has_frame = false;
    return 0;
}
static size_t startcode(const uint8_t *p, size_t length, size_t offset, size_t *prefix) {
    for (size_t i = offset; i + 3 <= length; ++i) {
        if (p[i] || p[i + 1]) continue;
        if (p[i + 2] == 1) { *prefix = 3; return i; }
        if (i + 4 <= length && !p[i + 2] && p[i + 3] == 1) { *prefix = 4; return i; }
    }
    return length;
}
int virgl_video_decode_bitstream(struct virgl_video_codec *c, struct virgl_video_buffer *b,
                                 const union virgl_picture_desc *desc, unsigned count,
                                 const void *const *buffers, const unsigned *sizes) {
    if (!c || !b || !desc || !count || count > 128 || !buffers || !sizes || desc->base.protected_playback ||
        desc->base.key_size || desc->base.profile != c->args.profile || desc->h264.field_pic_flag)
        return -1;
    size_t total = 0;
    for (unsigned i = 0; i < count; ++i) {
        if (!buffers[i] || sizes[i] > VIDEO_MAX_BYTES - total) return -1;
        total += sizes[i];
    }
    if (!total) return -1;
    // The access unit as Annex B: parameter sets (when they change), then its slices.
    uint8_t *data = malloc(total), *annexb = malloc(total + 8192 + 512);
    if (!data || !annexb) { free(data); free(annexb); return -1; }
    size_t cursor = 0;
    for (unsigned i = 0; i < count; ++i) { memcpy(data + cursor, buffers[i], sizes[i]); cursor += sizes[i]; }
    uint8_t generated_sps[4096], generated_pps[4096];
    const uint8_t *sps = NULL, *pps = NULL;
    size_t ns = 0, np = 0, out = 0, prefix = 0;
    uint8_t *slices = malloc(total + 512);
    size_t ls = 0;
    size_t position = startcode(data, total, 0, &prefix);
    unsigned nals = 0;
    uint32_t pps_id = 0;
    bool slice = false, valid = slices && position < total;
    while (valid && position < total) {
        size_t begin = position + prefix, next_prefix = 0;
        size_t next = startcode(data, total, begin, &next_prefix), end = next;
        while (end > begin && data[end - 1] == 0) --end;
        if (begin >= end || ++nals > 128) { valid = false; break; }
        size_t n = end - begin;
        unsigned kind = data[begin] & 31;
        if (kind == 7) { sps = data + begin; ns = n; }
        else if (kind == 8) { pps = data + begin; np = n; }
        else if (kind != 9 && kind != 12) {
            if (ls + 4 + n > total + 512) { valid = false; break; }
            slices[ls++] = 0; slices[ls++] = 0; slices[ls++] = 0; slices[ls++] = 1;
            memcpy(slices + ls, data + begin, n);
            ls += n;
            if (kind == 1 || kind == 5) { valid = slice_pps_id(data + begin, n, &pps_id); slice = true; }
        }
        position = next;
        prefix = next_prefix;
    }
    // Our own parameter sets first (their VUI keeps the decoder from holding
    // pictures back); the stream's if they can't be rebuilt.
    if (valid && slice) {
        size_t gs = 0, gp = 0;
        if (build_parameters(c, &desc->h264, pps_id, generated_sps, &gs, generated_pps, &gp)) {
            sps = generated_sps; ns = gs;
            pps = generated_pps; np = gp;
        } else if (!sps || !pps) {
            valid = false;
        }
    }
    valid = valid && slice && ns && np && ns + np + 8 <= sizeof(c->parameters);
    if (valid && !c->mft) {
        valid = !c->broken && open_decoder(c);
        if (!valid) { close_decoder(c); c->broken = true; }
    }
    if (valid) {
        uint8_t key[8192];
        uint32_t lens[2] = {(uint32_t)ns, (uint32_t)np};
        memcpy(key, lens, 8);
        memcpy(key + 8, sps, ns);
        memcpy(key + 8 + ns, pps, np);
        size_t klen = 8 + ns + np;
        if (c->parameters_length != klen || memcmp(c->parameters, key, klen)) {
            annexb[out++] = 0; annexb[out++] = 0; annexb[out++] = 0; annexb[out++] = 1;
            memcpy(annexb + out, sps, ns); out += ns;
            annexb[out++] = 0; annexb[out++] = 0; annexb[out++] = 0; annexb[out++] = 1;
            memcpy(annexb + out, pps, np); out += np;
            memcpy(c->parameters, key, klen);
            c->parameters_length = klen;
        }
        memcpy(annexb + out, slices, ls);
        out += ls;
        if (!feed(c, annexb, out)) {
            // Full: what it holds comes out first.
            drain(c, b);
            valid = feed(c, annexb, out);
        }
        if (valid) b->has_frame = drain(c, b) || b->has_frame;
        valid = valid && b->has_frame;
    }
    free(slices);
    free(annexb);
    free(data);
    ++c->frame_count;
    if (!valid) {
        c->error = -1;
        if (c->frame_count <= 3 || c->frame_count % 120 == 0)
            virgl_warn("video: frame %u of codec %u not decoded\n", c->frame_count, c->diagnostic_id);
    }
    return valid ? 0 : -1;
}
int virgl_video_encode_bitstream(struct virgl_video_codec *c, struct virgl_video_buffer *b, const union virgl_picture_desc *d) {
    (void)c; (void)b; (void)d;
    return -1;
}
int virgl_video_end_frame(struct virgl_video_codec *c, struct virgl_video_buffer *b) {
    if (!c || !b || c->error || !b->has_frame || !callbacks.decode_completed) return -1;
    struct virgl_video_win32_frame frame = {
        .y = b->frame, .uv = b->frame + (size_t)b->args.width * b->args.height,
        .y_pitch = b->args.width, .uv_pitch = b->args.width, .width = b->args.width, .height = b->args.height};
    struct virgl_video_dma_buf surface = {.buf = b, .width = b->args.width, .height = b->args.height,
                                          .flags = VIRGL_VIDEO_DMABUF_READ_ONLY, .num_planes = 2, .native_surface = &frame};
    callbacks.decode_completed(c, &surface);
    if (c->error) return -1;
    ++decoded_frames;
    if (decoded_frames == 1 || decoded_frames % 600 == 0) virgl_warn("video: %u frames decoded by the GPU\n", decoded_frames);
    return 0;
}
void virgl_video_copy_result(struct virgl_video_codec *codec, int result) {
    if (codec && result) codec->error = -1;
}
