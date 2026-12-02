// The host's camera for the guest's webcam (macOS: AVFoundation in
// WebcamBridge): Media Foundation's source reader, asked for YUYV at the
// session's size (its video processor converts and scales whatever the
// camera gives), frames handed to a callback until stopped.
#define COBJMACROS
#include <windows.h>
#include "bromure_webcam.h"
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>
#include <wincodec.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <wchar.h>

struct bromure_cam {
    IMFSourceReader *reader;
    IMFMediaSource *source;
    HANDLE thread;
    volatile LONG stop;
    uint32_t w, h;
    bromure_cam_frame cb;
    void *ctx;
    uint8_t *frame;
    int pattern;  // no camera: a test pattern (BROMURE_TEST_CAMERA)
    // The effects' overlay (name, title, city and time, logo), blended into
    // each frame: per pixel luma, chroma and alpha, and each row's span.
    CRITICAL_SECTION lock;
    uint8_t *ov_y, *ov_u, *ov_v, *ov_a;
    uint32_t *ov_x0, *ov_x1;
    // A filter run on each frame before the overlay (the face swap).
    bromure_cam_filter filter;
    void *filter_ctx;
};

static INIT_ONCE mf_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK mf_start(PINIT_ONCE o, PVOID p, PVOID *c) {
    (void)o; (void)p; (void)c;
    MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
    return TRUE;
}

static int test_pattern(void) {
    char v[8];
    return GetEnvironmentVariableA("BROMURE_TEST_CAMERA", v, sizeof v) > 0 && v[0] != 0;
}

// BROMURE_TEST_CAMERA=<an image file>: that picture as the camera's (tests
// of the effects and the face swap without a camera), as YUYV w x h.
static uint8_t *test_image(uint32_t w, uint32_t h) {
    wchar_t path[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"BROMURE_TEST_CAMERA", path, MAX_PATH);
    if (!n || n >= MAX_PATH || (path[0] == L'1' && path[1] == 0)) return NULL;
    IWICImagingFactory *fac = NULL;
    IWICBitmapDecoder *dec = NULL;
    IWICBitmapFrameDecode *fr = NULL;
    IWICBitmapScaler *sc = NULL;
    IWICFormatConverter *cv = NULL;
    uint8_t *bgra = NULL, *out = NULL;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, (void **)&fac)) ||
        FAILED(fac->lpVtbl->CreateDecoderFromFilename(fac, path, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &dec)) ||
        FAILED(dec->lpVtbl->GetFrame(dec, 0, &fr)) || FAILED(fac->lpVtbl->CreateBitmapScaler(fac, &sc)) ||
        FAILED(sc->lpVtbl->Initialize(sc, (IWICBitmapSource *)fr, w, h, WICBitmapInterpolationModeFant)) ||
        FAILED(fac->lpVtbl->CreateFormatConverter(fac, &cv)) ||
        FAILED(cv->lpVtbl->Initialize(cv, (IWICBitmapSource *)sc, &GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, NULL, 0,
                                      WICBitmapPaletteTypeCustom)))
        goto done;
    bgra = malloc((size_t)w * h * 4);
    out = malloc((size_t)w * h * 2);
    if (!bgra || !out || FAILED(cv->lpVtbl->CopyPixels(cv, NULL, w * 4, w * h * 4, bgra))) { free(out); out = NULL; goto done; }
    for (size_t i = 0; i < (size_t)w * h; i += 2) {
        const uint8_t *p = bgra + i * 4;
        float r0 = p[2], g0 = p[1], b0 = p[0], r1 = p[6], g1 = p[5], b1 = p[4];
        out[i * 2] = (uint8_t)(0.257f * r0 + 0.504f * g0 + 0.098f * b0 + 16.5f);
        out[i * 2 + 2] = (uint8_t)(0.257f * r1 + 0.504f * g1 + 0.098f * b1 + 16.5f);
        out[i * 2 + 1] = (uint8_t)((-0.148f * (r0 + r1) - 0.291f * (g0 + g1) + 0.439f * (b0 + b1)) / 2 + 128.5f);
        out[i * 2 + 3] = (uint8_t)((0.439f * (r0 + r1) - 0.368f * (g0 + g1) - 0.071f * (b0 + b1)) / 2 + 128.5f);
    }
done:
    free(bgra);
    if (cv) cv->lpVtbl->Release(cv);
    if (sc) sc->lpVtbl->Release(sc);
    if (fr) fr->lpVtbl->Release(fr);
    if (dec) dec->lpVtbl->Release(dec);
    if (fac) fac->lpVtbl->Release(fac);
    return out;
}

