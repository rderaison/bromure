// virtio-gpu's command set: 2D resources, scanouts, the cursor, EDID; 3D
// commands go to vgpu_virgl.c. Every guest-supplied size and offset is
// checked before use.
#define WIN32_LEAN_AND_MEAN
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <windows.h>
#include <computecore.h>
#include <hypervdevicevirtualization.h>
#include <stdlib.h>
#include <string.h>

#include "vgpu_internal.h"
#include "virtio_gpu_proto.h"

enum { MAX_DIM = 16384, MAX_BACKING_ENTRIES = 16384 };
static const uint64_t kMaxResourceBytes = 512ull << 20;

// ---------------------------------------------------------------------------
// Resources
// ---------------------------------------------------------------------------

resource *vgpu_find_resource(bvgpu *g, uint32_t id)
{
    for (resource *r = g->resources[id % VGPU_RES_BUCKETS]; r; r = r->next)
        if (r->id == id) return r;
    return NULL;
}

static void free_resource(resource *r)
{
    free(r->pixels);
    free(r->backing);
    free(r);
}

static void unlink_resource(bvgpu *g, uint32_t id)
{
    resource **p = &g->resources[id % VGPU_RES_BUCKETS];
    while (*p) {
        if ((*p)->id == id) {
            resource *r = *p;
            *p = r->next;
            free_resource(r);
            return;
        }
        p = &(*p)->next;
    }
}

void vgpu_reset_resources(bvgpu *g)
{
    AcquireSRWLockExclusive(&g->res_lock);
    for (unsigned i = 0; i < VGPU_RES_BUCKETS; ++i) {
        resource *r = g->resources[i];
        while (r) { resource *n = r->next; free_resource(r); r = n; }
        g->resources[i] = NULL;
    }
    for (unsigned i = 0; i < BVGPU_MAX_SCANOUTS; ++i) {
        g->scanouts[i].resource_id = 0;
        memset(&g->scanouts[i].rect, 0, sizeof g->scanouts[i].rect);
    }
    ReleaseSRWLockExclusive(&g->res_lock);
}

// Byte `offset` of the resource's guest backing, `len` bytes (crossing entries).
static int backing_io(bvgpu *g, resource *r, uint64_t offset, uint8_t *buf, uint32_t len, int write)
{
    if (!r->nbacking || offset + len > r->backing_size) return 0;
    // Binary search for the entry holding `offset`.
    uint32_t lo = 0, hi = r->nbacking - 1;
    while (lo < hi) {
        uint32_t mid = (lo + hi + 1) / 2;
        if (r->backing[mid].start <= offset) lo = mid; else hi = mid - 1;
    }
    uint32_t done = 0;
    for (uint32_t i = lo; i < r->nbacking && done < len; ++i) {
        backing_entry *e = &r->backing[i];
        uint64_t within = offset + done - e->start;
        uint32_t n = (uint32_t)(e->length - within < (uint64_t)(len - done) ? e->length - within : len - done);
        int ok = write ? vgpu_write(g, e->addr + within, buf + done, n) : vgpu_read(g, e->addr + within, buf + done, n);
        if (!ok) return 0;
        done += n;
    }
    return done == len;
}

int vgpu_backing_read(bvgpu *g, resource *r, uint64_t offset, void *dst, uint32_t len)
{ return backing_io(g, r, offset, dst, len, 0); }
int vgpu_backing_write(bvgpu *g, resource *r, uint64_t offset, const void *src, uint32_t len)
{ return backing_io(g, r, offset, (uint8_t *)src, len, 1); }

// Whether the format's bytes are R,G,B in memory order (swapped for BGRA).
static int format_rgb_order(uint32_t f)
{
    return f == VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM || f == VIRTIO_GPU_FORMAT_X8B8G8R8_UNORM ||
           f == VIRTIO_GPU_FORMAT_A8B8G8R8_UNORM || f == VIRTIO_GPU_FORMAT_R8G8B8X8_UNORM;
}

