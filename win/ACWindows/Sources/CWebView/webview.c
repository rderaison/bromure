// A WebView2 for the app's own windows: see bromure_webview.h.
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <dwmapi.h>
#include <stdlib.h>
#include <wchar.h>
#include "WebView2.h"
#include "bromure_webview.h"

struct bromure_webview {
    LONG refs;
    HWND parent;
    int closed, devtools;
    wchar_t *folder, *page;
    bromure_webview_message_fn on_message;
    bromure_webview_ready_fn on_ready;
    void *ctx;
    ICoreWebView2Controller *controller;
    ICoreWebView2 *view;
};

static void wv_release(bromure_webview *w) {
    if (InterlockedDecrement(&w->refs) == 0) {
        free(w->folder);
        free(w->page);
        free(w);
    }
}

// One COM object per callback: IUnknown and an Invoke whose arguments
// depend on the handler's interface (every handler's vtable is these four).
typedef struct handler {
    const void *vtbl;
    LONG refs;
    bromure_webview *w;
} handler;

static HRESULT STDMETHODCALLTYPE h_qi(handler *h, REFIID riid, void **out) {
    // Asked only for its own interface or IUnknown by the runtime.
    (void)riid;
    *out = h;
    InterlockedIncrement(&h->refs);
    return S_OK;
}
static ULONG STDMETHODCALLTYPE h_addref(handler *h) { return (ULONG)InterlockedIncrement(&h->refs); }
static ULONG STDMETHODCALLTYPE h_release(handler *h) {
    LONG n = InterlockedDecrement(&h->refs);
    if (n == 0) {
        wv_release(h->w);
        free(h);
    }
    return (ULONG)n;
}

static void *new_handler(const void *vtbl, bromure_webview *w) {
    handler *h = calloc(1, sizeof *h);
    if (!h) return NULL;
    h->vtbl = vtbl;
    h->refs = 1;
    h->w = w;
    InterlockedIncrement(&w->refs);
    return h;
}

static int ours(const wchar_t *uri) {
    return uri && (wcsncmp(uri, L"https://bromure.ui/", 19) == 0 || wcscmp(uri, L"about:blank") == 0);
}

// --- The page's messages ---------------------------------------------------------
static HRESULT STDMETHODCALLTYPE on_message(handler *h, ICoreWebView2 *sender, ICoreWebView2WebMessageReceivedEventArgs *args) {
    (void)sender;
    bromure_webview *w = h->w;
    LPWSTR src = NULL, json = NULL;
    // Only from our own pages.
    if (SUCCEEDED(ICoreWebView2WebMessageReceivedEventArgs_get_Source(args, &src)) && ours(src) && !w->closed &&
        SUCCEEDED(ICoreWebView2WebMessageReceivedEventArgs_get_WebMessageAsJson(args, &json)) && json)
        w->on_message(w->ctx, json);
    CoTaskMemFree(src);
    CoTaskMemFree(json);
    return S_OK;
}
static const struct {
    void *qi, *addref, *release, *invoke;
} message_vtbl = {h_qi, h_addref, h_release, on_message};

// --- Nowhere but our pages ------------------------------------------------------
static HRESULT STDMETHODCALLTYPE on_navigation(handler *h, ICoreWebView2 *sender, ICoreWebView2NavigationStartingEventArgs *args) {
    (void)h, (void)sender;
    LPWSTR uri = NULL;
    if (FAILED(ICoreWebView2NavigationStartingEventArgs_get_Uri(args, &uri)) || !ours(uri))
        ICoreWebView2NavigationStartingEventArgs_put_Cancel(args, TRUE);
    CoTaskMemFree(uri);
    return S_OK;
}
static const struct {
    void *qi, *addref, *release, *invoke;
} navigation_vtbl = {h_qi, h_addref, h_release, on_navigation};

static HRESULT STDMETHODCALLTYPE on_new_window(handler *h, ICoreWebView2 *sender, ICoreWebView2NewWindowRequestedEventArgs *args) {
    (void)h, (void)sender;
    ICoreWebView2NewWindowRequestedEventArgs_put_Handled(args, TRUE);
    return S_OK;
}
static const struct {
    void *qi, *addref, *release, *invoke;
} new_window_vtbl = {h_qi, h_addref, h_release, on_new_window};

// The camera and microphone for our pages' previews (the settings' Media);
// nothing else.
static HRESULT STDMETHODCALLTYPE on_permission(handler *h, ICoreWebView2 *sender, ICoreWebView2PermissionRequestedEventArgs *args) {
    (void)h, (void)sender;
    LPWSTR uri = NULL;
    COREWEBVIEW2_PERMISSION_KIND kind = COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
    ICoreWebView2PermissionRequestedEventArgs_get_Uri(args, &uri);
    ICoreWebView2PermissionRequestedEventArgs_get_PermissionKind(args, &kind);
    int allow = ours(uri) && (kind == COREWEBVIEW2_PERMISSION_KIND_CAMERA || kind == COREWEBVIEW2_PERMISSION_KIND_MICROPHONE);
    ICoreWebView2PermissionRequestedEventArgs_put_State(
        args, allow ? COREWEBVIEW2_PERMISSION_STATE_ALLOW : COREWEBVIEW2_PERMISSION_STATE_DENY);
    CoTaskMemFree(uri);
    return S_OK;
}
static const struct {
    void *qi, *addref, *release, *invoke;
} permission_vtbl = {h_qi, h_addref, h_release, on_permission};

