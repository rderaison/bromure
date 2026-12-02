// Pictures and certificates the settings import (macOS: NSImage, Security).
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wincodec.h>
#include <wincrypt.h>
#include <stdlib.h>
#include <string.h>
#include "bromure_webview.h"

void bromure_free(void *p) { free(p); }

int bromure_image_png(const wchar_t *path, unsigned max_h, unsigned max_dim, unsigned char **out, unsigned *out_len,
                      unsigned *out_w, unsigned *out_h) {
    IWICImagingFactory *fac = NULL;
    IWICBitmapDecoder *dec = NULL;
    IWICBitmapFrameDecode *fr = NULL;
    IWICBitmapScaler *sc = NULL;
    IWICFormatConverter *cv = NULL;
    IWICBitmapEncoder *enc = NULL;
    IWICBitmapFrameEncode *fe = NULL;
    IStream *stream = NULL;
    int rc = 1;
    UINT w = 0, h = 0;
    *out = NULL;
    *out_len = 0;
    HRESULT co = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, (void **)&fac)) ||
        FAILED(IWICImagingFactory_CreateDecoderFromFilename(fac, path, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &dec)) ||
        FAILED(IWICBitmapDecoder_GetFrame(dec, 0, &fr)) || FAILED(IWICBitmapFrameDecode_GetSize(fr, &w, &h)) || !w || !h)
        goto done;
    if (max_dim && (w > max_dim || h > max_dim)) {
        rc = 2;
        *out_w = w;
        *out_h = h;
        goto done;
    }
    UINT nw = w, nh = h;
    if (max_h && h > max_h) {
        nh = max_h;
        nw = (UINT)((double)w * max_h / h + 0.5);
        if (!nw) nw = 1;
    }
    if (FAILED(IWICImagingFactory_CreateBitmapScaler(fac, &sc)) ||
        FAILED(IWICBitmapScaler_Initialize(sc, (IWICBitmapSource *)fr, nw, nh, WICBitmapInterpolationModeHighQualityCubic)) ||
        FAILED(IWICImagingFactory_CreateFormatConverter(fac, &cv)) ||
        FAILED(IWICFormatConverter_Initialize(cv, (IWICBitmapSource *)sc, &GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone,
                                              NULL, 0, WICBitmapPaletteTypeCustom)) ||
        FAILED(CreateStreamOnHGlobal(NULL, TRUE, &stream)) ||
        FAILED(IWICImagingFactory_CreateEncoder(fac, &GUID_ContainerFormatPng, NULL, &enc)) ||
        FAILED(IWICBitmapEncoder_Initialize(enc, stream, WICBitmapEncoderNoCache)) ||
        FAILED(IWICBitmapEncoder_CreateNewFrame(enc, &fe, NULL)) || FAILED(IWICBitmapFrameEncode_Initialize(fe, NULL)) ||
        FAILED(IWICBitmapFrameEncode_SetSize(fe, nw, nh)))
        goto done;
    WICPixelFormatGUID fmt = GUID_WICPixelFormat32bppBGRA;
    if (FAILED(IWICBitmapFrameEncode_SetPixelFormat(fe, &fmt)) ||
        FAILED(IWICBitmapFrameEncode_WriteSource(fe, (IWICBitmapSource *)cv, NULL)) || FAILED(IWICBitmapFrameEncode_Commit(fe)) ||
        FAILED(IWICBitmapEncoder_Commit(enc)))
        goto done;
    HGLOBAL g = NULL;
    if (FAILED(GetHGlobalFromStream(stream, &g))) goto done;
    STATSTG stat;
    if (FAILED(IStream_Stat(stream, &stat, STATFLAG_NONAME))) goto done;
    unsigned n = (unsigned)stat.cbSize.QuadPart;
    void *src = GlobalLock(g);
    if (!src) goto done;
    *out = malloc(n);
    if (*out) {
        memcpy(*out, src, n);
        *out_len = n;
        *out_w = nw;
        *out_h = nh;
        rc = 0;
    }
    GlobalUnlock(g);
done:
    if (fe) IWICBitmapFrameEncode_Release(fe);
    if (enc) IWICBitmapEncoder_Release(enc);
    if (stream) IStream_Release(stream);
    if (cv) IWICFormatConverter_Release(cv);
    if (sc) IWICBitmapScaler_Release(sc);
    if (fr) IWICBitmapFrameDecode_Release(fr);
    if (dec) IWICBitmapDecoder_Release(dec);
    if (fac) IWICImagingFactory_Release(fac);
    if (SUCCEEDED(co)) CoUninitialize();
    return rc;
}

int bromure_cert_subject(const unsigned char *der, unsigned len, wchar_t *out, unsigned cap) {
    PCCERT_CONTEXT c = CertCreateCertificateContext(X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, der, len);
    if (!c) return 0;
    DWORD n = CertGetNameStringW(c, CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, NULL, out, cap);
    CertFreeCertificateContext(c);
    return n > 1;
}
