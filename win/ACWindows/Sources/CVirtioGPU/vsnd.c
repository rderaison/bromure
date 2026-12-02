// The virtio-snd device (virtio 1.2, section 5.14; Linux's
// include/uapi/linux/virtio_snd.h) over the HDV transport, playing through
// WASAPI (see bromure_vsnd.h).
//
// Queues: 0 control, 1 event (held, never used), 2 tx (playback), 3 rx
// (capture: no input streams, buffers held). A tx buffer is kept until
// WASAPI has taken its samples, then completed: the guest's period clock
// follows the real output, not the speed at which we can copy.
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bromure_vsnd.h"
#include "vpci.h"

// {B70E7A3A-5C2B-4C1D-9A8E-2F6B1D0C4E20}: the emulator. The instance's
// GUID differs from the GPU's in its leading fields: Hyper-V's virtual PCI
// takes the bus's identity (the guest's PCI domain) from them.
// {C1F3A8D2-7E44-4B9A-8A1D-5E0F2B3C4D21}
static const GUID kClassId = {0xb70e7a3a, 0x5c2b, 0x4c1d, {0x9a, 0x8e, 0x2f, 0x6b, 0x1d, 0x0c, 0x4e, 0x20}};
static const GUID kInstanceId = {0xc1f3a8d2, 0x7e44, 0x4b9a, {0x8a, 0x1d, 0x5e, 0x0f, 0x2b, 0x3c, 0x4d, 0x21}};

const char *bvsnd_flexible_iov_json(void)
{
    return "\"c1f3a8d2-7e44-4b9a-8a1d-5e0f2b3c4d21\":{\"EmulatorId\":\"b70e7a3a-5c2b-4c1d-9a8e-2f6b1d0c4e20\","
           "\"HostingModel\":\"External\"}";
}

static const GUID kCLSID_MMDeviceEnumerator = {0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}};
static const GUID kIID_IMMDeviceEnumerator = {0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}};
static const GUID kIID_IAudioClient = {0x1CB9AD4C, 0xDBFA, 0x4c32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}};
static const GUID kIID_IAudioRenderClient = {0xF294ACFC, 0x3146, 0x4483, {0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2}};

// virtio_snd.h
enum {
    R_JACK_INFO = 1, R_PCM_INFO = 0x0100, R_PCM_SET_PARAMS, R_PCM_PREPARE, R_PCM_RELEASE, R_PCM_START, R_PCM_STOP,
    R_CHMAP_INFO = 0x0200,
    S_OK_ = 0x8000, S_BAD_MSG, S_NOT_SUPP, S_IO_ERR,
    FMT_S16 = 5,
    RATE_44100 = 6, RATE_48000 = 7,
};

#pragma pack(push, 1)
struct snd_query_info { uint32_t code, start_id, count, size; };
struct snd_pcm_info {
    uint32_t hda_fn_nid, features;
    uint64_t formats, rates;
    uint8_t direction, channels_min, channels_max, padding[5];
};
struct snd_pcm_set_params {
    uint32_t code, stream_id, buffer_bytes, period_bytes, features;
    uint8_t channels, format, rate, padding;
};
#pragma pack(pop)

// A playback buffer the guest gave: its samples, and where its status goes.
typedef struct tx_item {
    vpci_chain chain;          // the writable status buffer (no request bytes kept)
    uint8_t *data;
    uint32_t len, pos;
    struct tx_item *next;
} tx_item;

struct bvsnd {
    vpci *pci;
    void (*log)(void *, const char *);
    void *log_ctx;
    CRITICAL_SECTION lock;
    // The stream's parameters (set by the guest) and state.
    uint8_t channels, format, rate;
    volatile LONG generation;   // bumped by PREPARE: the player reopens WASAPI
    volatile LONG running;
    volatile LONG muted;
    tx_item *head, *tail;
    HANDLE player, wake;
    volatile int stopping;
    volatile LONG64 played;
};

static void slog(bvsnd *s, const char *fmt, ...)
{
    char line[400];
    va_list a;
    va_start(a, fmt);
    vsnprintf(line, sizeof line, fmt, a);
    va_end(a);
    if (s->log) s->log(s->log_ctx, line);
}

