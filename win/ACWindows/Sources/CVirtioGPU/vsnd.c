// The virtio-snd device (virtio 1.2, section 5.14; Linux's
// include/uapi/linux/virtio_snd.h) over the HDV transport, through WASAPI
// (see bromure_vsnd.h).
//
// Queues: 0 control, 1 event (held, never used), 2 tx (playback), 3 rx
// (capture). Streams: 0 output; 1 input, only when the microphone is on
// (macOS adds VZ's input stream the same way). A tx buffer is kept until
// WASAPI has taken its samples, an rx buffer until it's full of captured
// ones: the guest's period clock is the real devices'.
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
static const GUID kIID_IAudioCaptureClient = {0xC8ADBD64, 0xE71E, 0x48a0, {0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}};
static const GUID kIID_IMMNotificationClient = {0x7991EEC9, 0x7E89, 0x4D85, {0x83, 0x90, 0x6C, 0x70, 0x3C, 0xEC, 0x60, 0xC0}};

// virtio_snd.h
enum {
    R_JACK_INFO = 1, R_PCM_INFO = 0x0100, R_PCM_SET_PARAMS, R_PCM_PREPARE, R_PCM_RELEASE, R_PCM_START, R_PCM_STOP,
    R_CHMAP_INFO = 0x0200,
    S_OK_ = 0x8000, S_BAD_MSG, S_NOT_SUPP, S_IO_ERR,
    FMT_S16 = 5,
    RATE_44100 = 6, RATE_48000 = 7,
    DIR_OUTPUT = 0, DIR_INPUT = 1,
    Q_CONTROL = 0, Q_EVENT = 1, Q_TX = 2, Q_RX = 3,
};

#pragma pack(push, 1)
struct snd_query_info { uint32_t code, start_id, count, size; };
struct snd_pcm_info {
    uint32_t hda_fn_nid, features;
    uint64_t formats, rates;
    uint8_t direction, channels_min, channels_max, padding[5];
};
struct snd_pcm_hdr { uint32_t code, stream_id; };
struct snd_pcm_set_params {
    uint32_t code, stream_id, buffer_bytes, period_bytes, features;
    uint8_t channels, format, rate, padding;
};
#pragma pack(pop)

// A buffer the guest gave: tx, its samples (status after); rx, room for
// `len` captured bytes (then the status).
typedef struct io_item {
    vpci_chain chain;           // the writable buffers (no request bytes kept)
    uint8_t *data;
    uint32_t len, pos;
    uint64_t end;               // tx: where its last frame sits in what Windows was given
    struct io_item *next;
} io_item;

typedef struct stream {
    uint8_t direction, channels, rate;
    volatile LONG generation;   // bumped by PREPARE: the thread reopens WASAPI
    volatile LONG running;
    io_item *head, *tail;
    HANDLE thread;
} stream;

