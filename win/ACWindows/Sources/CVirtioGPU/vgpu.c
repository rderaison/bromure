// Bromure's virtio-gpu for Hyper-V guests (see bromure_vgpu.h).
//
// The transport is virtio 1.x over PCI ("modern" only): the capabilities
// in config space point into BAR0, which holds the common configuration,
// the ISR, the device configuration, the notification area and the MSI-X
// table. Every BAR access is intercepted (HDV calls ReadInterceptedMemory /
// WriteInterceptedMemory); a notification wakes the worker thread, which
// drains the virtqueues from guest memory (HdvReadGuestMemory) and answers
// through the used rings and MSI-X (HdvDeliverGuestInterrupt).
//
// The GPU is virtio-gpu's 2D command set: resources with guest backing,
// transfers into host copies, scanouts and flushes, the cursor queue. The
// 3D command set (VirGL) goes to the renderer (vgpu_virgl.c) when enabled.
#define WIN32_LEAN_AND_MEAN
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <windows.h>
#include <computecore.h>
#include <hypervdevicevirtualization.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bromure_vgpu.h"
#include "vgpu_internal.h"

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

#define BAR0_SIZE 0x8000u
#define COMMON_OFF 0x0000u
#define COMMON_LEN 0x0040u
#define ISR_OFF 0x1000u
#define DEVCFG_OFF 0x2000u
#define DEVCFG_LEN 0x0010u
#define NOTIFY_OFF 0x3000u
#define NOTIFY_MULT 4u
#define MSIX_TABLE_OFF 0x4000u
#define MSIX_PBA_OFF 0x5000u
#define NUM_QUEUES 2u
#define NUM_VECTORS 3u  // config + one per queue
#define QUEUE_MAX 256u

#define CAP_MSIX 0x40u
#define CAP_COMMON 0x4cu
#define CAP_NOTIFY 0x5cu
#define CAP_ISR 0x70u
#define CAP_DEVCFG 0x80u
#define CAP_PCICFG 0x90u

#define VIRTIO_F_VERSION_1 32
#define VIRTIO_GPU_F_VIRGL 0
#define VIRTIO_GPU_F_EDID 1

#define VIRTIO_MSI_NO_VECTOR 0xffffu

// {B70E7A3A-5C2B-4C1D-9A8E-2F6B1D0C4E10}: the emulator (class) id.
static const GUID kClassId = {0xb70e7a3a, 0x5c2b, 0x4c1d, {0x9a, 0x8e, 0x2f, 0x6b, 0x1d, 0x0c, 0x4e, 0x10}};
// {B70E7A3A-5C2B-4C1D-9A8E-2F6B1D0C4E11}: the device instance.
static const GUID kInstanceId = {0xb70e7a3a, 0x5c2b, 0x4c1d, {0x9a, 0x8e, 0x2f, 0x6b, 0x1d, 0x0c, 0x4e, 0x11}};

const char *bvgpu_flexible_iov_json(void)
{
    return "\"b70e7a3a-5c2b-4c1d-9a8e-2f6b1d0c4e11\":{\"EmulatorId\":\"b70e7a3a-5c2b-4c1d-9a8e-2f6b1d0c4e10\","
           "\"HostingModel\":\"External\"}";
}

// ---------------------------------------------------------------------------
// Logging
// ---------------------------------------------------------------------------

void vgpu_log(bvgpu *g, const char *fmt, ...)
{
    char line[512];
    va_list a;
    va_start(a, fmt);
    vsnprintf(line, sizeof line, fmt, a);
    va_end(a);
    if (g && g->cb.log) g->cb.log(g->cb.context, line);
    else fprintf(stderr, "[vgpu] %s\n", line);
}

// ---------------------------------------------------------------------------
// Guest memory
// ---------------------------------------------------------------------------

int vgpu_read(bvgpu *g, uint64_t gpa, void *dst, uint32_t len)
{
    if (!len) return 1;
    HRESULT hr = HdvReadGuestMemory(g->device, gpa, len, (BYTE *)dst);
    if (FAILED(hr)) {
        vgpu_log(g, "read guest %llx+%u failed: %08lx", (unsigned long long)gpa, len, hr);
        return 0;
    }
    return 1;
}

