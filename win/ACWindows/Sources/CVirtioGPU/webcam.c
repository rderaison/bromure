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
#include <stdlib.h>
#include <string.h>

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
};

static INIT_ONCE mf_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK mf_start(PINIT_ONCE o, PVOID p, PVOID *c) {
    (void)o; (void)p; (void)c;
    MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
    return TRUE;
}

static int test_pattern(void) {
    char v[8];
    return GetEnvironmentVariableA("BROMURE_TEST_CAMERA", v, sizeof v) > 0 && v[0] == '1';
}

/// The first video capture device's source, or NULL.
static IMFMediaSource *open_source(void) {
    IMFAttributes *attr = NULL;
    IMFActivate **devs = NULL;
    UINT32 n = 0;
    IMFMediaSource *src = NULL;
    if (FAILED(MFCreateAttributes(&attr, 1))) return NULL;
    IMFAttributes_SetGUID(attr, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
    if (SUCCEEDED(MFEnumDeviceSources(attr, &devs, &n)) && n > 0) {
        IMFActivate_ActivateObject(devs[0], &IID_IMFMediaSource, (void **)&src);
    }
    for (UINT32 i = 0; i < n; i++) IMFActivate_Release(devs[i]);
    CoTaskMemFree(devs);
    IMFAttributes_Release(attr);
    return src;
}

int bromure_cam_available(void) {
    InitOnceExecuteOnce(&mf_once, mf_start, NULL, NULL);
    if (test_pattern()) return 1;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    IMFMediaSource *s = open_source();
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

static DWORD WINAPI cam_thread(LPVOID p) {
    struct bromure_cam *c = p;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    size_t size = (size_t)c->w * c->h * 2;
    unsigned t = 0;
    while (!c->stop) {
        if (c->pattern) {
            pattern_frame(c, t++);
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
                c->cb(c->ctx, c->frame, (uint32_t)size);
            } else {
                BYTE *d = NULL;
                DWORD len = 0;
                if (SUCCEEDED(IMFMediaBuffer_Lock(buf, &d, NULL, &len))) {
                    if (len >= size) c->cb(c->ctx, d, (uint32_t)size);
                    IMFMediaBuffer_Unlock(buf);
                }
            }
            if (b2) IMF2DBuffer_Release(b2);
            IMFMediaBuffer_Release(buf);
        }
        IMFSample_Release(sample);
    }
    CoUninitialize();
    return 0;
}

bromure_cam *bromure_cam_start(uint32_t width, uint32_t height, bromure_cam_frame cb, void *ctx) {
    InitOnceExecuteOnce(&mf_once, mf_start, NULL, NULL);
    struct bromure_cam *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->w = width & ~1u;
    c->h = height;
    c->cb = cb;
    c->ctx = ctx;
    c->frame = malloc((size_t)c->w * c->h * 2);
    c->pattern = test_pattern();
    if (!c->frame) { free(c); return NULL; }
    if (!c->pattern) {
        CoInitializeEx(NULL, COINIT_MULTITHREADED);
        c->source = open_source();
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
    free(c);
}