struct bvsnd {
    vpci *pci;
    void (*log)(void *, const char *);
    void *log_ctx;
    CRITICAL_SECTION lock;
    stream streams[2];
    uint32_t nstreams;
    volatile LONG muted;
    HANDLE wake;
    volatile int stopping;
    volatile LONG64 played, captured;
    int debug, peak, in_peak;   // BROMURE_DEBUG_SOUND: sample levels logged
    ULONGLONG peak_at, in_peak_at;
    // The profile's devices (endpoint ids); empty: Windows' default.
    wchar_t render_id[512], capture_id[512];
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
// Queues of kept buffers
// ---------------------------------------------------------------------------

static void push(bvsnd *s, stream *st, io_item *it)
{
    EnterCriticalSection(&s->lock);
    if (st->tail) st->tail->next = it; else st->head = it;
    st->tail = it;
    LeaveCriticalSection(&s->lock);
    SetEvent(s->wake);
}

static io_item *front(bvsnd *s, stream *st)
{
    EnterCriticalSection(&s->lock);
    io_item *it = st->head;
    LeaveCriticalSection(&s->lock);
    return it;
}

static void pop(bvsnd *s, stream *st)
{
    EnterCriticalSection(&s->lock);
    io_item *it = st->head;
    if (it) { st->head = it->next; if (!st->head) st->tail = NULL; }
    LeaveCriticalSection(&s->lock);
}

// The buffer back to the guest: rx, its captured bytes then the status;
// tx, the status.
static void complete(bvsnd *s, stream *st, io_item *it, uint32_t status)
{
    uint32_t tail[2] = {status, 0};  // virtio_snd_pcm_status: status, latency_bytes
    uint32_t written;
    if (st->direction == DIR_INPUT) {
        uint8_t *buf = malloc((size_t)it->len + sizeof tail);
        if (!buf) { written = 0; }
        else {
            memcpy(buf, it->data, it->len);
            memcpy(buf + it->len, tail, sizeof tail);
            written = vpci_write_reply(s->pci, &it->chain, buf, it->len + (uint32_t)sizeof tail);
            free(buf);
        }
        vpci_complete(s->pci, Q_RX, it->chain.head, written);
    } else {
        written = vpci_write_reply(s->pci, &it->chain, tail, sizeof tail);
        vpci_complete(s->pci, Q_TX, it->chain.head, written);
    }
    free(it->data);
    free(it);
}

static void flush_stream(bvsnd *s, stream *st, uint32_t status)
{
    EnterCriticalSection(&s->lock);
    io_item *it = st->head;
    st->head = st->tail = NULL;
    LeaveCriticalSection(&s->lock);
    while (it) {
        io_item *n = it->next;
        if (status) complete(s, st, it, status);
        else { free(it->data); free(it); }
        it = n;
    }
}

// ---------------------------------------------------------------------------
// WASAPI
// ---------------------------------------------------------------------------

typedef struct endpoint {
    IMMDevice *dev;
    IAudioClient *client;
    void *service;              // IAudioRenderClient or IAudioCaptureClient
    UINT32 frames, frame_bytes;
    UINT64 written;             // frames given to Windows since it was opened
    int started;
} endpoint;

static void close_endpoint(endpoint *e, int capture)
{
    if (e->service) {
        if (capture) IAudioCaptureClient_Release((IAudioCaptureClient *)e->service);
        else IAudioRenderClient_Release((IAudioRenderClient *)e->service);
    }
    if (e->client) { IAudioClient_Stop(e->client); IAudioClient_Release(e->client); }
    if (e->dev) IMMDevice_Release(e->dev);
    memset(e, 0, sizeof *e);
}

static int open_endpoint(bvsnd *s, IMMDeviceEnumerator *en, stream *st, endpoint *e, HRESULT *last)
{
    int capture = st->direction == DIR_INPUT;
    WAVEFORMATEX wfx = {0};
    wfx.wFormatTag = WAVE_FORMAT_PCM;
    wfx.nChannels = st->channels ? st->channels : (capture ? 1 : 2);
    wfx.nSamplesPerSec = st->rate == RATE_44100 ? 44100 : 48000;
    wfx.wBitsPerSample = 16;
    wfx.nBlockAlign = (WORD)(wfx.nChannels * 2);
    wfx.nAvgBytesPerSec = wfx.nSamplesPerSec * wfx.nBlockAlign;
    e->frame_bytes = wfx.nBlockAlign;
    // The profile's device when there is one and it's there; else Windows' default.
    wchar_t want[512];
    EnterCriticalSection(&s->lock);
    wcscpy_s(want, 512, capture ? s->capture_id : s->render_id);
    LeaveCriticalSection(&s->lock);
    HRESULT hr = E_FAIL;
    if (want[0]) {
        hr = IMMDeviceEnumerator_GetDevice(en, want, &e->dev);
        DWORD state = 0;
        if (SUCCEEDED(hr) && (FAILED(IMMDevice_GetState(e->dev, &state)) || state != DEVICE_STATE_ACTIVE)) {
            IMMDevice_Release(e->dev);
            e->dev = NULL;
            hr = E_FAIL;
        }
    }
    if (FAILED(hr)) hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(en, capture ? eCapture : eRender, eConsole, &e->dev);
    if (SUCCEEDED(hr)) hr = IMMDevice_Activate(e->dev, &kIID_IAudioClient, CLSCTX_ALL, NULL, (void **)&e->client);
    // Windows converts from the mix format (rate, channels, float).
    if (SUCCEEDED(hr))
        hr = IAudioClient_Initialize(e->client, AUDCLNT_SHAREMODE_SHARED,
                                     AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                     600000 /* 60 ms */, 0, &wfx, NULL);
    if (SUCCEEDED(hr)) hr = IAudioClient_GetBufferSize(e->client, &e->frames);
    if (SUCCEEDED(hr))
        hr = IAudioClient_GetService(e->client, capture ? &kIID_IAudioCaptureClient : &kIID_IAudioRenderClient, &e->service);
    if (FAILED(hr)) {
        // Said once per outcome (it's retried every few seconds).
        if (hr != *last)
            slog(s, "sound: %s %u Hz x%u unavailable (%08lx)", capture ? "input" : "output", wfx.nSamplesPerSec,
                 wfx.nChannels, hr);
        if (hr != *last && hr == (HRESULT)0x80070490)
            slog(s, "sound: (no %s device is connected or enabled; retrying)", capture ? "recording" : "playback");
        *last = hr;
        close_endpoint(e, capture);
        e->frame_bytes = wfx.nBlockAlign;
        return 0;
    }
    *last = S_OK;
    slog(s, "sound: %s %u Hz, %u channel(s), 16-bit", capture ? "input" : "output", wfx.nSamplesPerSec, wfx.nChannels);
    return 1;
}

// Without a device, buffers still complete at the stream's real rate (the
// guest's clock runs; input is silence): `ms` milliseconds' worth.
static void run_without_device(bvsnd *s, stream *st, uint32_t ms, uint32_t frame_bytes)
{
    uint32_t budget = (st->rate == RATE_44100 ? 44100 : 48000) * frame_bytes / 1000 * ms;
    while (budget) {
        io_item *it = front(s, st);
        if (!it) break;
        uint32_t n = it->len - it->pos < budget ? it->len - it->pos : budget;
        if (st->direction == DIR_INPUT) memset(it->data + it->pos, 0, n);
        it->pos += n;
        budget -= n;
        if (it->pos < it->len) break;
        pop(s, st);
        complete(s, st, it, S_OK_);
    }
}

// Output buffers that were given to a device since closed: back to the
// guest (their samples are gone with it).
static void complete_written(bvsnd *s, stream *st, uint32_t frame_bytes)
{
    for (;;) {
        io_item *it = front(s, st);
        if (!it || it->len - it->pos >= frame_bytes) break;
        pop(s, st);
        complete(s, st, it, S_OK_);
    }
}

// The guest's samples go to Windows as far ahead as its buffer has room,
// but each buffer goes back to the guest only once Windows has played it,
// as hardware reports its position. Completing at copy time drained a
// small guest ring at once: PipeWire's low-latency streams (Chromium)
// took that for an underrun and re-prepared every 10 ms, and nothing played.
static void play(bvsnd *s, stream *st, endpoint *e)
{
    UINT32 padding = 0;
    HRESULT ph = IAudioClient_GetCurrentPadding(e->client, &padding);
    if (FAILED(ph)) {
        if (s->debug) slog(s, "sound: padding failed (%08lx)", ph);
        st->generation++;
        return;
    }
    UINT64 played = e->written - padding;
    for (;;) {
        io_item *it = front(s, st);
        if (!it || it->len - it->pos >= e->frame_bytes || it->end > played) break;
        pop(s, st);
        complete(s, st, it, S_OK_);
    }
    UINT32 room = e->frames - padding;
    while (room) {
        // The first buffer not yet given to Windows.
        EnterCriticalSection(&s->lock);
        io_item *it = st->head;
        while (it && it->len - it->pos < e->frame_bytes) it = it->next;
        LeaveCriticalSection(&s->lock);
        if (!it) break;
        UINT32 want = (it->len - it->pos) / e->frame_bytes;
        UINT32 n = want < room ? want : room;
        BYTE *buf = NULL;
        HRESULT bh = IAudioRenderClient_GetBuffer((IAudioRenderClient *)e->service, n, &buf);
        if (FAILED(bh)) {
            if (s->debug) slog(s, "sound: buffer of %u frames (room %u) failed (%08lx)", n, room, bh);
            st->generation++;
            return;
        }
        if (s->muted) memset(buf, 0, (size_t)n * e->frame_bytes);
        else memcpy(buf, it->data + it->pos, (size_t)n * e->frame_bytes);
        if (s->debug) {
            // BROMURE_DEBUG_SOUND: the loudest sample, every 2 s.
            const int16_t *v = (const int16_t *)buf;
            for (UINT32 k = 0; k < n * e->frame_bytes / 2; k++) {
                int a = v[k] < 0 ? -v[k] : v[k];
                if (a > s->peak) s->peak = a;
            }
            if (GetTickCount64() >= s->peak_at) {
                slog(s, "sound: peak %d/32767, padding %u of %u frames, started %d", s->peak, padding, e->frames, e->started);
                s->peak = 0;
                s->peak_at = GetTickCount64() + 2000;
            }
        }
        IAudioRenderClient_ReleaseBuffer((IAudioRenderClient *)e->service, n, 0);
        it->pos += n * e->frame_bytes;
        e->written += n;
        it->end = e->written;
        InterlockedAdd64(&s->played, (LONG64)n * e->frame_bytes);
        room -= n;
    }
}

static void record(bvsnd *s, stream *st, endpoint *e)
{
    for (;;) {
        BYTE *data = NULL;
        UINT32 frames = 0;
        DWORD flags = 0;
        HRESULT hr = IAudioCaptureClient_GetBuffer((IAudioCaptureClient *)e->service, &data, &frames, &flags, NULL, NULL);
        if (hr == AUDCLNT_S_BUFFER_EMPTY || FAILED(hr) || !frames) {
            if (FAILED(hr)) st->generation++;
            return;
        }
        uint32_t bytes = frames * e->frame_bytes, at = 0;
        if (s->debug) {
            // BROMURE_DEBUG_SOUND: the microphone's loudest sample, every 2 s.
            const int16_t *v = (const int16_t *)data;
            for (UINT32 k = 0; k < bytes / 2 && !(flags & AUDCLNT_BUFFERFLAGS_SILENT); k++) {
                int a = v[k] < 0 ? -v[k] : v[k];
                if (a > s->in_peak) s->in_peak = a;
            }
            if (GetTickCount64() >= s->in_peak_at) {
                slog(s, "sound: input peak %d/32767, flags %lx, guest buffers %s", s->in_peak, flags,
                     front(s, st) ? "queued" : "none");
                s->in_peak = 0;
                s->in_peak_at = GetTickCount64() + 2000;
            }
        }
        while (at < bytes) {
            io_item *it = front(s, st);
            if (!it) break;  // no buffer from the guest: these samples are dropped
            uint32_t n = it->len - it->pos < bytes - at ? it->len - it->pos : bytes - at;
            if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) || s->muted) memset(it->data + it->pos, 0, n);
            else memcpy(it->data + it->pos, data + at, n);
            it->pos += n;
            at += n;
            if (it->pos == it->len) {
                pop(s, st);
                complete(s, st, it, S_OK_);
            }
        }
        InterlockedAdd64(&s->captured, bytes);
        IAudioCaptureClient_ReleaseBuffer((IAudioCaptureClient *)e->service, frames);
    }
}