static int format_supported(uint32_t f)
{
    switch (f) {
    case VIRTIO_GPU_FORMAT_B8G8R8A8_UNORM: case VIRTIO_GPU_FORMAT_B8G8R8X8_UNORM:
    case VIRTIO_GPU_FORMAT_A8R8G8B8_UNORM: case VIRTIO_GPU_FORMAT_X8R8G8B8_UNORM:
    case VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM: case VIRTIO_GPU_FORMAT_X8B8G8R8_UNORM:
    case VIRTIO_GPU_FORMAT_A8B8G8R8_UNORM: case VIRTIO_GPU_FORMAT_R8G8B8X8_UNORM:
        return 1;
    default:
        return 0;
    }
}

// ---------------------------------------------------------------------------
// Replies
// ---------------------------------------------------------------------------

static void reply_hdr(const struct virtio_gpu_ctrl_hdr *req, uint8_t *reply, uint32_t *reply_len, uint32_t type)
{
    struct virtio_gpu_ctrl_hdr *h = (struct virtio_gpu_ctrl_hdr *)reply;
    memset(h, 0, sizeof *h);
    h->type = type;
    if (req->flags & VIRTIO_GPU_FLAG_FENCE) {
        h->flags = VIRTIO_GPU_FLAG_FENCE | (req->flags & VIRTIO_GPU_FLAG_INFO_RING_IDX);
        h->fence_id = req->fence_id;
        h->ctx_id = req->ctx_id;
        h->ring_idx = req->ring_idx;
    }
    *reply_len = sizeof *h;
}

#define NEED(type) do { if (req_len < sizeof(type)) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return; } } while (0)

static void scanout_changed(bvgpu *g, uint32_t i, bvgpu_rect damage)
{
    if (g->cb.scanout_changed) g->cb.scanout_changed(g->cb.context, i, damage);
}

static void display_info(bvgpu *g, const struct virtio_gpu_ctrl_hdr *hdr, uint8_t *reply, uint32_t *reply_len)
{
    struct virtio_gpu_resp_display_info *r = (struct virtio_gpu_resp_display_info *)reply;
    memset(r, 0, sizeof *r);
    reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_DISPLAY_INFO);
    EnterCriticalSection(&g->display_lock);
    for (uint32_t i = 0; i < g->config.scanouts; ++i) {
        r->pmodes[i].r.width = g->displays[i].width;
        r->pmodes[i].r.height = g->displays[i].height;
        r->pmodes[i].enabled = g->displays[i].enabled;
    }
    LeaveCriticalSection(&g->display_lock);
    *reply_len = sizeof *r;
}

// A minimal EDID 1.4 block with the scanout's preferred mode as its first
// detailed timing (60 Hz, CVT-RB-like blanking).
static void edid(bvgpu *g, const struct virtio_gpu_ctrl_hdr *hdr, uint32_t scanout, uint8_t *reply, uint32_t *reply_len)
{
    struct virtio_gpu_resp_edid *r = (struct virtio_gpu_resp_edid *)reply;
    memset(r, 0, sizeof *r);
    reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_EDID);
    if (scanout >= g->config.scanouts) { r->hdr.type = VIRTIO_GPU_RESP_ERR_INVALID_SCANOUT_ID; return; }
    uint32_t w = g->displays[scanout].width, h = g->displays[scanout].height;
    uint8_t *e = r->edid;
    static const uint8_t head[8] = {0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0};
    memcpy(e, head, 8);
    e[8] = 0x0a; e[9] = 0x56;  // manufacturer "BRO"
    e[10] = 0x01; e[11] = 0x00;
    e[16] = 1; e[17] = 36;  // week, year (2026)
    e[18] = 1; e[19] = 4;   // EDID 1.4
    e[20] = 0xa5;           // digital, 8 bpc, DisplayPort
    e[21] = (uint8_t)(w / 40 > 255 ? 255 : w / 40);  // size in cm (approx. 100 dpi)
    e[22] = (uint8_t)(h / 40 > 255 ? 255 : h / 40);
    e[23] = 120;            // gamma 2.2
    e[24] = 0x06;           // preferred timing in DTD 1, sRGB
    for (int i = 38; i < 54; ++i) e[i] = 1;  // no standard timings
    // Detailed timing descriptor.
    uint32_t hb = 160, vb = (h / 30) + 10, hz = 60;
    uint32_t clock = (w + hb) * (h + vb) * hz / 10000;  // in 10 kHz
    uint8_t *d = e + 54;
    d[0] = (uint8_t)clock; d[1] = (uint8_t)(clock >> 8);
    d[2] = (uint8_t)w; d[3] = (uint8_t)hb; d[4] = (uint8_t)(((w >> 8) & 0xf) << 4 | ((hb >> 8) & 0xf));
    d[5] = (uint8_t)h; d[6] = (uint8_t)vb; d[7] = (uint8_t)(((h >> 8) & 0xf) << 4 | ((vb >> 8) & 0xf));
    d[8] = 48; d[9] = 32; d[10] = (3 << 4) | 5; d[11] = 0;
    d[12] = (uint8_t)(w / 4); d[13] = (uint8_t)(h / 4); d[14] = 0; d[17] = 0x1e;
    // Monitor name.
    uint8_t *n = e + 72;
    n[3] = 0xfc;
    memcpy(n + 5, "Bromure\n     ", 13);
    // Range limits and dummy descriptors.
    e[90 + 3] = 0x10;
    e[108 + 3] = 0x10;
    uint8_t sum = 0;
    for (int i = 0; i < 127; ++i) sum += e[i];
    e[127] = (uint8_t)(256 - sum);
    r->size = 128;
    *reply_len = sizeof *r;
}

