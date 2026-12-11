// The virtio 1.x PCI transport over HDV (see vpci.h).
//
// Config space: the capability list (MSI-X, then the virtio structures)
// points into BAR0. Every BAR access is intercepted (HDV's
// Read/WriteInterceptedMemory); a notification wakes the worker thread,
// which drains the virtqueues from guest memory (HdvReadGuestMemory) and
// answers through the used rings and MSI-X (HdvDeliverGuestInterrupt).
// The guest sees the device on a Hyper-V virtual PCI bus (pci-hyperv).
#define WIN32_LEAN_AND_MEAN
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vpci.h"

#define BAR0_SIZE 0x8000u
#define COMMON_OFF 0x0000u
#define COMMON_LEN 0x0040u
#define ISR_OFF 0x1000u
#define DEVCFG_OFF 0x2000u
#define NOTIFY_OFF 0x3000u
#define NOTIFY_MULT 4u
#define MSIX_TABLE_OFF 0x4000u
#define MSIX_PBA_OFF 0x5000u
#define NUM_VECTORS (VPCI_MAX_QUEUES + 1)  // config + one per queue
#define QUEUE_MAX 256u

#define CAP_MSIX 0x40u
#define CAP_COMMON 0x4cu
#define CAP_NOTIFY 0x5cu
#define CAP_ISR 0x70u
#define CAP_DEVCFG 0x80u
#define CAP_PCICFG 0x90u

#define VIRTIO_F_VERSION_1 32
#define VIRTIO_MSI_NO_VECTOR 0xffffu
#define MAX_REPLY (64 * 1024)

typedef struct vqueue {
    uint16_t size, msix_vector, enabled, notify_off;
    uint64_t desc, driver, device_area;
    uint16_t last_avail, used_idx;
} vqueue;

typedef struct msix_entry { uint32_t addr_lo, addr_hi, data, control; } msix_entry;

struct vpci {
    vpci_ops ops;
    void *ctx;
    HDV_DEVICE device;
    HANDLE thread, wake;
    volatile int stopping;
    CRITICAL_SECTION lock;      // config space, BAR0, the queues' registers
    CRITICAL_SECTION used_lock; // the used rings (the worker and vpci_complete)
    uint32_t cfg[64];
    uint64_t device_features, driver_features;
    uint32_t device_feature_select, driver_feature_select;
    uint16_t config_msix_vector, queue_select;
    volatile uint8_t status;
    uint8_t config_generation, isr;
    vqueue queues[VPCI_MAX_QUEUES];
    msix_entry msix[NUM_VECTORS];
    uint32_t msix_pending;
    uint8_t *request, *reply;
    volatile LONG64 interrupts;
};

// ---------------------------------------------------------------------------
// Logging, guest memory
// ---------------------------------------------------------------------------

void vpci_log(vpci *v, const char *fmt, ...)
{
    char line[512];
    va_list a;
    va_start(a, fmt);
    vsnprintf(line, sizeof line, fmt, a);
    va_end(a);
    if (v && v->ops.log) v->ops.log(v->ctx, line);
    else fprintf(stderr, "[vpci] %s\n", line);
}

int vpci_read(vpci *v, uint64_t gpa, void *dst, uint32_t len)
{
    if (!len) return 1;
    HRESULT hr = HdvReadGuestMemory(v->device, gpa, len, (BYTE *)dst);
    if (FAILED(hr)) { vpci_log(v, "read guest %llx+%u failed: %08lx", (unsigned long long)gpa, len, hr); return 0; }
    return 1;
}

int vpci_write(vpci *v, uint64_t gpa, const void *src, uint32_t len)
{
    if (!len) return 1;
    HRESULT hr = HdvWriteGuestMemory(v->device, gpa, len, (const BYTE *)src);
    if (FAILED(hr)) { vpci_log(v, "write guest %llx+%u failed: %08lx", (unsigned long long)gpa, len, hr); return 0; }
    return 1;
}

