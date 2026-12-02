// Bromure's virtio-snd for Hyper-V guests: a virtio sound card emulated in
// this process (HDV, vpci.c), the counterpart of VZ's virtio sound device on
// macOS. One output stream, played on the default Windows audio endpoint
// through WASAPI, and with `microphone`, an input stream from the default
// capture endpoint. The guest runs the stock virtio_snd driver and PipeWire.
#ifndef BROMURE_VSND_H
#define BROMURE_VSND_H

#include <stdint.h>
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct bvsnd bvsnd;

// The HCS document's FlexibleIov entry for this device ("<instance>": {...}).
const char *bvsnd_flexible_iov_json(void);

// `hdv_host` from bromure_hdv_host. `log` may be NULL.
bvsnd *bvsnd_create(void *hdv_host, int microphone, void (*log)(void *context, const char *line), void *context,
                    char *error, int error_size);
void bvsnd_destroy(bvsnd *snd);

// The profile's speaker and microphone (endpoint ids from bvsnd_list; NULL
// or empty: Windows' default device). The streams reopen on them.
void bvsnd_set_devices(bvsnd *snd, const wchar_t *render, const wchar_t *capture);
// Windows' active playback (capture = 0) or recording devices, as
// "name<TAB>endpoint id<LF>" lines; the characters written.
int bvsnd_list(int capture, wchar_t *out, int cap);

// Silences the output (the session window's mute); the guest keeps playing.
void bvsnd_set_muted(bvsnd *snd, int muted);

// Bytes played and captured since the session started (diagnostics).
uint64_t bvsnd_played_bytes(bvsnd *snd);
uint64_t bvsnd_captured_bytes(bvsnd *snd);

#ifdef __cplusplus
}
#endif
#endif
