// Small images for the browser's native chrome: a tab's favicon (PNG, ICO,
// JPEG, GIF, ... from the guest, untrusted) decoded with WIC into a
// premultiplied 32-bit DIB of size x size, for AlphaBlend.
#define COBJMACROS
#include "CWinPlatform.h"
#include <wincodec.h>

HBITMAP bromure_decode_icon(const unsigned char *data, unsigned int len, int size) {
    if (!data || !len || len > (4u << 20) || size < 1 || size > 256) return NULL;
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    IWICImagingFactory *f = NULL;
    IWICStream *stream = NULL;
    IWICBitmapDecoder *dec = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICBitmapScaler *scaler = NULL;
    IWICFormatConverter *conv = NULL;
    HBITMAP bmp = NULL;
    void *bits = NULL;
    HRESULT hr = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, (void **)&f);
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateStream(f, &stream);
    if (SUCCEEDED(hr)) hr = IWICStream_InitializeFromMemory(stream, (BYTE *)data, len);
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateDecoderFromStream(f, (IStream *)stream, NULL, WICDecodeMetadataCacheOnDemand, &dec);
    // An .ico holds several sizes: the smallest at least `size` (else the
    // largest), as Edge picks, not the first (often 16 px, scaled up blurry).
    UINT frames = 1, best = 0, best_w = 0;
    if (SUCCEEDED(hr) && FAILED(IWICBitmapDecoder_GetFrameCount(dec, &frames))) frames = 1;
    for (UINT i = 0; SUCCEEDED(hr) && i < frames && i < 32; i++) {
        IWICBitmapFrameDecode *fr = NULL;
        UINT fw = 0, fh = 0;
        if (FAILED(IWICBitmapDecoder_GetFrame(dec, i, &fr))) continue;
        if (SUCCEEDED(IWICBitmapFrameDecode_GetSize(fr, &fw, &fh)) && fw) {
            int better = best_w == 0
                || (fw >= (UINT)size && (best_w < (UINT)size || fw < best_w))
                || (best_w < (UINT)size && fw > best_w);
            if (better) { best = i; best_w = fw; }
        }
        IWICBitmapFrameDecode_Release(fr);
    }
    if (SUCCEEDED(hr)) hr = IWICBitmapDecoder_GetFrame(dec, best, &frame);
    UINT w = 0, h = 0;
    if (SUCCEEDED(hr)) hr = IWICBitmapFrameDecode_GetSize(frame, &w, &h);
    if (SUCCEEDED(hr) && (!w || !h || w > 4096 || h > 4096)) hr = E_FAIL;
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateBitmapScaler(f, &scaler);
    if (SUCCEEDED(hr)) hr = IWICBitmapScaler_Initialize(scaler, (IWICBitmapSource *)frame, size, size, WICBitmapInterpolationModeFant);
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateFormatConverter(f, &conv);
    if (SUCCEEDED(hr))
        hr = IWICFormatConverter_Initialize(conv, (IWICBitmapSource *)scaler, &GUID_WICPixelFormat32bppPBGRA,
                                            WICBitmapDitherTypeNone, NULL, 0, WICBitmapPaletteTypeCustom);
    if (SUCCEEDED(hr)) {
        BITMAPINFO bi = {0};
        bi.bmiHeader.biSize = sizeof bi.bmiHeader;
        bi.bmiHeader.biWidth = size;
        bi.bmiHeader.biHeight = -size;
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        bmp = CreateDIBSection(NULL, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
        if (bmp && bits) {
            hr = IWICFormatConverter_CopyPixels(conv, NULL, size * 4, size * size * 4, (BYTE *)bits);
            if (FAILED(hr)) { DeleteObject(bmp); bmp = NULL; }
        }
    }
    if (conv) IWICFormatConverter_Release(conv);
    if (scaler) IWICBitmapScaler_Release(scaler);
    if (frame) IWICBitmapFrameDecode_Release(frame);
    if (dec) IWICBitmapDecoder_Release(dec);
    if (stream) IWICStream_Release(stream);
    if (f) IWICImagingFactory_Release(f);
    return bmp;
}