// Windows' default device changing (headphones plugged in, another output
// chosen, the monitor's speakers waking): the stream moves to it.
typedef struct notifier {
    const IMMNotificationClientVtbl *vtbl;
    LONG refs;
    bvsnd *s;
    stream *st;
} notifier;

static HRESULT STDMETHODCALLTYPE n_qi(IMMNotificationClient *This, REFIID riid, void **out)
{
    if (IsEqualIID(riid, &IID_IUnknown) || IsEqualIID(riid, &kIID_IMMNotificationClient)) {
        *out = This;
        InterlockedIncrement(&((notifier *)This)->refs);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}
static ULONG STDMETHODCALLTYPE n_addref(IMMNotificationClient *This) { return InterlockedIncrement(&((notifier *)This)->refs); }
static ULONG STDMETHODCALLTYPE n_release(IMMNotificationClient *This)
{
    LONG n = InterlockedDecrement(&((notifier *)This)->refs);
    if (!n) free(This);
    return n;
}
static void n_bump(notifier *n)
{
    if (n->s->debug) slog(n->s, "sound: Windows' devices changed");
    InterlockedIncrement(&n->st->generation);
    SetEvent(n->s->wake);
}
static HRESULT STDMETHODCALLTYPE n_state(IMMNotificationClient *This, LPCWSTR id, DWORD state)
{
    (void)id, (void)state;
    n_bump((notifier *)This);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE n_added(IMMNotificationClient *This, LPCWSTR id) { (void)This, (void)id; return S_OK; }
static HRESULT STDMETHODCALLTYPE n_removed(IMMNotificationClient *This, LPCWSTR id) { (void)This, (void)id; return S_OK; }
static HRESULT STDMETHODCALLTYPE n_default(IMMNotificationClient *This, EDataFlow flow, ERole role, LPCWSTR id)
{
    (void)id;
    notifier *n = (notifier *)This;
    if (role == eConsole && flow == (n->st->direction == DIR_INPUT ? eCapture : eRender)) n_bump(n);
    return S_OK;
}
static HRESULT STDMETHODCALLTYPE n_prop(IMMNotificationClient *This, LPCWSTR id, const PROPERTYKEY key)
{
    (void)This, (void)id, (void)key;
    return S_OK;
}
static const IMMNotificationClientVtbl notifier_vtbl = {n_qi, n_addref, n_release, n_state, n_added, n_removed, n_default, n_prop};

typedef struct thread_arg { bvsnd *s; stream *st; } thread_arg;

static DWORD WINAPI stream_thread(LPVOID p)
{
    thread_arg *a = p;
    bvsnd *s = a->s;
    stream *st = a->st;
    free(a);
    int capture = st->direction == DIR_INPUT;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    IMMDeviceEnumerator *en = NULL;
    HRESULT hr = CoCreateInstance(&kCLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &kIID_IMMDeviceEnumerator, (void **)&en);
    if (FAILED(hr)) slog(s, "sound: no audio endpoints (%08lx)", hr);
    notifier *nc = NULL;
    if (en && (nc = calloc(1, sizeof *nc))) {
        nc->vtbl = &notifier_vtbl;
        nc->refs = 1;
        nc->s = s;
        nc->st = st;
        if (FAILED(IMMDeviceEnumerator_RegisterEndpointNotificationCallback(en, (IMMNotificationClient *)nc))) {
            free(nc);
            nc = NULL;
        }
    }
    endpoint e = {0};
    e.frame_bytes = capture ? 2 : 4;
    LONG gen = -1;
    HRESULT last = S_OK;
    ULONGLONG retry = 0;
    int was_running = 0;
    while (!s->stopping) {
        WaitForSingleObject(s->wake, 10);
        if (s->stopping) break;
        // No device while playing: tried again every 2 s (one may come).
        if (!e.client && st->running && en && GetTickCount64() >= retry) {
            retry = GetTickCount64() + 2000;
            if (gen == st->generation) InterlockedIncrement(&st->generation);
        }
        if (gen != st->generation) {
            if (!capture) complete_written(s, st, e.frame_bytes);
            close_endpoint(&e, capture);
            gen = st->generation;
            if (en) open_endpoint(s, en, st, &e, &last);
            else e.frame_bytes = (st->channels ? st->channels : 2) * 2;
        }
        if (!st->running) {
            if (was_running) {
                // Stopped: what Windows still holds is dropped, and every
                // output buffer goes back (the guest's driver waits for them
                // all before it lets the stream go, as hardware returns them).
                was_running = 0;
                if (e.client) { IAudioClient_Stop(e.client); IAudioClient_Reset(e.client); }
                e.written = 0;
                e.started = 0;
                if (!capture)
                    for (io_item *it; (it = front(s, st)) != NULL;) { pop(s, st); complete(s, st, it, S_OK_); }
            }
            continue;
        }
        was_running = 1;
        if (!e.client) { run_without_device(s, st, 10, e.frame_bytes); continue; }
        if (capture) record(s, st, &e); else play(s, st, &e);
        if (!e.started) {
            HRESULT sh = IAudioClient_Start(e.client);
            if (FAILED(sh)) slog(s, "sound: %s didn't start (%08lx)", capture ? "input" : "output", sh);
            e.started = 1;
        }
    }
    close_endpoint(&e, capture);
    if (nc) {
        IMMDeviceEnumerator_UnregisterEndpointNotificationCallback(en, (IMMNotificationClient *)nc);
        n_release((IMMNotificationClient *)nc);
    }
    if (en) IMMDeviceEnumerator_Release(en);
    CoUninitialize();
    return 0;
}

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

static void devcfg_read(void *ctx, uint32_t off, uint8_t *buf, uint32_t len)
{
    bvsnd *s = ctx;
    uint32_t cfg[3] = {0, s->nstreams, 0};  // jacks, streams, chmaps
    if (off < sizeof cfg) memcpy(buf, (uint8_t *)cfg + off, len <= sizeof cfg - off ? len : sizeof cfg - off);
}

static int status_reply(uint8_t *reply, uint32_t status)
{
    memcpy(reply, &status, 4);
    return 4;
}

static stream *pcm_stream(bvsnd *s, const vpci_chain *c)
{
    if (c->req_len < sizeof(struct snd_pcm_hdr)) return NULL;
    struct snd_pcm_hdr h;
    memcpy(&h, c->req, sizeof h);
    return h.stream_id < s->nstreams ? &s->streams[h.stream_id] : NULL;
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
        if ((uint64_t)q.start_id + q.count > s->nstreams || q.size < sizeof(struct snd_pcm_info) ||
            4 + (uint64_t)q.count * q.size > cap)
            return status_reply(reply, S_BAD_MSG);
        status_reply(reply, S_OK_);
        memset(reply + 4, 0, (size_t)q.count * q.size);
        for (uint32_t i = 0; i < q.count; ++i) {
            stream *st = &s->streams[q.start_id + i];
            struct snd_pcm_info info = {0};
            info.formats = 1ull << FMT_S16;
            info.rates = 1ull << RATE_44100 | 1ull << RATE_48000;
            info.direction = st->direction;
            info.channels_min = 1;
            info.channels_max = 2;
            memcpy(reply + 4 + (size_t)i * q.size, &info, sizeof info);
        }
        return (int)(4 + q.count * q.size);
    }
    case R_PCM_SET_PARAMS: {
        if (c->req_len < sizeof(struct snd_pcm_set_params)) return status_reply(reply, S_BAD_MSG);
        struct snd_pcm_set_params p;
        memcpy(&p, c->req, sizeof p);
        if (p.stream_id >= s->nstreams || p.format != FMT_S16 || (p.rate != RATE_44100 && p.rate != RATE_48000) ||
            p.channels < 1 || p.channels > 2 || !p.buffer_bytes || !p.period_bytes)
            return status_reply(reply, S_NOT_SUPP);
        s->streams[p.stream_id].channels = p.channels;
        s->streams[p.stream_id].rate = p.rate;
        return status_reply(reply, S_OK_);
    }
    case R_PCM_PREPARE: case R_PCM_START: case R_PCM_STOP: case R_PCM_RELEASE: {
        stream *st = pcm_stream(s, c);
        if (!st) return status_reply(reply, S_BAD_MSG);
        if (code == R_PCM_PREPARE) {
            if (s->debug) slog(s, "sound: guest prepared stream %u", (unsigned)(st - s->streams));
            InterlockedIncrement(&st->generation);
        }
        else if (code == R_PCM_START) InterlockedExchange(&st->running, 1);
        else InterlockedExchange(&st->running, 0);
        if (code == R_PCM_RELEASE) flush_stream(s, st, S_OK_);
        SetEvent(s->wake);
        return status_reply(reply, S_OK_);
    }
    case R_JACK_INFO:
    case R_CHMAP_INFO:
    default:
        return status_reply(reply, S_BAD_MSG);  // no jacks, no channel maps
    }
}

