// The host's camera for the guest's webcam (webcam.c, Media Foundation).
#ifndef BROMURE_WEBCAM_H
#define BROMURE_WEBCAM_H
#include <stdint.h>
#include <wchar.h>

typedef struct bromure_cam bromure_cam;
/// A YUYV frame (width * 2 * height bytes), on the capture thread.
typedef void (*bromure_cam_frame)(void *ctx, const uint8_t *yuyv, uint32_t size);

/// Whether there's a camera (or BROMURE_TEST_CAMERA=1's test pattern).
int bromure_cam_available(void);
/// Capture at width x height (scaled and converted to YUYV), until stopped.
/// `device`: a camera's symbolic link (bromure_cam_list); NULL: the first.
bromure_cam *bromure_cam_start(uint32_t width, uint32_t height, const wchar_t *device, bromure_cam_frame cb, void *ctx);
/// The cameras, as "name<TAB>symbolic link<LF>" lines; the characters written.
int bromure_cam_list(wchar_t *out, int cap);
void bromure_cam_stop(bromure_cam *cam);
/// The effects' overlay: premultiplied BGRA (a top-down DIB) the size of the
/// frames, blended into each; NULL removes it.
void bromure_cam_set_overlay(bromure_cam *cam, const uint8_t *bgra, uint32_t width, uint32_t height);
/// A filter run on each YUYV frame (in place) before the overlay: the face swap.
typedef void (*bromure_cam_filter)(void *ctx, uint8_t *yuyv, uint32_t width, uint32_t height);
void bromure_cam_set_filter(bromure_cam *cam, bromure_cam_filter filter, void *ctx);
#endif