// ---------------------------------------------------------------------------
// Interrupts
// ---------------------------------------------------------------------------

static void deliver_vector(vpci *v, uint16_t vector)
{
    if (vector == VIRTIO_MSI_NO_VECTOR || vector >= NUM_VECTORS) return;
    uint16_t ctrl = (uint16_t)(v->cfg[CAP_MSIX / 4] >> 16);
    if (!(ctrl & 0x8000)) return;  // MSI-X not enabled
    msix_entry *e = &v->msix[vector];
    if ((ctrl & 0x4000) || (e->control & 1)) {
        v->msix_pending |= 1u << vector;
        return;
    }
    uint64_t addr = (uint64_t)e->addr_hi << 32 | e->addr_lo;
    HRESULT hr = HdvDeliverGuestInterrupt(v->device, addr, e->data);
    InterlockedIncrement64(&v->interrupts);
    if (FAILED(hr)) vpci_log(v, "interrupt vector %u failed: %08lx", vector, hr);
}

static void signal_queue(vpci *v, unsigned q)
{
    EnterCriticalSection(&v->lock);
    v->isr |= 1;
    deliver_vector(v, v->queues[q].msix_vector);
    LeaveCriticalSection(&v->lock);
}

void vpci_signal_config(vpci *v)
{
    EnterCriticalSection(&v->lock);
    v->isr |= 2;
    v->config_generation++;
    deliver_vector(v, v->config_msix_vector);
    LeaveCriticalSection(&v->lock);
}

// ---------------------------------------------------------------------------
// Virtqueues (split rings)
// ---------------------------------------------------------------------------

typedef struct vring_desc { uint64_t addr; uint32_t len; uint16_t flags, next; } vring_desc;

static void reset_queues(vpci *v)
{
    for (unsigned i = 0; i < VPCI_MAX_QUEUES; ++i) {
        vqueue *q = &v->queues[i];
        memset(q, 0, sizeof *q);
        q->size = QUEUE_MAX;
        q->msix_vector = VIRTIO_MSI_NO_VECTOR;
        q->notify_off = (uint16_t)i;
    }
}

static int read_chain(vpci *v, vqueue *q, uint16_t head, vpci_chain *c)
{
    c->head = head;
    c->req_len = 0;
    c->nout = 0;
    uint16_t i = head;
    for (unsigned n = 0; n < q->size; ++n) {
        if (i >= q->size) return 0;
        vring_desc d;
        if (!vpci_read(v, q->desc + (uint64_t)i * 16, &d, sizeof d)) return 0;
        if (d.flags & 4) return 0;  // indirect: not negotiated
        if (d.flags & 2) {
            if (c->nout < 16) { c->out[c->nout].addr = d.addr; c->out[c->nout].len = d.len; c->nout++; }
        } else {
            if (c->req_len + d.len > VPCI_MAX_REQUEST) return 0;
            if (!vpci_read(v, d.addr, c->req + c->req_len, d.len)) return 0;
            c->req_len += d.len;
        }
        if (!(d.flags & 1)) return 1;
        i = d.next;
    }
    return 0;
}

uint32_t vpci_write_reply(vpci *v, const vpci_chain *c, const void *reply, uint32_t len)
{
    const uint8_t *p = reply;
    uint32_t done = 0;
    for (unsigned k = 0; k < c->nout && done < len; ++k) {
        uint32_t n = c->out[k].len < len - done ? c->out[k].len : len - done;
        if (!vpci_write(v, c->out[k].addr, p + done, n)) break;
        done += n;
    }
    return done;
}

static void push_used(vpci *v, vqueue *q, uint16_t head, uint32_t written)
{
    EnterCriticalSection(&v->used_lock);
    uint16_t slot = q->used_idx % q->size;
    uint32_t elem[2] = {head, written};
    vpci_write(v, q->device_area + 4 + (uint64_t)slot * 8, elem, sizeof elem);
    q->used_idx++;
    MemoryBarrier();
    vpci_write(v, q->device_area + 2, &q->used_idx, 2);
    LeaveCriticalSection(&v->used_lock);
}

