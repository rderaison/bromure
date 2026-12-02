// The app's own windows' content (the profile settings, the launch picker):
// a WebView2 in a window's client area, showing pages from a folder of the
// app's (https://bromure.ui/...), talking to the program in JSON messages.
// Everything runs on the window's thread (an STA with a message loop).
// Windows (HWND) are passed as void * (Swift's WinSDK owns HWND's type).
#pragma once
#include <wchar.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct bromure_webview bromure_webview;

// A message from the page (window.chrome.webview.postMessage(obj)): its JSON.
typedef void (*bromure_webview_message_fn)(void *ctx, const wchar_t *json);
// The view is up (hr = S_OK) or couldn't be made (the runtime is missing...).
typedef void (*bromure_webview_ready_fn)(void *ctx, long hr);

// Makes the view in `parent` (filling its client area) and opens
// https://bromure.ui/<page>, the host name mapped to `folder`. Nothing
// else is navigated to (links go nowhere, no new windows). `user_data`:
// the runtime's profile folder. `devtools`: F12 and the inspector.
// NULL if WebView2Loader.dll isn't there.
bromure_webview *bromure_webview_create(void *parent, const wchar_t *user_data, const wchar_t *folder,
                                        const wchar_t *page, bromure_webview_message_fn on_message,
                                        bromure_webview_ready_fn on_ready, void *ctx, int devtools);
// To the page (window.chrome.webview's "message" event, its data the object).
int bromure_webview_post(bromure_webview *w, const wchar_t *json);
// After the parent's size changed.
void bromure_webview_resize(bromure_webview *w);
void bromure_webview_focus(bromure_webview *w);
// Closes the view (before the parent is destroyed).
void bromure_webview_destroy(bromure_webview *w);

// Windows 11's look for a top-level window: a dark or light frame, round
// corners, and with `mica` Mica behind the content (the page is
// transparent where it wants it).
void bromure_window_backdrop(void *hwnd, int dark, int mica);
// Is Windows in dark mode for apps? Its accent colour (0xRRGGBB).
int bromure_system_dark(void);
unsigned bromure_system_accent(void);

// An image file (any format Windows reads) as PNG, scaled down to `max_h`
// pixels high (0: as is). 0: done (*out to bromure_free); 1: not an image;
// 2: larger than `max_dim` either way (its size in *w, *h).
int bromure_image_png(const wchar_t *path, unsigned max_h, unsigned max_dim, unsigned char **out, unsigned *out_len,
                      unsigned *w, unsigned *h);
void bromure_free(void *p);
// A certificate's (DER) subject, for display. 0: not a certificate.
int bromure_cert_subject(const unsigned char *der, unsigned len, wchar_t *out, unsigned cap);

// Bytes returned to the caller (free `data` with bromure_free).
typedef struct bromure_bytes {
    uint8_t *data;
    unsigned len;
} bromure_bytes;

// Passkeys through Windows' WebAuthn (Windows Hello, security keys,
// phones): the user approves each one. HRESULTs; `client_data` is the
// clientDataJSON the caller built. A discoverable credential, user
// verification required.
long bromure_passkey_create(void *owner, const char *rp_id, const char *rp_name, const uint8_t *user_id, unsigned user_id_len,
                            const char *user_name, const char *display_name, const uint8_t *client_data,
                            unsigned client_data_len, bromure_bytes *credential_id, bromure_bytes *attestation);
long bromure_passkey_get(void *owner, const char *rp_id, const uint8_t *client_data, unsigned client_data_len,
                         const bromure_bytes *allowed, unsigned allowed_count, bromure_bytes *credential_id,
                         bromure_bytes *authenticator_data, bromure_bytes *signature, bromure_bytes *user_handle);
// The user said no (or closed the dialog).
int bromure_passkey_cancelled(long hr);

#ifdef __cplusplus
}
#endif