// An I/O buffer: virtio_snd_pcm_xfer (the stream id), then for tx the
// samples; the writable part is rx's room for samples, then the status.
static int io_request(bvsnd *s, unsigned q, const vpci_chain *c, uint8_t *reply)
{
    uint32_t sid;
    if (c->req_len < 4) return status_reply(reply, S_BAD_MSG);
    memcpy(&sid, c->req, 4);
    stream *st = sid < s->nstreams ? &s->streams[sid] : NULL;
    int input = q == Q_RX;
    if (!st || st->direction != (input ? DIR_INPUT : DIR_OUTPUT)) return status_reply(reply, S_BAD_MSG);
    io_item *it = calloc(1, sizeof *it);
    if (!it) return status_reply(reply, S_IO_ERR);
    it->chain = *c;
    it->chain.req = NULL;
    if (input) {
        uint64_t room = 0;
        for (unsigned k = 0; k < c->nout; ++k) room += c->out[k].len;
        if (room < 8 || room > (1u << 20) + 8) { free(it); return status_reply(reply, S_BAD_MSG); }
        it->len = (uint32_t)(room - 8);  // the status takes the last 8 bytes
    } else {
        it->len = c->req_len - 4;
    }
    it->data = malloc(it->len ? it->len : 1);
    if (!it->data) { free(it); return status_reply(reply, S_IO_ERR); }
    if (!input) memcpy(it->data, c->req + 4, it->len);
    push(s, st, it);
    return -1;  // completed when played or filled
}

