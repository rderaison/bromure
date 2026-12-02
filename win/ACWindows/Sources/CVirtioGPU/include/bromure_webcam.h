// The host's camera for the guest's webcam (webcam.c, Media Foundation).
#ifndef BROMURE_WEBCAM_H
#define BROMURE_WEBCAM_H
#include <stdint.h>

typedef struct bromure_cam bromure_cam;
/// A YUYV frame (width * 2 * height bytes), on the capture thread.
typedef void (*bromure_cam_frame)(void *ctx, const uint8_t *yuyv, uint32_t size);

/// Whether there's a camera (or BROMURE_TEST_CAMERA=1's test pattern).
int bromure_cam_available(void);
/// Capture at width x height (scaled and converted to YUYV), until stopped.
bromure_cam *bromure_cam_start(uint32_t width, uint32_t height, bromure_cam_frame cb, void *ctx);
void bromure_cam_stop(bromure_cam *cam);
/// The effects' overlay: premultiplied BGRA (a top-down DIB) the size of the
/// frames, blended into each; NULL removes it.
void bromure_cam_set_overlay(bromure_cam *cam, const uint8_t *bgra, uint32_t width, uint32_t height);
#endif
