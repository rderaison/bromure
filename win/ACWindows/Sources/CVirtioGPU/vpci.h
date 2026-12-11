// A virtio 1.x PCI device emulated in this process through Hyper-V's Host
// Device Virtualization API (HDV): the transport the browser's virtio-gpu
// and virtio-snd share. The device supplies its IDs, queues, configuration
// space and a request handler; the transport does the rest (config-space
// capabilities, BAR0 with the common config, ISR, device config, notify
// area and MSI-X table, split virtqueues, interrupts) on a worker thread.
#ifndef BROMURE_VPCI_H
#define BROMURE_VPCI_H

#include <windows.h>
#include <computecore.h>
#include <hypervdevicevirtualization.h>
#include <stdint.h>

enum { VPCI_MAX_QUEUES = 4, VPCI_MAX_REQUEST = 1u << 20 };

typedef struct vpci vpci;

// One descriptor chain: the readable buffers gathered into `req`, the
// writable ones listed for the reply.
typedef struct vpci_chain {
    uint16_t head;
    uint8_t *req;
    uint32_t req_len;
    struct { uint64_t addr; uint32_t len; } out[16];
    unsigned nout;
} vpci_chain;

typedef struct vpci_ops {
    uint16_t device_id, subsystem_id;   // PCI ids (virtio: 0x1040 + type)
    uint8_t class_base, class_sub;
    uint16_t num_queues;                // at most VPCI_MAX_QUEUES
    uint32_t devcfg_len;                // at most 256
    uint64_t features;                  // offered (VIRTIO_F_VERSION_1 added)
    // Device configuration accesses (under the transport's lock).
    void (*devcfg_read)(void *ctx, uint32_t off, uint8_t *buf, uint32_t len);
    void (*devcfg_write)(void *ctx, uint32_t off, const uint8_t *buf, uint32_t len);
    // A chain from queue `q` (worker thread). Writes up to `cap` reply
    // bytes and returns how many, or returns -1 to keep the chain: the
    // device then completes it later with vpci_complete (any thread).
    int (*request)(void *ctx, unsigned q, const vpci_chain *c, uint8_t *reply, uint32_t cap);
    void (*reset)(void *ctx);           // the driver reset the device
    void (*features_ok)(void *ctx, uint64_t features);
    void (*driver_ok)(void *ctx);
    void (*poll)(void *ctx);            // worker thread, after each drain
    void (*thread_exit)(void *ctx);     // worker thread, as it ends
    void (*log)(void *ctx, const char *line);
} vpci_ops;

// One device host per compute system (between create and start).
HRESULT vpci_host_create(void *compute_system, HDV_HOST *host);

vpci *vpci_create(HDV_HOST host, const GUID *class_id, const GUID *instance_id, const vpci_ops *ops, void *ctx,
                  char *error, int error_size);
void vpci_destroy(vpci *v);

int vpci_read(vpci *v, uint64_t gpa, void *dst, uint32_t len);
int vpci_write(vpci *v, uint64_t gpa, const void *src, uint32_t len);
// Writes `len` bytes across the chain's writable buffers; returns how many fit.
uint32_t vpci_write_reply(vpci *v, const vpci_chain *c, const void *reply, uint32_t len);
// Completes a kept chain (its head) with `written` bytes (any thread).
void vpci_complete(vpci *v, unsigned q, uint16_t head, uint32_t written);
void vpci_signal_config(vpci *v);       // a device configuration change
void vpci_wake(vpci *v);
uint8_t vpci_status(vpci *v);
uint64_t vpci_driver_features(vpci *v);
uint64_t vpci_interrupts(vpci *v);
void vpci_log(vpci *v, const char *fmt, ...);

#endif