static void create_2d(bvgpu *g, const struct virtio_gpu_resource_create_2d *c, const struct virtio_gpu_ctrl_hdr *hdr,
                      uint8_t *reply, uint32_t *reply_len)
{
    if (!c->resource_id || vgpu_find_resource(g, c->resource_id)) {
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); return;
    }
    if (!format_supported(c->format) || !c->width || !c->height || c->width > MAX_DIM || c->height > MAX_DIM ||
        (uint64_t)c->width * c->height * 4 > kMaxResourceBytes) {
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return;
    }
    resource *r = calloc(1, sizeof *r);
    if (r) {
        r->id = c->resource_id; r->format = c->format; r->width = c->width; r->height = c->height;
        r->stride = c->width * 4;
        r->pixels = calloc((size_t)r->stride, r->height);
    }
    if (!r || !r->pixels) {
        if (r) free(r);
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY); return;
    }
    AcquireSRWLockExclusive(&g->res_lock);
    r->next = g->resources[r->id % VGPU_RES_BUCKETS];
    g->resources[r->id % VGPU_RES_BUCKETS] = r;
    ReleaseSRWLockExclusive(&g->res_lock);
    reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
}

static void attach_backing(bvgpu *g, const uint8_t *req, uint32_t req_len, const struct virtio_gpu_ctrl_hdr *hdr,
                           uint8_t *reply, uint32_t *reply_len)
{
    const struct virtio_gpu_resource_attach_backing *a = (const void *)req;
    resource *r = vgpu_find_resource(g, a->resource_id);
    if (!r) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); return; }
    uint32_t n = a->nr_entries;
    if (!n || n > MAX_BACKING_ENTRIES || req_len < sizeof *a + (uint64_t)n * sizeof(struct virtio_gpu_mem_entry)) {
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return;
    }
    backing_entry *b = calloc(n, sizeof *b);
    if (!b) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY); return; }
    const struct virtio_gpu_mem_entry *e = (const void *)(req + sizeof *a);
    uint64_t total = 0;
    for (uint32_t i = 0; i < n; ++i) {
        b[i].addr = e[i].addr; b[i].length = e[i].length; b[i].start = total;
        total += e[i].length;
    }
    AcquireSRWLockExclusive(&g->res_lock);
    free(r->backing);
    r->backing = b; r->nbacking = n; r->backing_size = total;
    ReleaseSRWLockExclusive(&g->res_lock);
    reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
}

static void swap_rb(uint8_t *p, uint32_t pixels)
{
    for (uint32_t i = 0; i < pixels; ++i, p += 4) { uint8_t t = p[0]; p[0] = p[2]; p[2] = t; }
}