// --- The controller, then the page ------------------------------------------------
static HRESULT STDMETHODCALLTYPE on_controller(handler *h, HRESULT hr, ICoreWebView2Controller *controller) {
    bromure_webview *w = h->w;
    if (w->closed) return S_OK;
    if (FAILED(hr) || !controller) {
        w->on_ready(w->ctx, FAILED(hr) ? hr : E_FAIL);
        return S_OK;
    }
    w->controller = controller;
    ICoreWebView2Controller_AddRef(controller);
    ICoreWebView2Controller_get_CoreWebView2(controller, &w->view);

    // Transparent where the page is: Mica shows through.
    ICoreWebView2Controller2 *c2 = NULL;
    if (SUCCEEDED(ICoreWebView2Controller_QueryInterface(controller, &IID_ICoreWebView2Controller2, (void **)&c2))) {
        COREWEBVIEW2_COLOR clear = {0, 0, 0, 0};
        ICoreWebView2Controller2_put_DefaultBackgroundColor(c2, clear);
        ICoreWebView2Controller2_Release(c2);
    }

    ICoreWebView2Settings *s = NULL;
    if (SUCCEEDED(ICoreWebView2_get_Settings(w->view, &s))) {
        ICoreWebView2Settings_put_AreDevToolsEnabled(s, w->devtools ? TRUE : FALSE);
        ICoreWebView2Settings_put_AreDefaultContextMenusEnabled(s, w->devtools ? TRUE : FALSE);
        ICoreWebView2Settings_put_IsStatusBarEnabled(s, FALSE);
        ICoreWebView2Settings_put_IsZoomControlEnabled(s, FALSE);
        ICoreWebView2Settings_put_IsBuiltInErrorPageEnabled(s, FALSE);
        ICoreWebView2Settings3 *s3 = NULL;
        // A window, not a browser: no reload, find, print, zoom keys.
        if (!w->devtools && SUCCEEDED(ICoreWebView2Settings_QueryInterface(s, &IID_ICoreWebView2Settings3, (void **)&s3))) {
            ICoreWebView2Settings3_put_AreBrowserAcceleratorKeysEnabled(s3, FALSE);
            ICoreWebView2Settings3_Release(s3);
        }
        // CSS app-region: drag moves the window (the launch picker's band).
        ICoreWebView2Settings9 *s9 = NULL;
        if (SUCCEEDED(ICoreWebView2Settings_QueryInterface(s, &IID_ICoreWebView2Settings9, (void **)&s9))) {
            ICoreWebView2Settings9_put_IsNonClientRegionSupportEnabled(s9, TRUE);
            ICoreWebView2Settings9_Release(s9);
        }
        ICoreWebView2Settings_Release(s);
    }

    EventRegistrationToken tok;
    void *mh = new_handler(&message_vtbl, w), *nh = new_handler(&navigation_vtbl, w);
    void *wh = new_handler(&new_window_vtbl, w), *ph = new_handler(&permission_vtbl, w);
    if (mh) { ICoreWebView2_add_WebMessageReceived(w->view, mh, &tok); h_release(mh); }
    if (nh) { ICoreWebView2_add_NavigationStarting(w->view, nh, &tok); h_release(nh); }
    if (wh) { ICoreWebView2_add_NewWindowRequested(w->view, wh, &tok); h_release(wh); }
    if (ph) { ICoreWebView2_add_PermissionRequested(w->view, ph, &tok); h_release(ph); }

    ICoreWebView2_3 *v3 = NULL;
    hr = ICoreWebView2_QueryInterface(w->view, &IID_ICoreWebView2_3, (void **)&v3);
    if (SUCCEEDED(hr)) {
        hr = ICoreWebView2_3_SetVirtualHostNameToFolderMapping(v3, L"bromure.ui", w->folder,
                                                                COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_DENY_CORS);
        ICoreWebView2_3_Release(v3);
    }
    bromure_webview_resize(w);
    ICoreWebView2Controller_put_IsVisible(controller, TRUE);
    if (SUCCEEDED(hr)) {
        size_t n = wcslen(w->page) + 32;
        wchar_t *url = malloc(n * sizeof(wchar_t));
        if (url) {
            swprintf(url, n, L"https://bromure.ui/%ls", w->page);
            hr = ICoreWebView2_Navigate(w->view, url);
            free(url);
        }
    }
    w->on_ready(w->ctx, hr);
    return S_OK;
}
static const struct {
    void *qi, *addref, *release, *invoke;
} controller_vtbl = {h_qi, h_addref, h_release, on_controller};

