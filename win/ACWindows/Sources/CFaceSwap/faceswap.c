// The camera's face swap on Windows: macOS's FaceSwapEngine (InsightFace's
// models, FaceFusion's pipeline) in C over ONNX Runtime's C API. macOS finds
// the five landmarks with Apple's Vision; here InsightFace's own detector
// does (SCRFD, det_10g.onnx, from the same buffalo_l set as the ArcFace
// model). Per frame: detect, align to inswapper's 128 template, swap with
// the source face's latent (ArcFace embedding x the model's 'buff2fs'),
// match the colours, feather, paste back.
#include <windows.h>
#include <wincodec.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "bromure_faceswap.h"

#if __has_include(<onnxruntime_c_api.h>)
#include <onnxruntime_c_api.h>
#define HAVE_ORT 1
#else
#define HAVE_ORT 0
#endif

#if HAVE_ORT

struct bromure_faceswap {
    HMODULE dll;
    const OrtApi *ort;
    OrtEnv *env;
    OrtSession *det, *arc, *swap;
    OrtMemoryInfo *mem;
    float latent[512];
    int neg1to1;      // inswapper's range, from its first output (macOS does the same)
    int frames;
    uint8_t *rgb;     // the frame as RGB
    uint32_t w, h;
};

// Templates (macOS's): ArcFace's 112 px, inswapper's 128 px (x + 8).
static const float ARC[10] = {38.2946f, 51.6963f, 73.5318f, 51.5014f, 56.0252f, 71.7366f, 41.5493f, 92.3655f, 70.7299f, 92.2041f};
static const float SWP[10] = {46.2946f, 51.6963f, 81.5318f, 51.5014f, 64.0252f, 71.7366f, 49.5493f, 92.3655f, 78.7299f, 92.2041f};

static int failed(bromure_faceswap *f, OrtStatus *st, char *err, int cap, const char *what) {
    if (!st) return 0;
    if (err && cap) snprintf(err, cap, "%s: %s", what, f->ort->GetErrorMessage(st));
    f->ort->ReleaseStatus(st);
    return 1;
}

static OrtSession *open_model(bromure_faceswap *f, const wchar_t *dir, const wchar_t *name, char *err, int cap) {
    wchar_t path[MAX_PATH];
    swprintf(path, MAX_PATH, L"%ls\\%ls", dir, name);
    OrtSessionOptions *o = NULL;
    OrtSession *s = NULL;
    if (failed(f, f->ort->CreateSessionOptions(&o), err, cap, "session options")) return NULL;
    f->ort->SetIntraOpNumThreads(o, 4);
    f->ort->SetSessionGraphOptimizationLevel(o, ORT_ENABLE_ALL);
    OrtStatus *st = f->ort->CreateSession(f->env, path, o, &s);
    f->ort->ReleaseSessionOptions(o);
    if (st) { char what[128]; snprintf(what, sizeof what, "model %ls", name); failed(f, st, err, cap, what); return NULL; }
    return s;
}