int vgpu_write(bvgpu *g, uint64_t gpa, const void *src, uint32_t len)
{
    if (!len) return 1;
    HRESULT hr = HdvWriteGuestMemory(g->device, gpa, len, (const BYTE *)src);
    if (FAILED(hr)) {
        vgpu_log(g, "write guest %llx+%u failed: %08lx", (unsigned long long)gpa, len, hr);
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------------------
// Interrupts
// ---------------------------------------------------------------------------

static void deliver_vector(bvgpu *g, uint16_t vector)
{
    if (vector == VIRTIO_MSI_NO_VECTOR || vector >= NUM_VECTORS) return;
    uint16_t ctrl = (uint16_t)(g->cfg[CAP_MSIX / 4] >> 16);
    if (!(ctrl & 0x8000)) return;  // MSI-X not enabled
    msix_entry *e = &g->msix[vector];
    if ((ctrl & 0x4000) || (e->control & 1)) {
        g->msix_pending |= 1u << vector;
        return;
    }
    uint64_t addr = (uint64_t)e->addr_hi << 32 | e->addr_lo;
    HRESULT hr = HdvDeliverGuestInterrupt(g->device, addr, e->data);
    InterlockedIncrement64((LONG64 *)&g->stats.interrupts);
    if (FAILED(hr)) vgpu_log(g, "interrupt vector %u failed: %08lx", vector, hr);
}

static void signal_queue(bvgpu *g, unsigned q)
{
    EnterCriticalSection(&g->lock);
    g->isr |= 1;
    deliver_vector(g, g->queues[q].msix_vector);
    LeaveCriticalSection(&g->lock);
}

void vgpu_signal_config(bvgpu *g)
{
    EnterCriticalSection(&g->lock);
    g->isr |= 2;
    g->config_generation++;
    deliver_vector(g, g->config_msix_vector);
    LeaveCriticalSection(&g->lock);
}

// ---------------------------------------------------------------------------
// Virtqueues (split rings)
// ---------------------------------------------------------------------------

typedef struct vring_desc { uint64_t addr; uint32_t len; uint16_t flags, next; } vring_desc;

static void reset_queues(bvgpu *g)
{
    for (unsigned i = 0; i < NUM_QUEUES; ++i) {
        vqueue *q = &g->queues[i];
        memset(q, 0, sizeof *q);
        q->size = QUEUE_MAX;
        q->msix_vector = VIRTIO_MSI_NO_VECTOR;
        q->notify_off = (uint16_t)i;
    }
}

// One chain: the readable buffers gathered into `req`, the writable ones
// listed for the reply.
typedef struct chain {
    uint16_t head;
    uint8_t *req;
    uint32_t req_len;
    struct { uint64_t addr; uint32_t len; } out[16];
    unsigned nout;
} chain;

enum { MAX_REQUEST = 1u << 20 };

static int read_chain(bvgpu *g, vqueue *q, uint16_t head, chain *c)
{
    c->head = head;
    c->req_len = 0;
    c->nout = 0;
    uint16_t i = head;
    for (unsigned n = 0; n < q->size; ++n) {
        if (i >= q->size) return 0;
        vring_desc d;
        if (!vgpu_read(g, q->desc + (uint64_t)i * 16, &d, sizeof d)) return 0;
        if (d.flags & 4) return 0;  // indirect: not negotiated
        if (d.flags & 2) {
            if (c->nout < 16) { c->out[c->nout].addr = d.addr; c->out[c->nout].len = d.len; c->nout++; }
        } else {
            if (c->req_len + d.len > MAX_REQUEST) return 0;
            if (!vgpu_read(g, d.addr, c->req + c->req_len, d.len)) return 0;
            c->req_len += d.len;
        }
        if (!(d.flags & 1)) return 1;
        i = d.next;
    }
    return 0;
}

// Writes `len` reply bytes across the chain's writable buffers.
static uint32_t write_reply(bvgpu *g, chain *c, const void *reply, uint32_t len)
{
    const uint8_t *p = reply;
    uint32_t done = 0;
    for (unsigned k = 0; k < c->nout && done < len; ++k) {
        uint32_t n = c->out[k].len < len - done ? c->out[k].len : len - done;
        if (!vgpu_write(g, c->out[k].addr, p + done, n)) break;
        done += n;
    }
    return done;
}

static void push_used(bvgpu *g, vqueue *q, uint16_t head, uint32_t written)
{
    uint16_t slot = q->used_idx % q->size;
    uint32_t elem[2] = {head, written};
    vgpu_write(g, q->device_area + 4 + (uint64_t)slot * 8, elem, sizeof elem);
    q->used_idx++;
    MemoryBarrier();
    vgpu_write(g, q->device_area + 2, &q->used_idx, 2);
}

// Drains one queue; returns whether anything was used.
static int drain(bvgpu *g, unsigned qi)
{
    vqueue *q = &g->queues[qi];
    if (!q->enabled || !q->desc) return 0;
    int used = 0;
    for (;;) {
        uint16_t avail_idx;
        if (!vgpu_read(g, q->driver + 2, &avail_idx, 2)) break;
        if (avail_idx == q->last_avail) break;
        MemoryBarrier();
        while (q->last_avail != avail_idx) {
            uint16_t head;
            uint16_t slot = q->last_avail % q->size;
            if (!vgpu_read(g, q->driver + 4 + (uint64_t)slot * 2, &head, 2)) return used;
            q->last_avail++;
            chain c;
            c.req = g->request;
            uint32_t written = 0;
            if (read_chain(g, q, head, &c)) {
                uint32_t reply_len = 0;
                vgpu_command(g, qi, c.req, c.req_len, g->reply, &reply_len);
                written = write_reply(g, &c, g->reply, reply_len);
            } else {
                vgpu_log(g, "queue %u: bad descriptor chain at %u", qi, head);
                InterlockedIncrement64((LONG64 *)&g->stats.errors);
            }
            push_used(g, q, head, written);
            used = 1;
        }
    }
    if (used) {
        uint16_t flags = 0;
        vgpu_read(g, q->driver, &flags, 2);
        if (!(flags & 1)) signal_queue(g, qi);
    }
    return used;
}

static DWORD WINAPI worker(LPVOID p)
{
    bvgpu *g = p;
    while (!g->stopping) {
        WaitForSingleObject(g->wake, 50);
        if (g->stopping) break;
        if (!(g->status & 4)) continue;  // DRIVER_OK not yet
        // The cursor queue first: it's latency, the control queue throughput.
        drain(g, 1);
        drain(g, 0);
        vgpu_poll(g);
    }
    // The renderer's contexts are this thread's: it ends here.
    vgpu_virgl_shutdown(g);
    return 0;
}

// ---------------------------------------------------------------------------
// Configuration space
// ---------------------------------------------------------------------------

static void put_cap(uint32_t *cfg, uint32_t at, uint8_t next, uint8_t len, uint8_t type, uint32_t off, uint32_t length)
{
    uint8_t *b = (uint8_t *)cfg;
    b[at] = 0x09;  // vendor-specific
    b[at + 1] = next;
    b[at + 2] = len;
    b[at + 3] = type;
    b[at + 4] = 0;  // BAR0
    b[at + 5] = 0;
    memcpy(b + at + 8, &off, 4);
    memcpy(b + at + 12, &length, 4);
}

static void init_config(bvgpu *g)
{
    memset(g->cfg, 0, sizeof g->cfg);
    g->cfg[0] = 0x1af4u | 0x1050u << 16;          // virtio-gpu (modern)
    g->cfg[1] = 0x0010u << 16;                    // status: capability list
    g->cfg[2] = 0x01u | 0x038000u << 8;           // revision 1, display controller (other)
    g->cfg[11] = 0x1af4u | 0x1100u << 16;         // subsystem
    g->cfg[13] = CAP_MSIX;                        // capabilities pointer
    uint8_t *b = (uint8_t *)g->cfg;
    // MSI-X: table size NUM_VECTORS, table and PBA in BAR0.
    b[CAP_MSIX] = 0x11;
    b[CAP_MSIX + 1] = CAP_COMMON;
    uint16_t ctrl = NUM_VECTORS - 1;
    memcpy(b + CAP_MSIX + 2, &ctrl, 2);
    uint32_t table = MSIX_TABLE_OFF, pba = MSIX_PBA_OFF;
    memcpy(b + CAP_MSIX + 4, &table, 4);
    memcpy(b + CAP_MSIX + 8, &pba, 4);
    put_cap(g->cfg, CAP_COMMON, CAP_NOTIFY, 16, 1, COMMON_OFF, 0x38);
    put_cap(g->cfg, CAP_NOTIFY, CAP_ISR, 20, 2, NOTIFY_OFF, NOTIFY_MULT * NUM_QUEUES);
    uint32_t mult = NOTIFY_MULT;
    memcpy(b + CAP_NOTIFY + 16, &mult, 4);
    put_cap(g->cfg, CAP_ISR, CAP_DEVCFG, 16, 3, ISR_OFF, 4);
    put_cap(g->cfg, CAP_DEVCFG, CAP_PCICFG, 16, 4, DEVCFG_OFF, DEVCFG_LEN);
    put_cap(g->cfg, CAP_PCICFG, 0, 20, 5, 0, 0);
}

static HRESULT CALLBACK cb_initialize(PVOID ctx) { (void)ctx; return S_OK; }
static void CALLBACK cb_teardown(PVOID ctx) { (void)ctx; }
static HRESULT CALLBACK cb_set_configuration(PVOID ctx, UINT32 n, const LPCWSTR *v) { (void)ctx; (void)n; (void)v; return S_OK; }

static HRESULT CALLBACK cb_get_details(PVOID ctx, PHDV_PCI_PNP_ID id, UINT32 nbars, UINT32 *bars)
{
    (void)ctx;
    id->VendorID = 0x1af4;
    id->DeviceID = 0x1050;
    id->RevisionID = 1;
    id->ProgIf = 0;
    id->SubClass = 0x80;
    id->BaseClass = 0x03;
    id->SubVendorID = 0x1af4;
    id->SubSystemID = 0x1100;
    for (UINT32 i = 0; i < nbars; ++i) bars[i] = 0;
    if (nbars > 0) bars[0] = ~(BAR0_SIZE - 1);  // 32-bit, non-prefetchable memory
    return S_OK;
}

static HRESULT CALLBACK cb_start(PVOID ctx)
{
    bvgpu *g = ctx;
    vgpu_log(g, "device started");
    return S_OK;
}

static void CALLBACK cb_stop(PVOID ctx)
{
    bvgpu *g = ctx;
    g->status = 0;  // the worker leaves guest memory alone from here
    vgpu_log(g, "device stopped");
}

static HRESULT CALLBACK cb_read_config(PVOID ctx, UINT32 offset, UINT32 *value)
{
    bvgpu *g = ctx;
    EnterCriticalSection(&g->lock);
    *value = offset / 4 < 64 ? g->cfg[offset / 4] : 0;
    LeaveCriticalSection(&g->lock);
    return S_OK;
}

static HRESULT CALLBACK cb_write_config(PVOID ctx, UINT32 offset, UINT32 value)
{
    bvgpu *g = ctx;
    EnterCriticalSection(&g->lock);
    unsigned i = offset / 4;
    if (i == 1) {
        // Command register writable; status bits are ours.
        g->cfg[1] = (g->cfg[1] & 0xffff0000u) | (value & 0x0547u);
    } else if (i == CAP_MSIX / 4) {
        // Only MSI-X's enable and function mask bits.
        uint32_t keep = g->cfg[i] & ~(0xc000u << 16);
        g->cfg[i] = keep | (value & (0xc000u << 16));
        // Pending vectors go out once unmasked.
        uint16_t ctrl = (uint16_t)(g->cfg[i] >> 16);
        if ((ctrl & 0x8000) && !(ctrl & 0x4000) && g->msix_pending) {
            uint32_t pend = g->msix_pending;
            g->msix_pending = 0;
            for (uint16_t v = 0; v < NUM_VECTORS; ++v) if (pend & (1u << v)) deliver_vector(g, v);
        }
    } else if (i >= 4 && i <= 9) {
        g->cfg[i] = value;  // BARs: the host's business, kept for reads
    } else if (i == 15) {
        g->cfg[i] = (g->cfg[i] & 0xffffff00u) | (value & 0xffu);  // interrupt line
    }
    LeaveCriticalSection(&g->lock);
    return S_OK;
}

static uint64_t common_read(bvgpu *g, uint32_t off)
{
    vqueue *q = g->queue_select < NUM_QUEUES ? &g->queues[g->queue_select] : NULL;
    switch (off) {
    case 0x00: return g->device_feature_select;
    case 0x04: return g->device_feature_select == 0 ? (uint32_t)g->device_features
                    : g->device_feature_select == 1 ? (uint32_t)(g->device_features >> 32) : 0;
    case 0x08: return g->driver_feature_select;
    case 0x0c: return g->driver_feature_select == 0 ? (uint32_t)g->driver_features
                    : g->driver_feature_select == 1 ? (uint32_t)(g->driver_features >> 32) : 0;
    case 0x10: return g->config_msix_vector;
    case 0x12: return NUM_QUEUES;
    case 0x14: return g->status;
    case 0x15: return g->config_generation;
    case 0x16: return g->queue_select;
    case 0x18: return q ? q->size : 0;
    case 0x1a: return q ? q->msix_vector : VIRTIO_MSI_NO_VECTOR;
    case 0x1c: return q ? q->enabled : 0;
    case 0x1e: return q ? q->notify_off : 0;
    case 0x20: return q ? (uint32_t)q->desc : 0;
    case 0x24: return q ? (uint32_t)(q->desc >> 32) : 0;
    case 0x28: return q ? (uint32_t)q->driver : 0;
    case 0x2c: return q ? (uint32_t)(q->driver >> 32) : 0;
    case 0x30: return q ? (uint32_t)q->device_area : 0;
    case 0x34: return q ? (uint32_t)(q->device_area >> 32) : 0;
    default: return 0;
    }
}

static void device_reset(bvgpu *g)
{
    g->status = 0;
    g->driver_features = 0;
    g->config_msix_vector = VIRTIO_MSI_NO_VECTOR;
    g->isr = 0;
    reset_queues(g);
    vgpu_reset_resources(g);
}

static void common_write(bvgpu *g, uint32_t off, uint32_t v, uint32_t len)
{
    vqueue *q = g->queue_select < NUM_QUEUES ? &g->queues[g->queue_select] : NULL;
    switch (off) {
    case 0x00: g->device_feature_select = v; break;
    case 0x08: g->driver_feature_select = v; break;
    case 0x0c:
        if (g->driver_feature_select == 0) g->driver_features = (g->driver_features & ~0xffffffffull) | v;
        else if (g->driver_feature_select == 1) g->driver_features = (g->driver_features & 0xffffffffull) | (uint64_t)v << 32;
        break;
    case 0x10: g->config_msix_vector = (uint16_t)v; break;
    case 0x14:
        if ((v & 0xff) == 0) {
            vgpu_log(g, "driver reset");
            device_reset(g);
        } else {
            uint8_t was = g->status;
            g->status = (uint8_t)v;
            if (!(was & 8) && (v & 8)) {
                // FEATURES_OK: only what we offered.
                if (g->driver_features & ~g->device_features) g->status &= (uint8_t)~8;
                g->virgl = (g->driver_features >> VIRTIO_GPU_F_VIRGL) & 1;
                vgpu_log(g, "features %llx (virgl %d)", (unsigned long long)g->driver_features, g->virgl);
            }
            if (!(was & 4) && (v & 4)) {
                vgpu_log(g, "driver ready");
                SetEvent(g->wake);
            }
        }
        break;
    case 0x16: g->queue_select = (uint16_t)v; break;
    case 0x18: if (q && v && v <= QUEUE_MAX && !(v & (v - 1))) q->size = (uint16_t)v; break;
    case 0x1a: if (q) q->msix_vector = (uint16_t)v; break;
    case 0x1c:
        if (q) {
            q->enabled = (uint16_t)(v & 1);
            if (q->enabled) vgpu_log(g, "queue %u enabled: size %u desc %llx", g->queue_select, q->size,
                                     (unsigned long long)q->desc);
        }
        break;
    case 0x20: if (q) q->desc = (q->desc & ~0xffffffffull) | v; break;
    case 0x24: if (q) q->desc = (q->desc & 0xffffffffull) | (uint64_t)v << 32; break;
    case 0x28: if (q) q->driver = (q->driver & ~0xffffffffull) | v; break;
    case 0x2c: if (q) q->driver = (q->driver & 0xffffffffull) | (uint64_t)v << 32; break;
    case 0x30: if (q) q->device_area = (q->device_area & ~0xffffffffull) | v; break;
    case 0x34: if (q) q->device_area = (q->device_area & 0xffffffffull) | (uint64_t)v << 32; break;
    default: break;
    }
    (void)len;
}

// The common configuration's fields by their byte offsets, for accesses
// of any width (the driver reads 8-, 16- and 32-bit fields with their own widths).
static const struct { uint8_t off, size; } kCommonFields[] = {
    {0x00, 4}, {0x04, 4}, {0x08, 4}, {0x0c, 4}, {0x10, 2}, {0x12, 2}, {0x14, 1}, {0x15, 1},
    {0x16, 2}, {0x18, 2}, {0x1a, 2}, {0x1c, 2}, {0x1e, 2}, {0x20, 4}, {0x24, 4}, {0x28, 4},
    {0x2c, 4}, {0x30, 4}, {0x34, 4},
};

static void common_access(bvgpu *g, uint64_t off, uint64_t len, BYTE *value, int write)
{
    if (!write) memset(value, 0, (size_t)len);
    for (unsigned k = 0; k < sizeof kCommonFields / sizeof kCommonFields[0]; ++k) {
        uint32_t f = kCommonFields[k].off, fs = kCommonFields[k].size;
        if (f + fs <= off || f >= off + len) continue;
        if (write) {
            if (f < off || f + fs > off + len) continue;  // partial field writes ignored
            uint32_t v = 0;
            memcpy(&v, value + (f - off), fs);
            common_write(g, f, v, fs);
        } else {
            uint64_t v = common_read(g, f);
            for (uint32_t b = 0; b < fs; ++b) {
                uint64_t at = f + b;
                if (at >= off && at < off + len) value[at - off] = (BYTE)(v >> (8 * b));
            }
        }
    }
}

static HRESULT CALLBACK cb_read_mmio(PVOID ctx, HDV_PCI_BAR_SELECTOR bar, UINT64 off, UINT64 len, BYTE *value)
{
    bvgpu *g = ctx;
    memset(value, 0, (size_t)len);
    if (bar != HDV_PCI_BAR0 || len > 8) return S_OK;
    EnterCriticalSection(&g->lock);
    if (off < COMMON_OFF + COMMON_LEN) {
        common_access(g, off, len, value, 0);
    } else if (off >= ISR_OFF && off < ISR_OFF + 4) {
        value[0] = g->isr;  // read-to-clear
        g->isr = 0;
    } else if (off >= DEVCFG_OFF && off < DEVCFG_OFF + DEVCFG_LEN) {
        uint32_t devcfg[4] = {g->events_read, 0, g->config.scanouts, g->num_capsets};
        uint64_t o = off - DEVCFG_OFF;
        memcpy(value, (uint8_t *)devcfg + o, (size_t)(o + len <= sizeof devcfg ? len : sizeof devcfg - o));
    } else if (off >= MSIX_TABLE_OFF && off < MSIX_TABLE_OFF + NUM_VECTORS * 16) {
        uint64_t o = off - MSIX_TABLE_OFF;
        uint8_t *t = (uint8_t *)g->msix;
        memcpy(value, t + o, (size_t)len);
    } else if (off >= MSIX_PBA_OFF && off < MSIX_PBA_OFF + 8) {
        uint64_t pba = g->msix_pending;
        memcpy(value, (uint8_t *)&pba + (off - MSIX_PBA_OFF), (size_t)len);
    }
    LeaveCriticalSection(&g->lock);
    return S_OK;
}

static HRESULT CALLBACK cb_write_mmio(PVOID ctx, HDV_PCI_BAR_SELECTOR bar, UINT64 off, UINT64 len, const BYTE *value)
{
    bvgpu *g = ctx;
    if (bar != HDV_PCI_BAR0 || len > 8) return S_OK;
    if (off >= NOTIFY_OFF && off < NOTIFY_OFF + NOTIFY_MULT * NUM_QUEUES) {
        SetEvent(g->wake);
        return S_OK;
    }
    EnterCriticalSection(&g->lock);
    if (off < COMMON_OFF + COMMON_LEN) {
        BYTE tmp[8];
        memcpy(tmp, value, (size_t)len);
        common_access(g, off, len, tmp, 1);
    } else if (off >= DEVCFG_OFF + 4 && off < DEVCFG_OFF + 8) {
        uint32_t clear = 0;
        memcpy(&clear, value, (size_t)(len < 4 ? len : 4));
        g->events_read &= ~clear;  // events_clear
    } else if (off >= MSIX_TABLE_OFF && off < MSIX_TABLE_OFF + NUM_VECTORS * 16) {
        uint64_t o = off - MSIX_TABLE_OFF;
        uint8_t *t = (uint8_t *)g->msix;
        memcpy(t + o, value, (size_t)(o + len <= NUM_VECTORS * 16 ? len : NUM_VECTORS * 16 - o));
        // An unmasked vector with a pending interrupt fires now.
        unsigned v = (unsigned)(o / 16);
        if (!(g->msix[v].control & 1) && (g->msix_pending & (1u << v))) {
            g->msix_pending &= ~(1u << v);
            deliver_vector(g, (uint16_t)v);
        }
    }
    LeaveCriticalSection(&g->lock);
    return S_OK;
}

static const HDV_PCI_DEVICE_INTERFACE kInterface = {
    HdvPciDeviceInterfaceVersion1, cb_initialize, cb_teardown, cb_set_configuration, cb_get_details,
    cb_start, cb_stop, cb_read_config, cb_write_config, cb_read_mmio, cb_write_mmio,
};

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

bvgpu *bvgpu_create(void *compute_system, const bvgpu_config *config, const bvgpu_callbacks *callbacks,
                    char *error, int error_size)
{
    bvgpu *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    g->config = *config;
    if (g->config.scanouts < 1) g->config.scanouts = 1;
    if (g->config.scanouts > BVGPU_MAX_SCANOUTS) g->config.scanouts = BVGPU_MAX_SCANOUTS;
    if (callbacks) g->cb = *callbacks;
    InitializeCriticalSection(&g->lock);
    InitializeSRWLock(&g->res_lock);
    g->request = malloc(MAX_REQUEST);
    g->reply = malloc(VGPU_MAX_REPLY);
    g->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    g->device_features = 1ull << VIRTIO_F_VERSION_1 | 1ull << VIRTIO_GPU_F_EDID;
    if (config->enable_virgl && vgpu_virgl_available(g)) {
        g->device_features |= 1ull << VIRTIO_GPU_F_VIRGL;
        g->num_capsets = 2;
    }
    for (uint32_t i = 0; i < g->config.scanouts; ++i) {
        g->displays[i].width = i == 0 ? config->width : 1024;
        g->displays[i].height = i == 0 ? config->height : 768;
        g->displays[i].enabled = i == 0;
    }
    init_config(g);
    device_reset(g);
    HRESULT hr = HdvInitializeDeviceHost((HCS_SYSTEM)compute_system, &g->host);
    if (SUCCEEDED(hr))
        hr = HdvCreateDeviceInstance(g->host, HdvDeviceTypePCI, &kClassId, &kInstanceId, &kInterface, g, &g->device);
    if (FAILED(hr)) {
        if (error) snprintf(error, error_size, "HDV device: %08lx", hr);
        if (g->host) HdvTeardownDeviceHost(g->host);
        CloseHandle(g->wake);
        free(g->request);
        free(g->reply);
        DeleteCriticalSection(&g->lock);
        free(g);
        return NULL;
    }
    g->thread = CreateThread(NULL, 0, worker, g, 0, NULL);
    return g;
}

void bvgpu_destroy(bvgpu *g)
{
    if (!g) return;
    g->stopping = 1;
    SetEvent(g->wake);
    if (g->thread) {
        WaitForSingleObject(g->thread, 5000);
        CloseHandle(g->thread);
    }
    if (g->host) HdvTeardownDeviceHost(g->host);
    vgpu_reset_resources(g);
    vgpu_present_destroy(g);
    CloseHandle(g->wake);
    free(g->request);
    free(g->reply);
    DeleteCriticalSection(&g->lock);
    free(g);
}

void bvgpu_set_display(bvgpu *g, uint32_t scanout, uint32_t width, uint32_t height, int enabled)
{
    if (scanout >= g->config.scanouts) return;
    EnterCriticalSection(&g->lock);
    g->displays[scanout].width = width;
    g->displays[scanout].height = height;
    g->displays[scanout].enabled = enabled;
    g->events_read |= 1;  // VIRTIO_GPU_EVENT_DISPLAY
    LeaveCriticalSection(&g->lock);
    vgpu_signal_config(g);
}

void bvgpu_get_stats(bvgpu *g, bvgpu_stats *s)
{
    *s = g->stats;
    s->features_low = (uint32_t)g->driver_features;
    s->features_high = (uint32_t)(g->driver_features >> 32);
    s->status = g->status;
}