static void notify_used(vpci *v, unsigned qi)
{
    uint16_t flags = 0;
    vpci_read(v, v->queues[qi].driver, &flags, 2);
    if (!(flags & 1)) signal_queue(v, qi);
}

void vpci_complete(vpci *v, unsigned q, uint16_t head, uint32_t written)
{
    if (q >= v->ops.num_queues || !(v->status & 4)) return;
    push_used(v, &v->queues[q], head, written);
    notify_used(v, q);
}

// Drains one queue; returns whether anything was used.
static int drain(vpci *v, unsigned qi)
{
    vqueue *q = &v->queues[qi];
    if (!q->enabled || !q->desc) return 0;
    int used = 0;
    for (;;) {
        uint16_t avail_idx;
        if (!vpci_read(v, q->driver + 2, &avail_idx, 2)) break;
        if (avail_idx == q->last_avail) break;
        MemoryBarrier();
        while (q->last_avail != avail_idx) {
            uint16_t head;
            uint16_t slot = q->last_avail % q->size;
            if (!vpci_read(v, q->driver + 4 + (uint64_t)slot * 2, &head, 2)) return used;
            q->last_avail++;
            vpci_chain c;
            c.req = v->request;
            uint32_t written = 0;
            if (read_chain(v, q, head, &c)) {
                int n = v->ops.request(v->ctx, qi, &c, v->reply, MAX_REPLY);
                if (n < 0) continue;  // kept: the device completes it
                written = vpci_write_reply(v, &c, v->reply, (uint32_t)n);
            } else {
                vpci_log(v, "queue %u: bad descriptor chain at %u", qi, head);
            }
            push_used(v, q, head, written);
            used = 1;
        }
    }
    if (used) notify_used(v, qi);
    return used;
}

static DWORD WINAPI worker(LPVOID p)
{
    vpci *v = p;
    while (!v->stopping) {
        WaitForSingleObject(v->wake, 50);
        if (v->stopping) break;
        if (!(v->status & 4)) continue;  // DRIVER_OK not yet
        // The highest queue first (the GPU's cursor before its control queue).
        for (int q = (int)v->ops.num_queues - 1; q >= 0; --q) drain(v, (unsigned)q);
        if (v->ops.poll) v->ops.poll(v->ctx);
    }
    if (v->ops.thread_exit) v->ops.thread_exit(v->ctx);
    return 0;
}

void vpci_wake(vpci *v) { SetEvent(v->wake); }
uint8_t vpci_status(vpci *v) { return v->status; }
uint64_t vpci_driver_features(vpci *v) { return v->driver_features; }
uint64_t vpci_interrupts(vpci *v) { return (uint64_t)v->interrupts; }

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