// One input, one or more outputs: run, outputs copied into `outs` (sizes).
static int run(bromure_faceswap *f, OrtSession *s, const char **in_names, float **ins, const int64_t **shapes,
               const size_t *ranks, int nin, float **outs, size_t *out_counts, int nout) {
    OrtValue *iv[4] = {0}, *ov[16] = {0};
    char *onames[16] = {0};
    OrtAllocator *alloc = NULL;
    int ok = 0;
    if (f->ort->GetAllocatorWithDefaultOptions(&alloc)) return 0;
    for (int i = 0; i < nin; i++) {
        size_t n = 1;
        for (size_t k = 0; k < ranks[i]; k++) n *= (size_t)shapes[i][k];
        OrtStatus *st = f->ort->CreateTensorWithDataAsOrtValue(f->mem, ins[i], n * sizeof(float), shapes[i], ranks[i],
                                                                ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &iv[i]);
        if (st) { f->ort->ReleaseStatus(st); goto done; }
    }
    for (int i = 0; i < nout; i++) {
        OrtStatus *st = f->ort->SessionGetOutputName(s, (size_t)i, alloc, &onames[i]);
        if (st) { f->ort->ReleaseStatus(st); goto done; }
    }
    {
        OrtStatus *st = f->ort->Run(s, NULL, in_names, (const OrtValue *const *)iv, (size_t)nin,
                                    (const char *const *)onames, (size_t)nout, ov);
        if (st) { f->ort->ReleaseStatus(st); goto done; }
    }
    for (int i = 0; i < nout; i++) {
        float *d = NULL;
        OrtTensorTypeAndShapeInfo *info = NULL;
        size_t n = 0;
        if (f->ort->GetTensorMutableData(ov[i], (void **)&d)) goto done;
        if (f->ort->GetTensorTypeAndShape(ov[i], &info)) goto done;
        f->ort->GetTensorShapeElementCount(info, &n);
        f->ort->ReleaseTensorTypeAndShapeInfo(info);
        outs[i] = malloc(n * sizeof(float));
        if (!outs[i]) goto done;
        memcpy(outs[i], d, n * sizeof(float));
        out_counts[i] = n;
    }
    ok = 1;
done:
    for (int i = 0; i < nin; i++) if (iv[i]) f->ort->ReleaseValue(iv[i]);
    for (int i = 0; i < nout; i++) {
        if (ov[i]) f->ort->ReleaseValue(ov[i]);
        if (onames[i]) alloc->Free(alloc, onames[i]);
    }
    return ok;
}

static void input_name(bromure_faceswap *f, OrtSession *s, size_t i, char *buf, size_t cap) {
    OrtAllocator *alloc = NULL;
    char *n = NULL;
    buf[0] = 0;
    if (f->ort->GetAllocatorWithDefaultOptions(&alloc) || f->ort->SessionGetInputName(s, i, alloc, &n)) return;
    snprintf(buf, cap, "%s", n);
    alloc->Free(alloc, n);
}

// ---- Geometry ----

// The similarity transform (scale, rotation, translation) taking src's 5
// points to dst's: M = [a -b tx; b a ty] (least squares, as Umeyama's).
static void similarity(const float *src, const float *dst, float M[6]) {
    float sx = 0, sy = 0, dx = 0, dy = 0;
    for (int i = 0; i < 5; i++) { sx += src[2 * i]; sy += src[2 * i + 1]; dx += dst[2 * i]; dy += dst[2 * i + 1]; }
    sx /= 5; sy /= 5; dx /= 5; dy /= 5;
    float num_a = 0, num_b = 0, den = 0;
    for (int i = 0; i < 5; i++) {
        float px = src[2 * i] - sx, py = src[2 * i + 1] - sy, qx = dst[2 * i] - dx, qy = dst[2 * i + 1] - dy;
        num_a += px * qx + py * qy;
        num_b += px * qy - py * qx;
        den += px * px + py * py;
    }
    float a = den > 0 ? num_a / den : 1, b = den > 0 ? num_b / den : 0;
    M[0] = a; M[1] = -b; M[2] = dx - (a * sx - b * sy);
    M[3] = b; M[4] = a;  M[5] = dy - (b * sx + a * sy);
}

static void invert(const float M[6], float I[6]) {
    float det = M[0] * M[4] - M[1] * M[3];
    if (det == 0) det = 1e-9f;
    I[0] = M[4] / det; I[1] = -M[1] / det; I[3] = -M[3] / det; I[4] = M[0] / det;
    I[2] = -(I[0] * M[2] + I[1] * M[5]);
    I[5] = -(I[3] * M[2] + I[4] * M[5]);
}

static void sample(const uint8_t *rgb, uint32_t w, uint32_t h, float x, float y, float out[3]) {
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x > w - 1.001f) x = w - 1.001f;
    if (y > h - 1.001f) y = h - 1.001f;
    int x0 = (int)x, y0 = (int)y;
    float fx = x - x0, fy = y - y0;
    const uint8_t *p = rgb + ((size_t)y0 * w + x0) * 3;
    for (int c = 0; c < 3; c++) {
        float a = p[c] * (1 - fx) + p[3 + c] * fx;
        float b = p[w * 3 + c] * (1 - fx) + p[w * 3 + 3 + c] * fx;
        out[c] = a * (1 - fy) + b * fy;
    }
}