// ---------------------------------------------------------------------------
// The playback queue
// ---------------------------------------------------------------------------

static void complete(bvsnd *s, tx_item *it, uint32_t status)
{
    uint32_t st[2] = {status, 0};  // virtio_snd_pcm_status: status, latency_bytes
    uint32_t n = vpci_write_reply(s->pci, &it->chain, st, sizeof st);
    vpci_complete(s->pci, 2, it->chain.head, n);
    free(it->data);
    free(it);
}

// Every pending buffer back to the guest (release, reset, teardown).
static void flush_all(bvsnd *s, uint32_t status)
{
    EnterCriticalSection(&s->lock);
    tx_item *it = s->head;
    s->head = s->tail = NULL;
    LeaveCriticalSection(&s->lock);
    while (it) {
        tx_item *n = it->next;
        if (status) complete(s, it, status);
        else { free(it->data); free(it); }
        it = n;
    }
}

// ---------------------------------------------------------------------------
// The player thread (WASAPI)
// ---------------------------------------------------------------------------

static DWORD WINAPI player(LPVOID p)
{
    bvsnd *s = p;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    IMMDeviceEnumerator *en = NULL;
    IMMDevice *dev = NULL;
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    UINT32 frames = 0, frame_bytes = 4;
    LONG gen = -1;
    int started = 0;
    HRESULT hr = CoCreateInstance(&kCLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &kIID_IMMDeviceEnumerator, (void **)&en);
    if (FAILED(hr)) slog(s, "sound: no audio endpoints (%08lx)", hr);
    while (!s->stopping) {
        WaitForSingleObject(s->wake, 10);
        if (s->stopping) break;
        // (Re)open the output for the guest's parameters.
        if (gen != s->generation && en) {
            if (render) { IAudioRenderClient_Release(render); render = NULL; }
            if (client) { IAudioClient_Stop(client); IAudioClient_Release(client); client = NULL; }
            if (dev) { IMMDevice_Release(dev); dev = NULL; }
            started = 0;
            gen = s->generation;
            WAVEFORMATEX wfx = {0};
            wfx.wFormatTag = WAVE_FORMAT_PCM;
            wfx.nChannels = s->channels ? s->channels : 2;
            wfx.nSamplesPerSec = s->rate == RATE_44100 ? 44100 : 48000;
            wfx.wBitsPerSample = 16;
            wfx.nBlockAlign = (WORD)(wfx.nChannels * 2);
            wfx.nAvgBytesPerSec = wfx.nSamplesPerSec * wfx.nBlockAlign;
            frame_bytes = wfx.nBlockAlign;
            hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(en, eRender, eConsole, &dev);
            if (SUCCEEDED(hr)) hr = IMMDevice_Activate(dev, &kIID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client);
            // Windows converts to the mix format (rate, channels, float).
            if (SUCCEEDED(hr))
                hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
                                             AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                             600000 /* 60 ms */, 0, &wfx, NULL);
            if (SUCCEEDED(hr)) hr = IAudioClient_GetBufferSize(client, &frames);
            if (SUCCEEDED(hr)) hr = IAudioClient_GetService(client, &kIID_IAudioRenderClient, (void **)&render);
            if (FAILED(hr)) {
                slog(s, "sound: output %u Hz x%u failed (%08lx)", wfx.nSamplesPerSec, wfx.nChannels, hr);
                if (client) { IAudioClient_Release(client); client = NULL; }
            } else {
                slog(s, "sound: output %u Hz, %u channel(s), 16-bit", wfx.nSamplesPerSec, wfx.nChannels);
            }
        }
        if (!s->running) {
            if (started && client) { IAudioClient_Stop(client); started = 0; }
            continue;
        }
        if (!client || !render) {
            // No output: the guest's buffers still complete (in real time,
            // roughly: 10 ms worth per tick), so its clock runs.
            uint32_t budget = 480 * 4;
            EnterCriticalSection(&s->lock);
            while (s->head && budget) {
                tx_item *it = s->head;
                uint32_t n = it->len - it->pos < budget ? it->len - it->pos : budget;
                it->pos += n;
                budget -= n;
                if (it->pos < it->len) break;
                s->head = it->next;
                if (!s->head) s->tail = NULL;
                LeaveCriticalSection(&s->lock);
                complete(s, it, S_OK_);
                EnterCriticalSection(&s->lock);
            }
            LeaveCriticalSection(&s->lock);
            continue;
        }
        UINT32 padding = 0;
        if (FAILED(IAudioClient_GetCurrentPadding(client, &padding))) { gen = -1; continue; }
        UINT32 room = frames - padding;
        while (room) {
            EnterCriticalSection(&s->lock);
            tx_item *it = s->head;
            LeaveCriticalSection(&s->lock);
            if (!it) break;
            UINT32 want = (it->len - it->pos) / frame_bytes;
            if (!want) {  // a partial frame left: done with it
                EnterCriticalSection(&s->lock);
                s->head = it->next;
                if (!s->head) s->tail = NULL;
                LeaveCriticalSection(&s->lock);
                complete(s, it, S_OK_);
                continue;
            }
            UINT32 n = want < room ? want : room;
            BYTE *buf = NULL;
            if (FAILED(IAudioRenderClient_GetBuffer(render, n, &buf))) { gen = -1; break; }
            if (s->muted) memset(buf, 0, (size_t)n * frame_bytes);
            else memcpy(buf, it->data + it->pos, (size_t)n * frame_bytes);
            IAudioRenderClient_ReleaseBuffer(render, n, 0);
            it->pos += n * frame_bytes;
            InterlockedAdd64(&s->played, (LONG64)n * frame_bytes);
            room -= n;
            if (it->pos + frame_bytes > it->len) {
                EnterCriticalSection(&s->lock);
                s->head = it->next;
                if (!s->head) s->tail = NULL;
                LeaveCriticalSection(&s->lock);
                complete(s, it, S_OK_);
            }
        }
        if (!started) { IAudioClient_Start(client); started = 1; }
    }
    if (render) IAudioRenderClient_Release(render);
    if (client) { IAudioClient_Stop(client); IAudioClient_Release(client); }
    if (dev) IMMDevice_Release(dev);
    if (en) IMMDeviceEnumerator_Release(en);
    CoUninitialize();
    return 0;
}

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