static int request(void *ctx, unsigned q, const vpci_chain *c, uint8_t *reply, uint32_t cap)
{
    bvsnd *s = ctx;
    if (q == Q_CONTROL) return control(s, c, reply, cap);
    if (q == Q_TX || q == Q_RX) return io_request(s, q, c, reply);
    return -1;  // events are held
}

static void reset(void *ctx)
{
    bvsnd *s = ctx;
    for (uint32_t i = 0; i < s->nstreams; ++i) {
        InterlockedExchange(&s->streams[i].running, 0);
        flush_stream(s, &s->streams[i], 0);  // the queues are gone with the reset
    }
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

void bvsnd_set_devices(bvsnd *s, const wchar_t *render, const wchar_t *capture)
{
    EnterCriticalSection(&s->lock);
    wcscpy_s(s->render_id, 512, render ? render : L"");
    wcscpy_s(s->capture_id, 512, capture ? capture : L"");
    LeaveCriticalSection(&s->lock);
    for (uint32_t i = 0; i < s->nstreams; ++i) InterlockedIncrement(&s->streams[i].generation);
    SetEvent(s->wake);
}

// PKEY_Device_FriendlyName
static const PROPERTYKEY kFriendlyName = {{0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}}, 14};

int bvsnd_list(int capture, wchar_t *out, int cap)
{
    int used = 0;
    if (cap > 0) out[0] = 0;
    HRESULT co = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    IMMDeviceEnumerator *en = NULL;
    IMMDeviceCollection *list = NULL;
    if (SUCCEEDED(CoCreateInstance(&kCLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &kIID_IMMDeviceEnumerator, (void **)&en)) &&
        SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(en, capture ? eCapture : eRender,
                                                      getenv("BROMURE_TEST_ALL_AUDIO_DEVICES") ? DEVICE_STATEMASK_ALL : DEVICE_STATE_ACTIVE, &list))) {
        UINT n = 0;
        IMMDeviceCollection_GetCount(list, &n);
        for (UINT i = 0; i < n; i++) {
            IMMDevice *d = NULL;
            IPropertyStore *ps = NULL;
            LPWSTR id = NULL;
            PROPVARIANT name;
            PropVariantInit(&name);
            if (SUCCEEDED(IMMDeviceCollection_Item(list, i, &d)) && SUCCEEDED(IMMDevice_GetId(d, &id)) &&
                SUCCEEDED(IMMDevice_OpenPropertyStore(d, STGM_READ, &ps)) &&
                SUCCEEDED(IPropertyStore_GetValue(ps, &kFriendlyName, &name)) && name.vt == VT_LPWSTR) {
                int need = (int)(wcslen(name.pwszVal) + wcslen(id) + 2);
                if (used + need < cap) used += swprintf(out + used, cap - used, L"%ls\t%ls\n", name.pwszVal, id);
            }
            PropVariantClear(&name);
            if (ps) IPropertyStore_Release(ps);
            CoTaskMemFree(id);
            if (d) IMMDevice_Release(d);
        }
    }
    if (list) IMMDeviceCollection_Release(list);
    if (en) IMMDeviceEnumerator_Release(en);
    if (SUCCEEDED(co)) CoUninitialize();
    return used;
}