// The size x size crop M maps the frame onto, as RGB bytes.
static void warp(const uint8_t *rgb, uint32_t w, uint32_t h, const float M[6], int size, uint8_t *out) {
    float I[6];
    invert(M, I);
    for (int v = 0; v < size; v++)
        for (int u = 0; u < size; u++) {
            float x = I[0] * u + I[1] * v + I[2], y = I[3] * u + I[4] * v + I[5], px[3];
            sample(rgb, w, h, x, y, px);
            for (int c = 0; c < 3; c++) out[(v * size + u) * 3 + c] = (uint8_t)(px[c] + 0.5f);
        }
}

// ---- Models ----

// SCRFD (det_10g): the best face's 5 landmarks in frame pixels; 0 if none.
static int detect(bromure_faceswap *f, const uint8_t *rgb, uint32_t w, uint32_t h, float kps[10]) {
    enum { S = 640 };
    float scale = (float)S / (w > h ? w : h);
    float *in = calloc((size_t)3 * S * S, sizeof(float));
    if (!in) return 0;
    // Letterboxed at the top left (insightface's), (x - 127.5) / 128, RGB planes.
    int sw = (int)(w * scale), sh = (int)(h * scale);
    for (int y = 0; y < sh; y++)
        for (int x = 0; x < sw; x++) {
            float px[3];
            sample(rgb, w, h, (x + 0.5f) / scale - 0.5f, (y + 0.5f) / scale - 0.5f, px);
            for (int c = 0; c < 3; c++) in[(size_t)c * S * S + (size_t)y * S + x] = (px[c] - 127.5f) / 128.0f;
        }
    for (int y = 0; y < S; y++)
        for (int x = 0; x < S; x++)
            if (y >= sh || x >= sw) for (int c = 0; c < 3; c++) in[(size_t)c * S * S + (size_t)y * S + x] = -127.5f / 128.0f;
    char name[64];
    input_name(f, f->det, 0, name, sizeof name);
    const char *names[] = {name};
    float *ins[] = {in};
    int64_t shape[] = {1, 3, S, S};
    const int64_t *shapes[] = {shape};
    size_t ranks[] = {4};
    float *outs[9] = {0};
    size_t counts[9] = {0};
    int found = 0;
    if (run(f, f->det, names, ins, shapes, ranks, 1, outs, counts, 9)) {
        // Outputs: scores, boxes, landmarks for strides 8, 16, 32; 2 anchors a cell.
        static const int strides[3] = {8, 16, 32};
        float best = 0.5f;
        for (int k = 0; k < 3; k++) {
            int st = strides[k], fw = S / st, cells = fw * fw * 2;
            if ((int)counts[k] < cells || (int)counts[6 + k] < cells * 10) continue;
            for (int i = 0; i < cells; i++) {
                float sc = outs[k][i];
                if (sc <= best) continue;
                int cell = i / 2;
                float cx = (float)((cell % fw) * st), cy = (float)((cell / fw) * st);
                const float *kp = outs[6 + k] + (size_t)i * 10;
                for (int j = 0; j < 5; j++) {
                    kps[2 * j] = (cx + kp[2 * j] * st) / scale;
                    kps[2 * j + 1] = (cy + kp[2 * j + 1] * st) / scale;
                }
                best = sc;
                found = 1;
            }
        }
    }
    for (int i = 0; i < 9; i++) free(outs[i]);
    free(in);
    return found;
}