/// The video capture device whose symbolic link is `device` (the first one
/// when it's NULL or gone), or NULL.
static IMFMediaSource *open_source(const wchar_t *device) {
    IMFAttributes *attr = NULL;
    IMFActivate **devs = NULL;
    UINT32 n = 0;
    IMFMediaSource *src = NULL;
    if (FAILED(MFCreateAttributes(&attr, 1))) return NULL;
    IMFAttributes_SetGUID(attr, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
    if (SUCCEEDED(MFEnumDeviceSources(attr, &devs, &n)) && n > 0) {
        UINT32 pick = 0;
        for (UINT32 i = 0; device && *device && i < n; i++) {
            WCHAR *link = NULL;
            UINT32 len = 0;
            if (SUCCEEDED(IMFActivate_GetAllocatedString(devs[i], &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link, &len))) {
                if (_wcsicmp(link, device) == 0) pick = i;
                CoTaskMemFree(link);
            }
        }
        IMFActivate_ActivateObject(devs[pick], &IID_IMFMediaSource, (void **)&src);
    }
    for (UINT32 i = 0; i < n; i++) IMFActivate_Release(devs[i]);
    CoTaskMemFree(devs);
    IMFAttributes_Release(attr);
    return src;
}

int bromure_cam_list(wchar_t *out, int cap) {
    InitOnceExecuteOnce(&mf_once, mf_start, NULL, NULL);
    IMFAttributes *attr = NULL;
    IMFActivate **devs = NULL;
    UINT32 n = 0;
    int used = 0;
    if (cap > 0) out[0] = 0;
    if (FAILED(MFCreateAttributes(&attr, 1))) return 0;
    IMFAttributes_SetGUID(attr, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
    if (SUCCEEDED(MFEnumDeviceSources(attr, &devs, &n))) {
        for (UINT32 i = 0; i < n; i++) {
            WCHAR *name = NULL, *link = NULL;
            UINT32 len = 0;
            IMFActivate_GetAllocatedString(devs[i], &MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &name, &len);
            IMFActivate_GetAllocatedString(devs[i], &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link, &len);
            if (name && link) {
                int need = (int)(wcslen(name) + wcslen(link) + 2);
                if (used + need < cap) {
                    used += swprintf(out + used, cap - used, L"%ls\t%ls\n", name, link);
                }
            }
            CoTaskMemFree(name);
            CoTaskMemFree(link);
            IMFActivate_Release(devs[i]);
        }
        CoTaskMemFree(devs);
    }
    IMFAttributes_Release(attr);
    return used;
}

int bromure_cam_available(void) {
    InitOnceExecuteOnce(&mf_once, mf_start, NULL, NULL);
    if (test_pattern()) return 1;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    IMFMediaSource *s = open_source(NULL);
    if (!s) return 0;
    IMFMediaSource_Shutdown(s);
    IMFMediaSource_Release(s);
    return 1;
}

static void pattern_frame(struct bromure_cam *c, unsigned t) {
    // Moving colour bars (YUYV: Y0 U Y1 V).
    static const uint8_t bars[8][3] = {{235, 128, 128}, {210, 16, 146}, {170, 166, 16}, {145, 54, 34},
                                       {106, 202, 222}, {81, 90, 240}, {41, 240, 110}, {16, 128, 128}};
    for (uint32_t y = 0; y < c->h; y++) {
        uint8_t *row = c->frame + (size_t)y * c->w * 2;
        for (uint32_t x = 0; x < c->w; x += 2) {
            const uint8_t *b = bars[(((x + t * 4) % c->w) * 8 / c->w) & 7];
            row[x * 2] = b[0]; row[x * 2 + 1] = b[1]; row[x * 2 + 2] = b[0]; row[x * 2 + 3] = b[2];
        }
    }
}

void bromure_cam_set_overlay(bromure_cam *c, const uint8_t *bgra, uint32_t w, uint32_t h) {
    if (!c) return;
    EnterCriticalSection(&c->lock);
    free(c->ov_y); free(c->ov_u); free(c->ov_v); free(c->ov_a); free(c->ov_x0); free(c->ov_x1);
    c->ov_y = c->ov_u = c->ov_v = c->ov_a = NULL;
    c->ov_x0 = c->ov_x1 = NULL;
    if (bgra && w == c->w && h == c->h) {
        size_t n = (size_t)w * h;
        c->ov_y = malloc(n); c->ov_u = malloc(n); c->ov_v = malloc(n); c->ov_a = malloc(n);
        c->ov_x0 = malloc(h * sizeof(uint32_t)); c->ov_x1 = malloc(h * sizeof(uint32_t));
        if (c->ov_y && c->ov_u && c->ov_v && c->ov_a && c->ov_x0 && c->ov_x1) {
            for (uint32_t y = 0; y < h; y++) {
                uint32_t x0 = w, x1 = 0;
                for (uint32_t x = 0; x < w; x++) {
                    const uint8_t *px = bgra + ((size_t)y * w + x) * 4;  // premultiplied BGRA
                    size_t i = (size_t)y * w + x;
                    uint8_t a = px[3];
                    c->ov_a[i] = a;
                    if (!a) continue;
                    if (x < x0) x0 = x;
                    x1 = x + 1;
                    // Un-premultiply, then BT.601 (limited range), as the camera's YUYV.
                    int b = px[0] * 255 / a, g = px[1] * 255 / a, r = px[2] * 255 / a;
                    c->ov_y[i] = (uint8_t)((66 * r + 129 * g + 25 * b + 128) / 256 + 16);
                    c->ov_u[i] = (uint8_t)((-38 * r - 74 * g + 112 * b + 128) / 256 + 128);
                    c->ov_v[i] = (uint8_t)((112 * r - 94 * g - 18 * b + 128) / 256 + 128);
                }
                c->ov_x0[y] = x0 & ~1u;
                c->ov_x1[y] = (x1 + 1) & ~1u;
            }
        } else {
            free(c->ov_y); free(c->ov_u); free(c->ov_v); free(c->ov_a); free(c->ov_x0); free(c->ov_x1);
            c->ov_y = c->ov_u = c->ov_v = c->ov_a = NULL;
            c->ov_x0 = c->ov_x1 = NULL;
        }
    }
    LeaveCriticalSection(&c->lock);
}

void bromure_cam_set_filter(bromure_cam *c, bromure_cam_filter filter, void *ctx) {
    if (!c) return;
    EnterCriticalSection(&c->lock);
    c->filter = filter;
    c->filter_ctx = ctx;
    LeaveCriticalSection(&c->lock);
}

static void composite(struct bromure_cam *c) {
    EnterCriticalSection(&c->lock);
    if (c->filter) c->filter(c->filter_ctx, c->frame, c->w, c->h);
    if (c->ov_a) {
        for (uint32_t y = 0; y < c->h; y++) {
            uint8_t *row = c->frame + (size_t)y * c->w * 2;
            for (uint32_t x = c->ov_x0[y]; x + 1 < c->ov_x1[y] + 1 && x + 1 < c->w; x += 2) {
                size_t i = (size_t)y * c->w + x;
                uint32_t a0 = c->ov_a[i], a1 = c->ov_a[i + 1];
                if (!a0 && !a1) continue;
                row[x * 2] = (uint8_t)((row[x * 2] * (255 - a0) + c->ov_y[i] * a0) / 255);
                row[x * 2 + 2] = (uint8_t)((row[x * 2 + 2] * (255 - a1) + c->ov_y[i + 1] * a1) / 255);
                uint32_t a = (a0 + a1) / 2;
                uint32_t u = a ? (c->ov_u[i] * a0 + c->ov_u[i + 1] * a1) / (a0 + a1) : 128;
                uint32_t v = a ? (c->ov_v[i] * a0 + c->ov_v[i + 1] * a1) / (a0 + a1) : 128;
                row[x * 2 + 1] = (uint8_t)((row[x * 2 + 1] * (255 - a) + u * a) / 255);
                row[x * 2 + 3] = (uint8_t)((row[x * 2 + 3] * (255 - a) + v * a) / 255);
            }
        }
    }
    LeaveCriticalSection(&c->lock);
}

static DWORD WINAPI cam_thread(LPVOID p) {
    struct bromure_cam *c = p;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    size_t size = (size_t)c->w * c->h * 2;
    unsigned t = 0;
    uint8_t *still = c->pattern ? test_image(c->w, c->h) : NULL;
    while (!c->stop) {
        if (c->pattern) {
            if (still) memcpy(c->frame, still, size); else pattern_frame(c, t);
            t++;
            composite(c);
            c->cb(c->ctx, c->frame, (uint32_t)size);
            Sleep(33);
            continue;
        }
        DWORD stream = 0, flags = 0;
        LONGLONG ts = 0;
        IMFSample *sample = NULL;
        HRESULT hr = IMFSourceReader_ReadSample(c->reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, &stream, &flags, &ts, &sample);
        if (FAILED(hr) || (flags & MF_SOURCE_READERF_ENDOFSTREAM) || (flags & MF_SOURCE_READERF_ERROR)) break;
        if (!sample) continue;
        IMFMediaBuffer *buf = NULL;
        if (SUCCEEDED(IMFSample_ConvertToContiguousBuffer(sample, &buf))) {
            IMF2DBuffer *b2 = NULL;
            BYTE *line0 = NULL;
            LONG pitch = 0;
            if (SUCCEEDED(IMFMediaBuffer_QueryInterface(buf, &IID_IMF2DBuffer, (void **)&b2)) &&
                SUCCEEDED(IMF2DBuffer_Lock2D(b2, &line0, &pitch))) {
                for (uint32_t y = 0; y < c->h; y++) memcpy(c->frame + (size_t)y * c->w * 2, line0 + (LONGLONG)y * pitch, (size_t)c->w * 2);
                IMF2DBuffer_Unlock2D(b2);
                composite(c);
                c->cb(c->ctx, c->frame, (uint32_t)size);
            } else {
                BYTE *d = NULL;
                DWORD len = 0;
                if (SUCCEEDED(IMFMediaBuffer_Lock(buf, &d, NULL, &len))) {
                    if (len >= size) {
                        memcpy(c->frame, d, size);
                        composite(c);
                        c->cb(c->ctx, c->frame, (uint32_t)size);
                    }
                    IMFMediaBuffer_Unlock(buf);
                }
            }
            if (b2) IMF2DBuffer_Release(b2);
            IMFMediaBuffer_Release(buf);
        }
        IMFSample_Release(sample);
    }
    free(still);
    CoUninitialize();
    return 0;
}

bromure_cam *bromure_cam_start(uint32_t width, uint32_t height, const wchar_t *device, bromure_cam_frame cb, void *ctx) {
    InitOnceExecuteOnce(&mf_once, mf_start, NULL, NULL);
    struct bromure_cam *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->w = width & ~1u;
    c->h = height;
    c->cb = cb;
    c->ctx = ctx;
    c->frame = malloc((size_t)c->w * c->h * 2);
    c->pattern = test_pattern();
    InitializeCriticalSection(&c->lock);
    if (!c->frame) { DeleteCriticalSection(&c->lock); free(c); return NULL; }
    if (!c->pattern) {
        CoInitializeEx(NULL, COINIT_MULTITHREADED);
        c->source = open_source(device);
        IMFAttributes *attr = NULL;
        IMFMediaType *type = NULL;
        HRESULT hr = c->source ? MFCreateAttributes(&attr, 2) : E_FAIL;
        if (SUCCEEDED(hr)) {
            IMFAttributes_SetUINT32(attr, &MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, TRUE);
            hr = MFCreateSourceReaderFromMediaSource(c->source, attr, &c->reader);
        }
        if (SUCCEEDED(hr)) hr = MFCreateMediaType(&type);
        if (SUCCEEDED(hr)) {
            IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
            IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, &MFVideoFormat_YUY2);
            IMFMediaType_SetUINT64(type, &MF_MT_FRAME_SIZE, ((UINT64)c->w << 32) | c->h);
            IMFMediaType_SetUINT32(type, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
            hr = IMFSourceReader_SetCurrentMediaType(c->reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, NULL, type);
        }
        if (type) IMFMediaType_Release(type);
        if (attr) IMFAttributes_Release(attr);
        if (FAILED(hr)) { bromure_cam_stop(c); return NULL; }
    }
    c->thread = CreateThread(NULL, 0, cam_thread, c, 0, NULL);
    if (!c->thread) { bromure_cam_stop(c); return NULL; }
    return c;
}

void bromure_cam_stop(bromure_cam *c) {
    if (!c) return;
    InterlockedExchange(&c->stop, 1);
    if (c->reader) IMFSourceReader_Flush(c->reader, (DWORD)MF_SOURCE_READER_ALL_STREAMS);
    if (c->thread) { WaitForSingleObject(c->thread, 5000); CloseHandle(c->thread); }
    if (c->reader) IMFSourceReader_Release(c->reader);
    if (c->source) { IMFMediaSource_Shutdown(c->source); IMFMediaSource_Release(c->source); }
    free(c->frame);
    free(c->ov_y); free(c->ov_u); free(c->ov_v); free(c->ov_a); free(c->ov_x0); free(c->ov_x1);
    DeleteCriticalSection(&c->lock);
    free(c);
}