static void devcfg_read(void *ctx, uint32_t off, uint8_t *buf, uint32_t len)
{
    (void)ctx;
    uint32_t cfg[3] = {0, 1, 0};  // jacks, streams, chmaps
    if (off < sizeof cfg) memcpy(buf, (uint8_t *)cfg + off, len <= sizeof cfg - off ? len : sizeof cfg - off);
}

static int status_reply(uint8_t *reply, uint32_t status)
{
    memcpy(reply, &status, 4);
    return 4;
}

static int control(bvsnd *s, const vpci_chain *c, uint8_t *reply, uint32_t cap)
{
    if (c->req_len < 4) return status_reply(reply, S_BAD_MSG);
    uint32_t code;
    memcpy(&code, c->req, 4);
    switch (code) {
    case R_PCM_INFO: {
        if (c->req_len < sizeof(struct snd_query_info)) return status_reply(reply, S_BAD_MSG);
        struct snd_query_info q;
        memcpy(&q, c->req, sizeof q);
        if (q.start_id + q.count > 1 || q.size < sizeof(struct snd_pcm_info) || 4 + q.count * q.size > cap)
            return status_reply(reply, S_BAD_MSG);
        status_reply(reply, S_OK_);
        memset(reply + 4, 0, (size_t)q.count * q.size);
        if (q.count) {
            struct snd_pcm_info info = {0};
            info.formats = 1ull << FMT_S16;
            info.rates = 1ull << RATE_44100 | 1ull << RATE_48000;
            info.direction = 0;  // output
            info.channels_min = 1;
            info.channels_max = 2;
            memcpy(reply + 4, &info, sizeof info);
        }
        return (int)(4 + q.count * q.size);
    }
    case R_PCM_SET_PARAMS: {
        if (c->req_len < sizeof(struct snd_pcm_set_params)) return status_reply(reply, S_BAD_MSG);
        struct snd_pcm_set_params p;
        memcpy(&p, c->req, sizeof p);
        if (p.stream_id != 0 || p.format != FMT_S16 || (p.rate != RATE_44100 && p.rate != RATE_48000) ||
            p.channels < 1 || p.channels > 2 || !p.buffer_bytes || !p.period_bytes)
            return status_reply(reply, S_NOT_SUPP);
        s->channels = p.channels;
        s->format = p.format;
        s->rate = p.rate;
        return status_reply(reply, S_OK_);
    }
    case R_PCM_PREPARE:
        InterlockedIncrement(&s->generation);
        SetEvent(s->wake);
        return status_reply(reply, S_OK_);
    case R_PCM_START:
        InterlockedExchange(&s->running, 1);
        SetEvent(s->wake);
        return status_reply(reply, S_OK_);
    case R_PCM_STOP:
        InterlockedExchange(&s->running, 0);
        SetEvent(s->wake);
        return status_reply(reply, S_OK_);
    case R_PCM_RELEASE:
        InterlockedExchange(&s->running, 0);
        flush_all(s, S_OK_);
        return status_reply(reply, S_OK_);
    case R_JACK_INFO:
    case R_CHMAP_INFO:
    default:
        return status_reply(reply, S_BAD_MSG);  // none of those here
    }
}