// ArcFace (w600k_r50): the L2-normalised 512-d embedding of a 112 crop.
static int embed(bromure_faceswap *f, const uint8_t *crop112, float emb[512]) {
    float *in = malloc((size_t)3 * 112 * 112 * sizeof(float));
    if (!in) return 0;
    for (int i = 0; i < 112 * 112; i++)
        for (int c = 0; c < 3; c++) in[(size_t)c * 112 * 112 + i] = (crop112[i * 3 + c] - 127.5f) / 127.5f;
    char name[64];
    input_name(f, f->arc, 0, name, sizeof name);
    const char *names[] = {name};
    float *ins[] = {in};
    int64_t shape[] = {1, 3, 112, 112};
    const int64_t *shapes[] = {shape};
    size_t ranks[] = {4};
    float *out = NULL;
    size_t n = 0;
    int ok = run(f, f->arc, names, ins, shapes, ranks, 1, &out, &n, 1) && n == 512;
    if (ok) {
        double norm = 0;
        for (int i = 0; i < 512; i++) norm += out[i] * out[i];
        norm = sqrt(norm);
        for (int i = 0; i < 512; i++) emb[i] = (float)(out[i] / (norm > 0 ? norm : 1));
    }
    free(out);
    free(in);
    return ok;
}

// ---- 'buff2fs' (the emap), read from the model file's protobuf: an
// initializer no node uses, so ONNX Runtime drops it (macOS reads it the
// same way: ModelProto.graph(7) -> GraphProto.initializer(5) -> TensorProto).

static int varint(const uint8_t *p, size_t end, size_t *o, uint64_t *v) {
    *v = 0;
    for (int s = 0; s < 64 && *o < end; s += 7) {
        uint8_t b = p[(*o)++];
        *v |= (uint64_t)(b & 0x7f) << s;
        if (!(b & 0x80)) return 1;
    }
    return 0;
}

static int skip(const uint8_t *p, size_t end, size_t *o, int wt) {
    uint64_t v;
    switch (wt) {
    case 0: return varint(p, end, o, &v);
    case 1: *o += 8; return *o <= end;
    case 2: if (!varint(p, end, o, &v) || v > end - *o) return 0; *o += v; return 1;
    case 5: *o += 4; return *o <= end;
    default: return 0;
    }
}

static float *emap_from(const uint8_t *p, size_t size, size_t *count) {
    static const uint8_t needle[] = {0x42, 0x07, 'b', 'u', 'f', 'f', '2', 'f', 's'};  // name (field 8) = "buff2fs"
    size_t at = (size_t)-1;
    for (size_t i = 0; i + sizeof needle <= size; i++)
        if (p[i] == needle[0] && !memcmp(p + i, needle, sizeof needle)) { at = i; break; }
    if (at == (size_t)-1) return NULL;
    size_t o = 0;
    uint64_t tag, len;
    while (o < size && varint(p, size, &o, &tag)) {
        int field = (int)(tag >> 3), wt = (int)(tag & 7);
        if (field == 7 && wt == 2) {
            if (!varint(p, size, &o, &len) || len > size - o) return NULL;
            size_t g = o, gend = o + len;
            while (g < gend && varint(p, gend, &g, &tag)) {
                int gf = (int)(tag >> 3), gw = (int)(tag & 7);
                if (gf == 5 && gw == 2) {
                    if (!varint(p, gend, &g, &len) || len > gend - g) return NULL;
                    size_t t = g, tend = g + len;
                    g = tend;
                    if (at < t || at >= tend) continue;
                    // The TensorProto: float_data (4, packed) or raw_data (13).
                    while (t < tend && varint(p, tend, &t, &tag)) {
                        int tf = (int)(tag >> 3), tw = (int)(tag & 7);
                        if ((tf == 4 || tf == 13) && tw == 2) {
                            if (!varint(p, tend, &t, &len) || len > tend - t || len % 4) return NULL;
                            float *out = malloc(len);
                            if (!out) return NULL;
                            memcpy(out, p + t, len);
                            *count = len / 4;
                            return out;
                        }
                        if (!skip(p, tend, &t, tw)) return NULL;
                    }
                    return NULL;
                }
                if (!skip(p, gend, &g, gw)) return NULL;
            }
            return NULL;
        }
        if (!skip(p, size, &o, wt)) return NULL;
    }
    return NULL;
}

