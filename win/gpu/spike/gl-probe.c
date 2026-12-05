// Probe: does this host's OpenGL offer what an isolated renderer needs?
// - WGL_NV_DX_interop2 (GL rendering into a D3D11 texture shared with
//   another process);
// - a context at all (run it from a low-integrity token to check that).
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

typedef const char *(WINAPI *GetExtStr)(HDC);

int main(void)
{
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"GlProbe";
    RegisterClassW(&wc);
    HWND w = CreateWindowW(wc.lpszClassName, L"", WS_POPUP, 0, 0, 1, 1, NULL, NULL, wc.hInstance, NULL);
    HDC dc = GetDC(w);
    PIXELFORMATDESCRIPTOR pfd = {sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER,
                                 PFD_TYPE_RGBA, 32, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 24, 8, 0, PFD_MAIN_PLANE};
    if (!SetPixelFormat(dc, ChoosePixelFormat(dc, &pfd), &pfd)) { printf("pixel format failed\n"); return 1; }
    HGLRC c = wglCreateContext(dc);
    if (!c || !wglMakeCurrent(dc, c)) { printf("no GL context (%lu)\n", GetLastError()); return 1; }
    typedef const unsigned char *(WINAPI *GS)(unsigned);
    GS gs = (GS)(void *)GetProcAddress(GetModuleHandleW(L"opengl32.dll"), "glGetString");
    printf("GL %s / %s\n", gs(0x1F02), gs(0x1F01));
    GetExtStr ext = (GetExtStr)(void *)wglGetProcAddress("wglGetExtensionsStringARB");
    const char *e = ext ? ext(dc) : "";
    printf("WGL_NV_DX_interop2: %s\n", strstr(e, "WGL_NV_DX_interop2") ? "yes" : "no");
    printf("WGL_NV_DX_interop: %s\n", strstr(e, "WGL_NV_DX_interop") ? "yes" : "no");
    return 0;
}
