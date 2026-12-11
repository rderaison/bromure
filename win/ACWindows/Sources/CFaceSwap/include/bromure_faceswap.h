// The camera's face swap (faceswap.c): macOS's FaceSwapEngine over ONNX Runtime.
#ifndef BROMURE_FACESWAP_H
#define BROMURE_FACESWAP_H
#include <stddef.h>
#include <stdint.h>
#include <wchar.h>

typedef struct bromure_faceswap bromure_faceswap;
/// The engine: `models` has det_10g.onnx, w600k_r50.onnx and
/// inswapper_128.onnx; `image` (PNG/JPEG bytes) is the face put in. NULL
/// with the reason in `err` when it can't be made.
bromure_faceswap *bromure_faceswap_create(const wchar_t *models, const uint8_t *image, size_t image_len, char *err, int cap);
void bromure_faceswap_destroy(bromure_faceswap *f);
/// Swaps the frame's face (YUYV, in place); 1 when one was.
int bromure_faceswap_frame(bromure_faceswap *f, uint8_t *yuyv, uint32_t width, uint32_t height);
/// bromure_faceswap_frame as the camera's frame filter (ctx: the engine).
void bromure_faceswap_filter(void *ctx, uint8_t *yuyv, uint32_t width, uint32_t height);
#endif