static void transfer_2d(bvgpu *g, const struct virtio_gpu_transfer_to_host_2d *t, const struct virtio_gpu_ctrl_hdr *hdr,
                        uint8_t *reply, uint32_t *reply_len)
{
    resource *r = vgpu_find_resource(g, t->resource_id);
    if (!r || !r->pixels) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); return; }
    const struct virtio_gpu_rect *rc = &t->r;
    if ((uint64_t)rc->x + rc->width > r->width || (uint64_t)rc->y + rc->height > r->height || !r->nbacking) {
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return;
    }
    int rgb = format_rgb_order(r->format);
    uint32_t row = rc->width * 4;
    int ok = 1;
    AcquireSRWLockExclusive(&g->res_lock);
    if (rc->x == 0 && rc->width == r->width) {
        // Whole rows: one contiguous range.
        uint8_t *dst = r->pixels + (size_t)rc->y * r->stride;
        ok = vgpu_backing_read(g, r, t->offset, dst, row * rc->height);
        if (ok && rgb) swap_rb(dst, rc->width * rc->height);
    } else {
        for (uint32_t y = 0; y < rc->height && ok; ++y) {
            uint8_t *dst = r->pixels + (size_t)(rc->y + y) * r->stride + (size_t)rc->x * 4;
            ok = vgpu_backing_read(g, r, t->offset + (uint64_t)y * r->stride, dst, row);
            if (ok && rgb) swap_rb(dst, rc->width);
        }
    }
    ReleaseSRWLockExclusive(&g->res_lock);
    g->stats.transfers++;
    g->stats.transfer_bytes += (uint64_t)row * rc->height;
    reply_hdr(hdr, reply, reply_len, ok ? VIRTIO_GPU_RESP_OK_NODATA : VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
}

static void set_scanout(bvgpu *g, const struct virtio_gpu_set_scanout *s, const struct virtio_gpu_ctrl_hdr *hdr,
                        uint8_t *reply, uint32_t *reply_len)
{
    if (s->scanout_id >= g->config.scanouts) {
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_SCANOUT_ID); return;
    }
    scanout *so = &g->scanouts[s->scanout_id];
    bvgpu_rect damage = {0, 0, 0, 0};
    if (s->resource_id == 0) {
        AcquireSRWLockExclusive(&g->res_lock);
        so->resource_id = 0;
        memset(&so->rect, 0, sizeof so->rect);
        ReleaseSRWLockExclusive(&g->res_lock);
    } else {
        resource *r = vgpu_find_resource(g, s->resource_id);
        if (!r) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); return; }
        if (!s->r.width || !s->r.height || (uint64_t)s->r.x + s->r.width > r->width ||
            (uint64_t)s->r.y + s->r.height > r->height) {
            reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER); return;
        }
        AcquireSRWLockExclusive(&g->res_lock);
        so->resource_id = s->resource_id;
        so->rect.x = s->r.x; so->rect.y = s->r.y; so->rect.width = s->r.width; so->rect.height = s->r.height;
        ReleaseSRWLockExclusive(&g->res_lock);
        damage.width = s->r.width;
        damage.height = s->r.height;
    }
    vgpu_log(g, "scanout %u: resource %u %ux%u+%u+%u", s->scanout_id, s->resource_id, s->r.width, s->r.height,
             s->r.x, s->r.y);
    scanout_changed(g, s->scanout_id, damage);
    reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
}

static void flush(bvgpu *g, const struct virtio_gpu_resource_flush *f, const struct virtio_gpu_ctrl_hdr *hdr,
                  uint8_t *reply, uint32_t *reply_len)
{
    resource *r = vgpu_find_resource(g, f->resource_id);
    if (!r) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); return; }
    g->stats.flushes++;
    for (uint32_t i = 0; i < g->config.scanouts; ++i) {
        scanout *so = &g->scanouts[i];
        if (so->resource_id != f->resource_id) continue;
        // The flushed rectangle within the scanout's crop, in scanout coordinates.
        uint64_t x0 = f->r.x > so->rect.x ? f->r.x : so->rect.x;
        uint64_t y0 = f->r.y > so->rect.y ? f->r.y : so->rect.y;
        uint64_t x1 = (uint64_t)f->r.x + f->r.width, y1 = (uint64_t)f->r.y + f->r.height;
        uint64_t sx1 = (uint64_t)so->rect.x + so->rect.width, sy1 = (uint64_t)so->rect.y + so->rect.height;
        if (x1 > sx1) x1 = sx1;
        if (y1 > sy1) y1 = sy1;
        if (x0 >= x1 || y0 >= y1) continue;
        bvgpu_rect d = {(uint32_t)(x0 - so->rect.x), (uint32_t)(y0 - so->rect.y), (uint32_t)(x1 - x0), (uint32_t)(y1 - y0)};
        scanout_changed(g, i, d);
    }
    reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
}