static float *read_emap(const wchar_t *path, size_t *count) {
    HANDLE fh = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (fh == INVALID_HANDLE_VALUE) return NULL;
    LARGE_INTEGER sz;
    GetFileSizeEx(fh, &sz);
    HANDLE map = CreateFileMappingW(fh, NULL, PAGE_READONLY, 0, 0, NULL);
    const uint8_t *p = map ? MapViewOfFile(map, FILE_MAP_READ, 0, 0, 0) : NULL;
    float *out = p ? emap_from(p, (size_t)sz.QuadPart, count) : NULL;
    if (p) UnmapViewOfFile(p);
    if (map) CloseHandle(map);
    CloseHandle(fh);
    return out;
}

// ---- The source face (an image, decoded by WIC) ----

static uint8_t *decode_rgb(const uint8_t *data, size_t len, uint32_t *w, uint32_t *h) {
    IWICImagingFactory *fac = NULL;
    IWICStream *st = NULL;
    IWICBitmapDecoder *dec = NULL;
    IWICBitmapFrameDecode *fr = NULL;
    IWICFormatConverter *cv = NULL;
    uint8_t *bgra = NULL, *rgb = NULL;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, (void **)&fac))) goto done;
    if (FAILED(fac->lpVtbl->CreateStream(fac, &st)) || FAILED(st->lpVtbl->InitializeFromMemory(st, (BYTE *)data, (DWORD)len))) goto done;
    if (FAILED(fac->lpVtbl->CreateDecoderFromStream(fac, (IStream *)st, NULL, WICDecodeMetadataCacheOnDemand, &dec))) goto done;
    if (FAILED(dec->lpVtbl->GetFrame(dec, 0, &fr)) || FAILED(fac->lpVtbl->CreateFormatConverter(fac, &cv))) goto done;
    if (FAILED(cv->lpVtbl->Initialize(cv, (IWICBitmapSource *)fr, &GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, NULL, 0,
                                      WICBitmapPaletteTypeCustom))) goto done;
    UINT iw, ih;
    cv->lpVtbl->GetSize(cv, &iw, &ih);
    if (!iw || !ih || iw > 8192 || ih > 8192) goto done;
    bgra = malloc((size_t)iw * ih * 4);
    rgb = malloc((size_t)iw * ih * 3);
    if (!bgra || !rgb || FAILED(cv->lpVtbl->CopyPixels(cv, NULL, iw * 4, iw * ih * 4, bgra))) { free(rgb); rgb = NULL; goto done; }
    for (size_t i = 0; i < (size_t)iw * ih; i++) { rgb[i * 3] = bgra[i * 4 + 2]; rgb[i * 3 + 1] = bgra[i * 4 + 1]; rgb[i * 3 + 2] = bgra[i * 4]; }
    *w = iw; *h = ih;
done:
    free(bgra);
    if (cv) cv->lpVtbl->Release(cv);
    if (fr) fr->lpVtbl->Release(fr);
    if (dec) dec->lpVtbl->Release(dec);
    if (st) st->lpVtbl->Release(st);
    if (fac) fac->lpVtbl->Release(fac);
    return rgb;
}