static HRESULT STDMETHODCALLTYPE on_environment(handler *h, HRESULT hr, ICoreWebView2Environment *env) {
    bromure_webview *w = h->w;
    if (w->closed) return S_OK;
    if (FAILED(hr) || !env) {
        w->on_ready(w->ctx, FAILED(hr) ? hr : E_FAIL);
        return S_OK;
    }
    void *ch = new_handler(&controller_vtbl, w);
    if (!ch) return E_OUTOFMEMORY;
    hr = ICoreWebView2Environment_CreateCoreWebView2Controller(env, w->parent, ch);
    h_release(ch);
    if (FAILED(hr)) w->on_ready(w->ctx, hr);
    return S_OK;
}
static const struct {
    void *qi, *addref, *release, *invoke;
} environment_vtbl = {h_qi, h_addref, h_release, on_environment};

typedef HRESULT(STDAPICALLTYPE *create_env_fn)(PCWSTR, PCWSTR, ICoreWebView2EnvironmentOptions *,
                                               ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler *);

static wchar_t *dup(const wchar_t *s) {
    size_t n = wcslen(s) + 1;
    wchar_t *d = malloc(n * sizeof(wchar_t));
    if (d) memcpy(d, s, n * sizeof(wchar_t));
    return d;
}

bromure_webview *bromure_webview_create(void *parent, const wchar_t *user_data, const wchar_t *folder,
                                        const wchar_t *page, bromure_webview_message_fn on_msg,
                                        bromure_webview_ready_fn on_ready, void *ctx, int devtools) {
    // Beside the program only (never from the current folder or PATH).
    static create_env_fn create;
    if (!create) {
        HMODULE m = LoadLibraryExW(L"WebView2Loader.dll", NULL, LOAD_LIBRARY_SEARCH_APPLICATION_DIR);
        if (!m) return NULL;
        create = (create_env_fn)(void *)GetProcAddress(m, "CreateCoreWebView2EnvironmentWithOptions");
        if (!create) return NULL;
    }
    bromure_webview *w = calloc(1, sizeof *w);
    if (!w) return NULL;
    w->refs = 1;
    w->parent = (HWND)parent;
    w->devtools = devtools;
    w->folder = dup(folder);
    w->page = dup(page);
    w->on_message = on_msg;
    w->on_ready = on_ready;
    w->ctx = ctx;
    void *eh = new_handler(&environment_vtbl, w);
    HRESULT hr = eh ? create(NULL, user_data, NULL, eh) : E_OUTOFMEMORY;
    if (eh) h_release(eh);
    if (FAILED(hr)) {
        wv_release(w);
        return NULL;
    }
    return w;
}

int bromure_webview_post(bromure_webview *w, const wchar_t *json) {
    if (!w || w->closed || !w->view) return 0;
    return SUCCEEDED(ICoreWebView2_PostWebMessageAsJson(w->view, json));
}

void bromure_webview_resize(bromure_webview *w) {
    if (!w || !w->controller) return;
    RECT r;
    GetClientRect(w->parent, &r);
    ICoreWebView2Controller_put_Bounds(w->controller, r);
}

void bromure_webview_focus(bromure_webview *w) {
    if (w && w->controller) ICoreWebView2Controller_MoveFocus(w->controller, COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
}

void bromure_webview_destroy(bromure_webview *w) {
    if (!w) return;
    w->closed = 1;
    if (w->view) ICoreWebView2_Release(w->view);
    if (w->controller) {
        ICoreWebView2Controller_Close(w->controller);
        ICoreWebView2Controller_Release(w->controller);
    }
    w->view = NULL;
    w->controller = NULL;
    wv_release(w);
}

void bromure_window_backdrop(void *window, int dark, int mica) {
    HWND hwnd = (HWND)window;
    BOOL d = dark ? TRUE : FALSE;
    DwmSetWindowAttribute(hwnd, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &d, sizeof d);
    int round = 2; /* DWMWCP_ROUND: Windows 11's corners (and shadow) on frameless windows too */
    DwmSetWindowAttribute(hwnd, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, &round, sizeof round);
    if (!mica) return;
    int backdrop = 2; /* DWMSBT_MAINWINDOW: Mica */
    DwmSetWindowAttribute(hwnd, 38 /* DWMWA_SYSTEMBACKDROP_TYPE */, &backdrop, sizeof backdrop);
    MARGINS m = {-1, -1, -1, -1};
    DwmExtendFrameIntoClientArea(hwnd, &m);
}

int bromure_system_dark(void) {
    DWORD v = 1, n = sizeof v;
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                     L"AppsUseLightTheme", RRF_RT_REG_DWORD, NULL, &v, &n) != ERROR_SUCCESS)
        return 0;
    return v == 0;
}

unsigned bromure_system_accent(void) {
    DWORD v = 0, n = sizeof v;
    // 0xAABBGGRR
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\DWM", L"AccentColor", RRF_RT_REG_DWORD, NULL, &v,
                     &n) != ERROR_SUCCESS)
        return 0x0067C0;  // Windows 11's default blue
    return ((v & 0xFF) << 16) | (v & 0xFF00) | ((v >> 16) & 0xFF);
}