static void cursor(bvgpu *g, const struct virtio_gpu_update_cursor *c)
{
    if (!g->cb.cursor_changed || c->pos.scanout_id >= g->config.scanouts) return;
    if (c->hdr.type == VIRTIO_GPU_CMD_MOVE_CURSOR) {
        g->cb.cursor_changed(g->cb.context, c->pos.scanout_id, (int32_t)c->pos.x, (int32_t)c->pos.y, NULL, 0, 0);
        return;
    }
    static uint8_t image[64 * 64 * 4];
    const uint8_t *img = NULL;
    if (c->resource_id) {
        AcquireSRWLockShared(&g->res_lock);
        resource *r = vgpu_find_resource(g, c->resource_id);
        uint32_t cw = 0, ch = 0;
        const uint8_t *data = (r && r->is_3d) ? vgpu_virgl_cursor(g, c->resource_id, &cw, &ch) : NULL;
        if (data && cw && ch) {
            memset(image, 0, sizeof image);
            for (uint32_t y = 0; y < (ch < 64 ? ch : 64); ++y) memcpy(image + y * 256, data + (size_t)y * cw * 4, (cw < 64 ? cw : 64) * 4);
            img = image;
        } else if (r && r->pixels && r->width >= 1 && r->height >= 1) {
            memset(image, 0, sizeof image);
            uint32_t w = r->width < 64 ? r->width : 64, h = r->height < 64 ? r->height : 64;
            for (uint32_t y = 0; y < h; ++y) memcpy(image + y * 256, r->pixels + (size_t)y * r->stride, w * 4);
            img = image;
        }
        ReleaseSRWLockShared(&g->res_lock);
    }
    // An update with no image (resource 0) hides the cursor: an all-clear image.
    if (!img) { memset(image, 0, sizeof image); img = image; }
    g->cb.cursor_changed(g->cb.context, c->pos.scanout_id, (int32_t)c->pos.x, (int32_t)c->pos.y, img, c->hot_x, c->hot_y);
}