static void init_config(vpci *v)
{
    memset(v->cfg, 0, sizeof v->cfg);
    v->cfg[0] = 0x1af4u | (uint32_t)v->ops.device_id << 16;
    v->cfg[1] = 0x0010u << 16;  // status: capability list
    v->cfg[2] = 0x01u | ((uint32_t)v->ops.class_base << 24) | ((uint32_t)v->ops.class_sub << 16);
    v->cfg[11] = 0x1af4u | (uint32_t)v->ops.subsystem_id << 16;
    v->cfg[13] = CAP_MSIX;
    uint8_t *b = (uint8_t *)v->cfg;
    b[CAP_MSIX] = 0x11;
    b[CAP_MSIX + 1] = CAP_COMMON;
    uint16_t ctrl = (uint16_t)(v->ops.num_queues);  // table size - 1 = queues + config - 1
    memcpy(b + CAP_MSIX + 2, &ctrl, 2);
    uint32_t table = MSIX_TABLE_OFF, pba = MSIX_PBA_OFF;
    memcpy(b + CAP_MSIX + 4, &table, 4);
    memcpy(b + CAP_MSIX + 8, &pba, 4);
    put_cap(v->cfg, CAP_COMMON, CAP_NOTIFY, 16, 1, COMMON_OFF, 0x38);
    put_cap(v->cfg, CAP_NOTIFY, CAP_ISR, 20, 2, NOTIFY_OFF, NOTIFY_MULT * v->ops.num_queues);
    uint32_t mult = NOTIFY_MULT;
    memcpy(b + CAP_NOTIFY + 16, &mult, 4);
    put_cap(v->cfg, CAP_ISR, CAP_DEVCFG, 16, 3, ISR_OFF, 4);
    put_cap(v->cfg, CAP_DEVCFG, CAP_PCICFG, 16, 4, DEVCFG_OFF, v->ops.devcfg_len ? v->ops.devcfg_len : 4);
    put_cap(v->cfg, CAP_PCICFG, 0, 20, 5, 0, 0);
}

static HRESULT CALLBACK cb_initialize(PVOID ctx) { (void)ctx; return S_OK; }
static void CALLBACK cb_teardown(PVOID ctx) { (void)ctx; }
static HRESULT CALLBACK cb_set_configuration(PVOID ctx, UINT32 n, const LPCWSTR *val) { (void)ctx; (void)n; (void)val; return S_OK; }

static HRESULT CALLBACK cb_get_details(PVOID ctx, PHDV_PCI_PNP_ID id, UINT32 nbars, UINT32 *bars)
{
    vpci *v = ctx;
    id->VendorID = 0x1af4;
    id->DeviceID = v->ops.device_id;
    id->RevisionID = 1;
    id->ProgIf = 0;
    id->SubClass = v->ops.class_sub;
    id->BaseClass = v->ops.class_base;
    id->SubVendorID = 0x1af4;
    id->SubSystemID = v->ops.subsystem_id;
    for (UINT32 i = 0; i < nbars; ++i) bars[i] = 0;
    if (nbars > 0) bars[0] = ~(BAR0_SIZE - 1);  // 32-bit, non-prefetchable memory
    return S_OK;
}

static HRESULT CALLBACK cb_start(PVOID ctx) { vpci_log(ctx, "device started"); return S_OK; }

static void CALLBACK cb_stop(PVOID ctx)
{
    vpci *v = ctx;
    v->status = 0;  // the worker leaves guest memory alone from here
    vpci_log(v, "device stopped");
}

static HRESULT CALLBACK cb_read_config(PVOID ctx, UINT32 offset, UINT32 *value)
{
    vpci *v = ctx;
    EnterCriticalSection(&v->lock);
    *value = offset / 4 < 64 ? v->cfg[offset / 4] : 0;
    LeaveCriticalSection(&v->lock);
    return S_OK;
}

static HRESULT CALLBACK cb_write_config(PVOID ctx, UINT32 offset, UINT32 value)
{
    vpci *v = ctx;
    EnterCriticalSection(&v->lock);
    unsigned i = offset / 4;
    if (i == 1) {
        v->cfg[1] = (v->cfg[1] & 0xffff0000u) | (value & 0x0547u);  // the command register
    } else if (i == CAP_MSIX / 4) {
        uint32_t keep = v->cfg[i] & ~(0xc000u << 16);  // MSI-X enable and function mask
        v->cfg[i] = keep | (value & (0xc000u << 16));
        uint16_t ctrl = (uint16_t)(v->cfg[i] >> 16);
        if ((ctrl & 0x8000) && !(ctrl & 0x4000) && v->msix_pending) {
            uint32_t pend = v->msix_pending;
            v->msix_pending = 0;
            for (uint16_t k = 0; k < NUM_VECTORS; ++k) if (pend & (1u << k)) deliver_vector(v, k);
        }
    } else if (i >= 4 && i <= 9) {
        v->cfg[i] = value;  // BARs: the host's business, kept for reads
    } else if (i == 15) {
        v->cfg[i] = (v->cfg[i] & 0xffffff00u) | (value & 0xffu);
    }
    LeaveCriticalSection(&v->lock);
    return S_OK;
}