bvsnd *bvsnd_create(void *hdv_host, int microphone, void (*log)(void *, const char *), void *context, char *error,
                    int error_size)
{
    bvsnd *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->log = log;
    s->log_ctx = context;
    s->debug = getenv("BROMURE_DEBUG_SOUND") != NULL;
    s->nstreams = microphone ? 2 : 1;
    s->streams[0] = (stream){.direction = DIR_OUTPUT, .channels = 2, .rate = RATE_48000};
    s->streams[1] = (stream){.direction = DIR_INPUT, .channels = 1, .rate = RATE_48000};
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
    for (uint32_t i = 0; i < s->nstreams; ++i) {
        thread_arg *a = malloc(sizeof *a);
        if (!a) continue;
        a->s = s;
        a->st = &s->streams[i];
        s->streams[i].thread = CreateThread(NULL, 0, stream_thread, a, 0, NULL);
    }
    return s;
}

void bvsnd_destroy(bvsnd *s)
{
    if (!s) return;
    s->stopping = 1;
    SetEvent(s->wake);
    for (uint32_t i = 0; i < s->nstreams; ++i)
        if (s->streams[i].thread) { WaitForSingleObject(s->streams[i].thread, 3000); CloseHandle(s->streams[i].thread); }
    vpci_destroy(s->pci);
    for (uint32_t i = 0; i < s->nstreams; ++i) flush_stream(s, &s->streams[i], 0);
    CloseHandle(s->wake);
    DeleteCriticalSection(&s->lock);
    free(s);
}

void bvsnd_set_muted(bvsnd *s, int muted) { InterlockedExchange(&s->muted, muted ? 1 : 0); }
uint64_t bvsnd_played_bytes(bvsnd *s) { return (uint64_t)s->played; }
uint64_t bvsnd_captured_bytes(bvsnd *s) { return (uint64_t)s->captured; }