void vgpu_command(bvgpu *g, unsigned queue, const uint8_t *req, uint32_t req_len, uint8_t *reply, uint32_t *reply_len)
{
    g->stats.commands++;
    *reply_len = 0;
    if (req_len < sizeof(struct virtio_gpu_ctrl_hdr)) {
        g->stats.errors++;
        return;
    }
    const struct virtio_gpu_ctrl_hdr *hdr = (const void *)req;
    static int trace = -1;
    if (trace < 0) trace = getenv("BROMURE_VGPU_TRACE") != NULL;
    if (trace && queue == 0) {
        uint32_t res = req_len >= 28 ? *(const uint32_t *)(req + 24) : 0;
        vgpu_log(g, "cmd %#x ctx %u fence %d word6 %u len %u", hdr->type, hdr->ctx_id, (hdr->flags & 1) != 0, res, req_len);
    }
    if (queue == 1) {
        if (req_len >= sizeof(struct virtio_gpu_update_cursor)) cursor(g, (const void *)req);
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        return;
    }
    switch (hdr->type) {
    case VIRTIO_GPU_CMD_GET_DISPLAY_INFO:
        display_info(g, hdr, reply, reply_len);
        break;
    case VIRTIO_GPU_CMD_GET_EDID:
        NEED(struct virtio_gpu_cmd_get_edid);
        edid(g, hdr, ((const struct virtio_gpu_cmd_get_edid *)req)->scanout, reply, reply_len);
        break;
    case VIRTIO_GPU_CMD_RESOURCE_CREATE_2D:
        NEED(struct virtio_gpu_resource_create_2d);
        create_2d(g, (const void *)req, hdr, reply, reply_len);
        break;
    case VIRTIO_GPU_CMD_RESOURCE_UNREF: {
        NEED(struct virtio_gpu_resource_unref);
        uint32_t id = ((const struct virtio_gpu_resource_unref *)req)->resource_id;
        resource *r = vgpu_find_resource(g, id);
        if (!r) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); break; }
        // Under the lock: the presenter may be drawing its texture.
        AcquireSRWLockExclusive(&g->res_lock);
        for (uint32_t i = 0; i < BVGPU_MAX_SCANOUTS; ++i)
            if (g->scanouts[i].resource_id == id) g->scanouts[i].resource_id = 0;
        if (r->is_3d) vgpu_virgl_command(g, hdr->type, req, req_len, reply, reply_len);
        unlink_resource(g, id);
        ReleaseSRWLockExclusive(&g->res_lock);
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        break;
    }
    case VIRTIO_GPU_CMD_SET_SCANOUT:
        NEED(struct virtio_gpu_set_scanout);
        set_scanout(g, (const void *)req, hdr, reply, reply_len);
        break;
    case VIRTIO_GPU_CMD_RESOURCE_FLUSH:
        NEED(struct virtio_gpu_resource_flush);
        if (g->virgl) {
            // The renderer brings 3D scanouts' pixels up to date first.
            const struct virtio_gpu_resource_flush *f = (const void *)req;
            resource *r = vgpu_find_resource(g, f->resource_id);
            if (r && r->is_3d) vgpu_virgl_command(g, hdr->type, req, req_len, reply, reply_len);
        }
        flush(g, (const void *)req, hdr, reply, reply_len);
        break;
    case VIRTIO_GPU_CMD_TRANSFER_TO_HOST_2D:
        NEED(struct virtio_gpu_transfer_to_host_2d);
        transfer_2d(g, (const void *)req, hdr, reply, reply_len);
        break;
    case VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING:
        NEED(struct virtio_gpu_resource_attach_backing);
        attach_backing(g, req, req_len, hdr, reply, reply_len);
        if (g->virgl) {
            resource *r = vgpu_find_resource(g, ((const struct virtio_gpu_resource_attach_backing *)req)->resource_id);
            if (r && r->is_3d) { uint32_t n; vgpu_virgl_command(g, hdr->type, req, req_len, reply + 64, &n); }
        }
        break;
    case VIRTIO_GPU_CMD_RESOURCE_DETACH_BACKING: {
        NEED(struct virtio_gpu_resource_detach_backing);
        resource *r = vgpu_find_resource(g, ((const struct virtio_gpu_resource_detach_backing *)req)->resource_id);
        if (!r) { reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_INVALID_RESOURCE_ID); break; }
        if (r->is_3d) { uint32_t n; vgpu_virgl_command(g, hdr->type, req, req_len, reply + 64, &n); }
        AcquireSRWLockExclusive(&g->res_lock);
        free(r->backing);
        r->backing = NULL; r->nbacking = 0; r->backing_size = 0;
        ReleaseSRWLockExclusive(&g->res_lock);
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_OK_NODATA);
        break;
    }
    default:
        if (g->virgl && hdr->type >= VIRTIO_GPU_CMD_GET_CAPSET_INFO) {
            if (!vgpu_virgl_command(g, hdr->type, req, req_len, reply, reply_len)) return;
            if (*reply_len >= 4 && *(const uint32_t *)reply >= VIRTIO_GPU_RESP_ERR_UNSPEC)
                vgpu_log(g, "3D command %#x (ctx %u) failed: %#x", hdr->type, hdr->ctx_id, *(const uint32_t *)reply);
            break;
        }
        vgpu_log(g, "unsupported command %#x", hdr->type);
        g->stats.errors++;
        reply_hdr(hdr, reply, reply_len, VIRTIO_GPU_RESP_ERR_UNSPEC);
        break;
    }
}

int bvgpu_lock_scanout(bvgpu *g, uint32_t i, const uint8_t **pixels, uint32_t *width, uint32_t *height, uint32_t *stride)
{
    *pixels = NULL;
    *width = *height = *stride = 0;
    if (i >= BVGPU_MAX_SCANOUTS) return 0;
    AcquireSRWLockShared(&g->res_lock);
    scanout *so = &g->scanouts[i];
    resource *r = so->resource_id ? vgpu_find_resource(g, so->resource_id) : NULL;
    if (!r || !r->pixels) return 0;  // locked, nothing to show
    *pixels = r->pixels + (size_t)so->rect.y * r->stride + (size_t)so->rect.x * 4;
    *width = so->rect.width;
    *height = so->rect.height;
    *stride = r->stride;
    return 1;
}

void bvgpu_unlock_scanout(bvgpu *g, uint32_t i)
{
    (void)i;
    ReleaseSRWLockShared(&g->res_lock);
}