static uint64_t common_read(vpci *v, uint32_t off)
{
    vqueue *q = v->queue_select < v->ops.num_queues ? &v->queues[v->queue_select] : NULL;
    switch (off) {
    case 0x00: return v->device_feature_select;
    case 0x04: return v->device_feature_select == 0 ? (uint32_t)v->device_features
                    : v->device_feature_select == 1 ? (uint32_t)(v->device_features >> 32) : 0;
    case 0x08: return v->driver_feature_select;
    case 0x0c: return v->driver_feature_select == 0 ? (uint32_t)v->driver_features
                    : v->driver_feature_select == 1 ? (uint32_t)(v->driver_features >> 32) : 0;
    case 0x10: return v->config_msix_vector;
    case 0x12: return v->ops.num_queues;
    case 0x14: return v->status;
    case 0x15: return v->config_generation;
    case 0x16: return v->queue_select;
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

static void device_reset(vpci *v)
{
    v->status = 0;
    v->driver_features = 0;
    v->config_msix_vector = VIRTIO_MSI_NO_VECTOR;
    v->isr = 0;
    reset_queues(v);
    if (v->ops.reset) v->ops.reset(v->ctx);
}

static void common_write(vpci *v, uint32_t off, uint32_t val)
{
    vqueue *q = v->queue_select < v->ops.num_queues ? &v->queues[v->queue_select] : NULL;
    switch (off) {
    case 0x00: v->device_feature_select = val; break;
    case 0x08: v->driver_feature_select = val; break;
    case 0x0c:
        if (v->driver_feature_select == 0) v->driver_features = (v->driver_features & ~0xffffffffull) | val;
        else if (v->driver_feature_select == 1) v->driver_features = (v->driver_features & 0xffffffffull) | (uint64_t)val << 32;
        break;
    case 0x10: v->config_msix_vector = (uint16_t)val; break;
    case 0x14:
        if ((val & 0xff) == 0) {
            vpci_log(v, "driver reset");
            device_reset(v);
        } else {
            uint8_t was = v->status;
            v->status = (uint8_t)val;
            if (!(was & 8) && (val & 8)) {
                if (v->driver_features & ~v->device_features) v->status &= (uint8_t)~8;  // only what we offered
                else if (v->ops.features_ok) v->ops.features_ok(v->ctx, v->driver_features);
            }
            if (!(was & 4) && (val & 4)) {
                vpci_log(v, "driver ready");
                if (v->ops.driver_ok) v->ops.driver_ok(v->ctx);
                SetEvent(v->wake);
            }
        }
        break;
    case 0x16: v->queue_select = (uint16_t)val; break;
    case 0x18: if (q && val && val <= QUEUE_MAX && !(val & (val - 1))) q->size = (uint16_t)val; break;
    case 0x1a: if (q) q->msix_vector = (uint16_t)val; break;
    case 0x1c: if (q) q->enabled = (uint16_t)(val & 1); break;
    case 0x20: if (q) q->desc = (q->desc & ~0xffffffffull) | val; break;
    case 0x24: if (q) q->desc = (q->desc & 0xffffffffull) | (uint64_t)val << 32; break;
    case 0x28: if (q) q->driver = (q->driver & ~0xffffffffull) | val; break;
    case 0x2c: if (q) q->driver = (q->driver & 0xffffffffull) | (uint64_t)val << 32; break;
    case 0x30: if (q) q->device_area = (q->device_area & ~0xffffffffull) | val; break;
    case 0x34: if (q) q->device_area = (q->device_area & 0xffffffffull) | (uint64_t)val << 32; break;
    default: break;
    }
}

// The common configuration's fields, for accesses of any width.
static const struct { uint8_t off, size; } kCommonFields[] = {
    {0x00, 4}, {0x04, 4}, {0x08, 4}, {0x0c, 4}, {0x10, 2}, {0x12, 2}, {0x14, 1}, {0x15, 1},
    {0x16, 2}, {0x18, 2}, {0x1a, 2}, {0x1c, 2}, {0x1e, 2}, {0x20, 4}, {0x24, 4}, {0x28, 4},
    {0x2c, 4}, {0x30, 4}, {0x34, 4},
};

static void common_access(vpci *v, uint64_t off, uint64_t len, BYTE *value, int write)
{
    if (!write) memset(value, 0, (size_t)len);
    for (unsigned k = 0; k < sizeof kCommonFields / sizeof kCommonFields[0]; ++k) {
        uint32_t f = kCommonFields[k].off, fs = kCommonFields[k].size;
        if (f + fs <= off || f >= off + len) continue;
        if (write) {
            if (f < off || f + fs > off + len) continue;  // partial field writes ignored
            uint32_t val = 0;
            memcpy(&val, value + (f - off), fs);
            common_write(v, f, val);
        } else {
            uint64_t val = common_read(v, f);
            for (uint32_t b = 0; b < fs; ++b) {
                uint64_t at = f + b;
                if (at >= off && at < off + len) value[at - off] = (BYTE)(val >> (8 * b));
            }
        }
    }
}

static HRESULT CALLBACK cb_read_mmio(PVOID ctx, HDV_PCI_BAR_SELECTOR bar, UINT64 off, UINT64 len, BYTE *value)
{
    vpci *v = ctx;
    memset(value, 0, (size_t)len);
    if (bar != HDV_PCI_BAR0 || len > 8) return S_OK;
    EnterCriticalSection(&v->lock);
    if (off < COMMON_OFF + COMMON_LEN) {
        common_access(v, off, len, value, 0);
    } else if (off >= ISR_OFF && off < ISR_OFF + 4) {
        value[0] = v->isr;  // read-to-clear
        v->isr = 0;
    } else if (off >= DEVCFG_OFF && off < DEVCFG_OFF + v->ops.devcfg_len) {
        uint32_t o = (uint32_t)(off - DEVCFG_OFF);
        uint32_t n = (uint32_t)(o + len <= v->ops.devcfg_len ? len : v->ops.devcfg_len - o);
        if (v->ops.devcfg_read) v->ops.devcfg_read(v->ctx, o, value, n);
    } else if (off >= MSIX_TABLE_OFF && off < MSIX_TABLE_OFF + NUM_VECTORS * 16) {
        uint64_t o = off - MSIX_TABLE_OFF;
        memcpy(value, (uint8_t *)v->msix + o, (size_t)(o + len <= NUM_VECTORS * 16 ? len : NUM_VECTORS * 16 - o));
    } else if (off >= MSIX_PBA_OFF && off < MSIX_PBA_OFF + 8) {
        uint64_t pba = v->msix_pending;
        memcpy(value, (uint8_t *)&pba + (off - MSIX_PBA_OFF), (size_t)(off - MSIX_PBA_OFF + len <= 8 ? len : 8 - (off - MSIX_PBA_OFF)));
    }
    LeaveCriticalSection(&v->lock);
    return S_OK;
}

static HRESULT CALLBACK cb_write_mmio(PVOID ctx, HDV_PCI_BAR_SELECTOR bar, UINT64 off, UINT64 len, const BYTE *value)
{
    vpci *v = ctx;
    if (bar != HDV_PCI_BAR0 || len > 8) return S_OK;
    if (off >= NOTIFY_OFF && off < NOTIFY_OFF + NOTIFY_MULT * v->ops.num_queues) {
        SetEvent(v->wake);
        return S_OK;
    }
    EnterCriticalSection(&v->lock);
    if (off < COMMON_OFF + COMMON_LEN) {
        BYTE tmp[8];
        memcpy(tmp, value, (size_t)len);
        common_access(v, off, len, tmp, 1);
    } else if (off >= DEVCFG_OFF && off < DEVCFG_OFF + v->ops.devcfg_len) {
        uint32_t o = (uint32_t)(off - DEVCFG_OFF);
        uint32_t n = (uint32_t)(o + len <= v->ops.devcfg_len ? len : v->ops.devcfg_len - o);
        if (v->ops.devcfg_write) v->ops.devcfg_write(v->ctx, o, value, n);
    } else if (off >= MSIX_TABLE_OFF && off < MSIX_TABLE_OFF + NUM_VECTORS * 16) {
        uint64_t o = off - MSIX_TABLE_OFF;
        memcpy((uint8_t *)v->msix + o, value, (size_t)(o + len <= NUM_VECTORS * 16 ? len : NUM_VECTORS * 16 - o));
        unsigned k = (unsigned)(o / 16);  // an unmasked vector with a pending interrupt fires now
        if (!(v->msix[k].control & 1) && (v->msix_pending & (1u << k))) {
            v->msix_pending &= ~(1u << k);
            deliver_vector(v, (uint16_t)k);
        }
    }
    LeaveCriticalSection(&v->lock);
    return S_OK;
}

static const HDV_PCI_DEVICE_INTERFACE kInterface = {
    HdvPciDeviceInterfaceVersion1, cb_initialize, cb_teardown, cb_set_configuration, cb_get_details,
    cb_start, cb_stop, cb_read_config, cb_write_config, cb_read_mmio, cb_write_mmio,
};

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

HRESULT vpci_host_create(void *compute_system, HDV_HOST *host)
{
    return HdvInitializeDeviceHost((HCS_SYSTEM)compute_system, host);
}

vpci *vpci_create(HDV_HOST host, const GUID *class_id, const GUID *instance_id, const vpci_ops *ops, void *ctx,
                  char *error, int error_size)
{
    vpci *v = calloc(1, sizeof *v);
    if (!v) return NULL;
    v->ops = *ops;
    if (v->ops.num_queues > VPCI_MAX_QUEUES) v->ops.num_queues = VPCI_MAX_QUEUES;
    if (v->ops.devcfg_len > 256) v->ops.devcfg_len = 256;
    v->ctx = ctx;
    InitializeCriticalSection(&v->lock);
    InitializeCriticalSection(&v->used_lock);
    v->request = malloc(VPCI_MAX_REQUEST);
    v->reply = malloc(MAX_REPLY);
    v->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    v->device_features = ops->features | 1ull << VIRTIO_F_VERSION_1;
    init_config(v);
    v->config_msix_vector = VIRTIO_MSI_NO_VECTOR;
    reset_queues(v);
    HRESULT hr = v->request && v->reply ? HdvCreateDeviceInstance(host, HdvDeviceTypePCI, class_id, instance_id, &kInterface, v, &v->device)
                                        : E_OUTOFMEMORY;
    if (FAILED(hr)) {
        if (error) snprintf(error, error_size, "HDV device: %08lx", hr);
        CloseHandle(v->wake);
        free(v->request);
        free(v->reply);
        DeleteCriticalSection(&v->lock);
        DeleteCriticalSection(&v->used_lock);
        free(v);
        return NULL;
    }
    v->thread = CreateThread(NULL, 0, worker, v, 0, NULL);
    return v;
}

void vpci_destroy(vpci *v)
{
    if (!v) return;
    v->stopping = 1;
    SetEvent(v->wake);
    if (v->thread) {
        WaitForSingleObject(v->thread, 5000);
        CloseHandle(v->thread);
    }
    CloseHandle(v->wake);
    free(v->request);
    free(v->reply);
    DeleteCriticalSection(&v->lock);
    DeleteCriticalSection(&v->used_lock);
    free(v);
}
