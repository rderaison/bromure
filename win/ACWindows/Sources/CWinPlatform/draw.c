// Anti-aliased shapes for the browser's native chrome (Edge's look: rounded
// tabs with flared feet, pill-shaped fields), through GDI+'s flat API
// (gdiplus.dll), declared here: the SDK's header for it is C++ only.
#include "CWinPlatform.h"

typedef int GpStatus;
typedef struct { UINT32 GdiplusVersion; void *DebugEventCallback; BOOL SuppressBackgroundThread; BOOL SuppressExternalCodecs; } GdiplusStartupInput;
GpStatus WINAPI GdiplusStartup(ULONG_PTR *token, const GdiplusStartupInput *input, void *output);
GpStatus WINAPI GdipCreateFromHDC(HDC hdc, void **graphics);
GpStatus WINAPI GdipDeleteGraphics(void *graphics);
GpStatus WINAPI GdipSetSmoothingMode(void *graphics, int mode);
GpStatus WINAPI GdipSetPixelOffsetMode(void *graphics, int mode);
GpStatus WINAPI GdipCreatePath(int fillMode, void **path);
GpStatus WINAPI GdipDeletePath(void *path);
GpStatus WINAPI GdipAddPathArc(void *path, float x, float y, float w, float h, float start, float sweep);
GpStatus WINAPI GdipAddPathLine(void *path, float x1, float y1, float x2, float y2);
GpStatus WINAPI GdipClosePathFigure(void *path);
GpStatus WINAPI GdipCreateSolidFill(UINT32 argb, void **brush);
GpStatus WINAPI GdipDeleteBrush(void *brush);
GpStatus WINAPI GdipFillPath(void *graphics, void *brush, void *path);
GpStatus WINAPI GdipCreatePen1(UINT32 argb, float width, int unit, void **pen);
GpStatus WINAPI GdipDeletePen(void *pen);
GpStatus WINAPI GdipDrawPath(void *graphics, void *pen, void *path);

static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
static int ready;

static BOOL CALLBACK start(PINIT_ONCE o, PVOID p, PVOID *c) {
    (void)o; (void)p; (void)c;
    ULONG_PTR token;
    GdiplusStartupInput in = {1, NULL, FALSE, FALSE};
    ready = GdiplusStartup(&token, &in, NULL) == 0;
    return TRUE;
}

static void *begin(HDC dc) {
    InitOnceExecuteOnce(&once, start, NULL, NULL);
    if (!ready) return NULL;
    void *g = NULL;
    if (GdipCreateFromHDC(dc, &g)) return NULL;
    GdipSetSmoothingMode(g, 4 /* anti-alias */);
    GdipSetPixelOffsetMode(g, 4 /* half */);
    return g;
}

static void fill(void *g, void *path, unsigned argb, unsigned border_argb, float border) {
    void *b = NULL;
    if (!GdipCreateSolidFill(argb, &b)) { GdipFillPath(g, b, path); GdipDeleteBrush(b); }
    if (border > 0) {
        void *pen = NULL;
        if (!GdipCreatePen1(border_argb, border, 2 /* pixel */, &pen)) { GdipDrawPath(g, pen, path); GdipDeletePen(pen); }
    }
}

void bromure_fill_round_rect(HDC dc, float x, float y, float w, float h, float r, unsigned argb,
                             unsigned border_argb, float border) {
    void *g = begin(dc), *p = NULL;
    if (!g) return;
    if (r * 2 > w) r = w / 2;
    if (r * 2 > h) r = h / 2;
    if (!GdipCreatePath(0, &p)) {
        if (r <= 0) {
            GdipAddPathLine(p, x, y, x + w, y);
            GdipAddPathLine(p, x + w, y, x + w, y + h);
            GdipAddPathLine(p, x + w, y + h, x, y + h);
        } else {
            GdipAddPathArc(p, x, y, 2 * r, 2 * r, 180, 90);
            GdipAddPathArc(p, x + w - 2 * r, y, 2 * r, 2 * r, 270, 90);
            GdipAddPathArc(p, x + w - 2 * r, y + h - 2 * r, 2 * r, 2 * r, 0, 90);
            GdipAddPathArc(p, x, y + h - 2 * r, 2 * r, 2 * r, 90, 90);
        }
        GdipClosePathFigure(p);
        fill(g, p, argb, border_argb, border);
        GdipDeletePath(p);
    }
    GdipDeleteGraphics(g);
}

void bromure_fill_tab(HDC dc, float x, float y, float w, float h, float r, unsigned argb) {
    void *g = begin(dc), *p = NULL;
    if (!g) return;
    if (!GdipCreatePath(0, &p)) {
        // A rounded top, and feet curving out into the toolbar below.
        GdipAddPathArc(p, x - 2 * r, y + h - 2 * r, 2 * r, 2 * r, 90, -90);
        GdipAddPathArc(p, x, y, 2 * r, 2 * r, 180, 90);
        GdipAddPathArc(p, x + w - 2 * r, y, 2 * r, 2 * r, 270, 90);
        GdipAddPathArc(p, x + w, y + h - 2 * r, 2 * r, 2 * r, 180, -90);
        GdipClosePathFigure(p);
        fill(g, p, argb, 0, 0);
        GdipDeletePath(p);
    }
    GdipDeleteGraphics(g);
}