bromure_faceswap *bromure_faceswap_create(const wchar_t *models, const uint8_t *image, size_t image_len, char *err, int cap) {
    if (err && cap) err[0] = 0;
    wchar_t dll[MAX_PATH], *slash;
    GetModuleFileNameW(NULL, dll, MAX_PATH);
    if ((slash = wcsrchr(dll, L'\\'))) wcscpy(slash + 1, L"onnxruntime.dll");
    HMODULE m = LoadLibraryExW(dll, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    if (!m) { if (err) snprintf(err, cap, "no ONNX Runtime (onnxruntime.dll beside the program)"); return NULL; }
    const OrtApiBase *(ORT_API_CALL * get)(void) = (void *)GetProcAddress(m, "OrtGetApiBase");
    const OrtApi *api = get ? get()->GetApi(ORT_API_VERSION) : NULL;
    if (!api) { if (err) snprintf(err, cap, "ONNX Runtime is too old for this program"); FreeLibrary(m); return NULL; }
    bromure_faceswap *f = calloc(1, sizeof *f);
    f->dll = m;
    f->ort = api;
    if (failed(f, api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "bromure-faceswap", &f->env), err, cap, "env") ||
        failed(f, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &f->mem), err, cap, "memory")) goto fail;
    if (!(f->det = open_model(f, models, L"det_10g.onnx", err, cap)) ||
        !(f->arc = open_model(f, models, L"w600k_r50.onnx", err, cap)) ||
        !(f->swap = open_model(f, models, L"inswapper_128.onnx", err, cap))) goto fail;
    // The source face: its landmarks, its 112 crop, its embedding.
    uint32_t iw = 0, ih = 0;
    uint8_t *rgb = decode_rgb(image, image_len, &iw, &ih);
    if (!rgb) { if (err) snprintf(err, cap, "the face image couldn't be read"); goto fail; }
    float kps[10], M[6], emb[512];
    uint8_t crop[112 * 112 * 3];
    int ok = detect(f, rgb, iw, ih, kps);
    if (ok) { similarity(kps, ARC, M); warp(rgb, iw, ih, M, 112, crop); ok = embed(f, crop, emb); }
    free(rgb);
    if (!ok) { if (err) snprintf(err, cap, "no face found in the face image"); goto fail; }
    // latent = normalize(embedding x emap)
    wchar_t sp[MAX_PATH];
    swprintf(sp, MAX_PATH, L"%ls\\inswapper_128.onnx", models);
    size_t n = 0;
    float *emap = read_emap(sp, &n);
    if (!emap || n % 512) { free(emap); if (err) snprintf(err, cap, "inswapper's emap (buff2fs) wasn't found"); goto fail; }
    size_t cols = n / 512;
    if (cols != 512) { free(emap); if (err) snprintf(err, cap, "unexpected emap size"); goto fail; }
    double norm = 0;
    for (size_t j = 0; j < cols; j++) {
        double s = 0;
        for (size_t i = 0; i < 512; i++) s += emb[i] * emap[i * cols + j];
        f->latent[j] = (float)s;
        norm += s * s;
    }
    norm = sqrt(norm);
    for (size_t j = 0; j < cols; j++) f->latent[j] = (float)(f->latent[j] / (norm > 0 ? norm : 1));
    free(emap);
    return f;
fail:
    bromure_faceswap_destroy(f);
    return NULL;
}

void bromure_faceswap_destroy(bromure_faceswap *f) {
    if (!f) return;
    if (f->ort) {
        if (f->det) f->ort->ReleaseSession(f->det);
        if (f->arc) f->ort->ReleaseSession(f->arc);
        if (f->swap) f->ort->ReleaseSession(f->swap);
        if (f->mem) f->ort->ReleaseMemoryInfo(f->mem);
        if (f->env) f->ort->ReleaseEnv(f->env);
    }
    free(f->rgb);
    if (f->dll) FreeLibrary(f->dll);
    free(f);
}

// ---- Per frame (YUYV, BT.601 limited range) ----

static uint8_t clamp8(float v) { return v < 0 ? 0 : v > 255 ? 255 : (uint8_t)(v + 0.5f); }

static void yuyv_to_rgb(const uint8_t *in, uint8_t *out, uint32_t w, uint32_t h) {
    for (size_t i = 0; i < (size_t)w * h; i += 2) {
        float y0 = in[i * 2] - 16.f, u = in[i * 2 + 1] - 128.f, y1 = in[i * 2 + 2] - 16.f, v = in[i * 2 + 3] - 128.f;
        for (int k = 0; k < 2; k++) {
            float y = (k ? y1 : y0) * 1.164f;
            out[(i + k) * 3] = clamp8(y + 1.596f * v);
            out[(i + k) * 3 + 1] = clamp8(y - 0.392f * u - 0.813f * v);
            out[(i + k) * 3 + 2] = clamp8(y + 2.017f * u);
        }
    }
}