static int request(void *ctx, unsigned q, const vpci_chain *c, uint8_t *reply, uint32_t cap)
{
    bvsnd *s = ctx;
    if (q == 0) return control(s, c, reply, cap);
    if (q == 2) {
        // virtio_snd_pcm_xfer (stream id) then the samples.
        if (c->req_len < 4) return status_reply(reply, S_BAD_MSG);
        tx_item *it = calloc(1, sizeof *it);
        if (!it) return status_reply(reply, S_IO_ERR);
        it->chain = *c;
        it->chain.req = NULL;
        it->len = c->req_len - 4;
        it->data = malloc(it->len ? it->len : 1);
        if (!it->data) { free(it); return status_reply(reply, S_IO_ERR); }
        memcpy(it->data, c->req + 4, it->len);
        EnterCriticalSection(&s->lock);
        if (s->tail) s->tail->next = it; else s->head = it;
        s->tail = it;
        LeaveCriticalSection(&s->lock);
        SetEvent(s->wake);
        return -1;  // completed once played
    }
    return -1;  // events and capture buffers are held
}

static void reset(void *ctx)
{
    bvsnd *s = ctx;
    InterlockedExchange(&s->running, 0);
    flush_all(s, 0);  // the queues are gone with the reset
}

static void log_line(void *ctx, const char *line)
{
    bvsnd *s = ctx;
    if (s->log) {
        char l[600];
        snprintf(l, sizeof l, "sound: %s", line);
        s->log(s->log_ctx, l);
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

bvsnd *bvsnd_create(void *hdv_host, void (*log)(void *, const char *), void *context, char *error, int error_size)
{
    bvsnd *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->log = log;
    s->log_ctx = context;
    s->channels = 2;
    s->rate = RATE_48000;
    InitializeCriticalSection(&s->lock);
    s->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    vpci_ops ops = {
        .device_id = 0x1059, .subsystem_id = 0x1100, .class_base = 0x04, .class_sub = 0x01,  // multimedia audio
        .num_queues = 4, .devcfg_len = 12, .features = 0,
        .devcfg_read = devcfg_read, .request = request, .reset = reset, .log = log_line,
    };
    s->pci = vpci_create((HDV_HOST)hdv_host, &kClassId, &kInstanceId, &ops, s, error, error_size);
    if (!s->pci) {
        CloseHandle(s->wake);
        DeleteCriticalSection(&s->lock);
        free(s);
        return NULL;
    }
    s->player = CreateThread(NULL, 0, player, s, 0, NULL);
    return s;
}

void bvsnd_destroy(bvsnd *s)
{
    if (!s) return;
    s->stopping = 1;
    SetEvent(s->wake);
    if (s->player) { WaitForSingleObject(s->player, 3000); CloseHandle(s->player); }
    vpci_destroy(s->pci);
    flush_all(s, 0);
    CloseHandle(s->wake);
    DeleteCriticalSection(&s->lock);
    free(s);
}

void bvsnd_set_muted(bvsnd *s, int muted) { InterlockedExchange(&s->muted, muted ? 1 : 0); }
uint64_t bvsnd_played_bytes(bvsnd *s) { return (uint64_t)s->played; }