int bromure_faceswap_frame(bromure_faceswap *f, uint8_t *yuyv, uint32_t w, uint32_t h) {
    if (!f || w < 128 || h < 128) return 0;
    if (f->w != w || f->h != h || !f->rgb) {
        free(f->rgb);
        f->rgb = malloc((size_t)w * h * 3);
        f->w = w; f->h = h;
        if (!f->rgb) return 0;
    }
    yuyv_to_rgb(yuyv, f->rgb, w, h);
    float kps[10], M[6], I[6];
    if (!detect(f, f->rgb, w, h, kps)) return 0;
    similarity(kps, SWP, M);
    uint8_t target[128 * 128 * 3];
    warp(f->rgb, w, h, M, 128, target);
    // inswapper: target (1x3x128x128) and source (1x512).
    float *tin = malloc((size_t)3 * 128 * 128 * sizeof(float));
    if (!tin) return 0;
    for (int i = 0; i < 128 * 128; i++)
        for (int c = 0; c < 3; c++)
            tin[(size_t)c * 128 * 128 + i] = f->neg1to1 ? target[i * 3 + c] / 127.5f - 1 : target[i * 3 + c] / 255.0f;
    char n0[64], n1[64];
    input_name(f, f->swap, 0, n0, sizeof n0);
    input_name(f, f->swap, 1, n1, sizeof n1);
    int target_first = strcmp(n0, "target") == 0 || strcmp(n1, "source") == 0;
    const char *names[] = {target_first ? n0 : n1, target_first ? n1 : n0};
    float *ins[] = {tin, f->latent};
    int64_t s0[] = {1, 3, 128, 128}, s1[] = {1, 512};
    const int64_t *shapes[] = {s0, s1};
    size_t ranks[] = {4, 2};
    float *out = NULL;
    size_t n = 0;
    int ok = run(f, f->swap, names, ins, shapes, ranks, 2, &out, &n, 1) && n == 3 * 128 * 128;
    free(tin);
    if (!ok) { free(out); return 0; }
    if (f->frames++ == 0) {  // its output's range decides the normalisation (as macOS)
        float mn = 1e9f;
        for (size_t i = 0; i < n; i++) if (out[i] < mn) mn = out[i];
        if (mn < -0.5f) f->neg1to1 = 1;
    }
    uint8_t swapped[128 * 128 * 3];
    for (int i = 0; i < 128 * 128; i++)
        for (int c = 0; c < 3; c++) {
            float v = out[(size_t)c * 128 * 128 + i];
            swapped[i * 3 + c] = clamp8(f->neg1to1 ? (v + 1) * 127.5f : v * 255.0f);
        }
    free(out);
    // Colour matched to the target's (mean and spread per channel, 60%).
    float tm[3] = {0}, sm[3] = {0}, ts[3] = {0}, ss[3] = {0};
    for (int i = 0; i < 128 * 128; i++) for (int c = 0; c < 3; c++) { tm[c] += target[i * 3 + c]; sm[c] += swapped[i * 3 + c]; }
    for (int c = 0; c < 3; c++) { tm[c] /= 128 * 128; sm[c] /= 128 * 128; }
    for (int i = 0; i < 128 * 128; i++)
        for (int c = 0; c < 3; c++) {
            float a = target[i * 3 + c] - tm[c], b = swapped[i * 3 + c] - sm[c];
            ts[c] += a * a; ss[c] += b * b;
        }
    for (int c = 0; c < 3; c++) { ts[c] = fmaxf(sqrtf(ts[c] / (128 * 128)), 1); ss[c] = fmaxf(sqrtf(ss[c] / (128 * 128)), 1); }
    for (int i = 0; i < 128 * 128; i++)
        for (int c = 0; c < 3; c++) {
            float o = swapped[i * 3 + c], corr = (o - sm[c]) * (ts[c] / ss[c]) + tm[c];
            swapped[i * 3 + c] = clamp8(o * 0.4f + corr * 0.6f);
        }
    // Pasted back through a soft ellipse (macOS's mask), where the crop lands.
    invert(M, I);
    float xs[4] = {I[2], I[0] * 128 + I[2], I[1] * 128 + I[2], I[0] * 128 + I[1] * 128 + I[2]};
    float ys[4] = {I[5], I[3] * 128 + I[5], I[4] * 128 + I[5], I[3] * 128 + I[4] * 128 + I[5]};
    int x0 = (int)fmaxf(0, fminf(fminf(xs[0], xs[1]), fminf(xs[2], xs[3]))) & ~1;
    int x1 = (int)fminf((float)w, fmaxf(fmaxf(xs[0], xs[1]), fmaxf(xs[2], xs[3])) + 2);
    int y0 = (int)fmaxf(0, fminf(fminf(ys[0], ys[1]), fminf(ys[2], ys[3])));
    int y1 = (int)fminf((float)h, fmaxf(fmaxf(ys[0], ys[1]), fmaxf(ys[2], ys[3])) + 1);
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x + 1 < x1; x += 2) {
            uint8_t *q = yuyv + ((size_t)y * w + x) * 2;
            float rgb2[2][3], al[2];
            int any = 0;
            for (int k = 0; k < 2; k++) {
                float u = M[0] * (x + k) + M[1] * y + M[2], v = M[3] * (x + k) + M[4] * y + M[5];
                float dx = (u - 64) / (128 * 0.35f), dy = (v - 64) / (128 * 0.40f), d = sqrtf(dx * dx + dy * dy);
                al[k] = d <= 0.55f ? 1 : d < 1.45f ? 0.5f + 0.5f * cosf((d - 0.55f) / 0.9f * 3.14159265f) : 0;
                if (u < 0 || v < 0 || u > 127 || v > 127) al[k] = 0;
                if (al[k] > 0) { sample(swapped, 128, 128, u, v, rgb2[k]); any = 1; }
            }
            if (!any) continue;
            const uint8_t *orig = f->rgb + ((size_t)y * w + x) * 3;
            float Y[2], U = 0, V = 0;
            for (int k = 0; k < 2; k++) {
                float r = orig[k * 3], g = orig[k * 3 + 1], b = orig[k * 3 + 2];
                if (al[k] > 0) { r += (rgb2[k][0] - r) * al[k]; g += (rgb2[k][1] - g) * al[k]; b += (rgb2[k][2] - b) * al[k]; }
                Y[k] = 0.257f * r + 0.504f * g + 0.098f * b + 16;
                U += -0.148f * r - 0.291f * g + 0.439f * b + 128;
                V += 0.439f * r - 0.368f * g - 0.071f * b + 128;
            }
            q[0] = clamp8(Y[0]); q[1] = clamp8(U / 2); q[2] = clamp8(Y[1]); q[3] = clamp8(V / 2);
        }
    }
    return 1;
}

void bromure_faceswap_filter(void *ctx, uint8_t *yuyv, uint32_t w, uint32_t h) {
    bromure_faceswap_frame((bromure_faceswap *)ctx, yuyv, w, h);
}

#else  // built without ONNX Runtime's headers (scripts/fetch-onnxruntime.py)

bromure_faceswap *bromure_faceswap_create(const wchar_t *models, const uint8_t *image, size_t image_len, char *err, int cap) {
    (void)models; (void)image; (void)image_len;
    if (err && cap) snprintf(err, cap, "this build has no face swap (built without ONNX Runtime)");
    return NULL;
}
void bromure_faceswap_destroy(bromure_faceswap *f) { (void)f; }
int bromure_faceswap_frame(bromure_faceswap *f, uint8_t *yuyv, uint32_t w, uint32_t h) { (void)f; (void)yuyv; (void)w; (void)h; return 0; }
void bromure_faceswap_filter(void *ctx, uint8_t *yuyv, uint32_t w, uint32_t h) { (void)ctx; (void)yuyv; (void)w; (void)h; }

#endif
