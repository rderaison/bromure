// Windows implementations of CACLinuxShims (see include/acl_windows.h).
//
// Linux's process, descriptor and systemd plumbing (posix_spawn with
// inherited descriptors, pidfds, SCM_RIGHTS, sd_notify, the memfd preinit
// page, PAM) has no Windows counterpart at this level: the Swift files that
// use it are replaced on Windows (ChildProcess over Foundation.Process,
// HcsMachine for Firecracker, the Windows account check for PAM), and these
// entry points fail with ENOSYS so a missed caller fails loudly instead of
// misbehaving. Where Windows has the same thing (locked memory, pipes) it's
// implemented.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <errno.h>
#include <fcntl.h>
#include <io.h>
#include <stdint.h>
#include <string.h>
#include "acl_windows.h"

#define ACL_UNSUPPORTED() do { _set_errno(ENOSYS); return -1; } while (0)

int acl_tap_open(const char *name) { (void)name; ACL_UNSUPPORTED(); }

int acl_spawn(const char *path, char *const argv[], int in_fd, int out_fd, int err_fd, int *pid_out) {
    (void)path; (void)argv; (void)in_fd; (void)out_fd; (void)err_fd; (void)pid_out; ACL_UNSUPPORTED();
}
int acl_spawn_fds(const char *path, char *const argv[], int in_fd, int out_fd, int err_fd,
                  const int *extra, int nextra, int *pid_out) {
    (void)path; (void)argv; (void)in_fd; (void)out_fd; (void)err_fd; (void)extra; (void)nextra; (void)pid_out;
    ACL_UNSUPPORTED();
}
int acl_wait_exited(int pid) { (void)pid; ACL_UNSUPPORTED(); }
void acl_reap(int pid) { (void)pid; }

// Secrets' pages: committed, locked in the working set where the quota
// allows (`*locked` says), zeroed before release.
void *acl_secure_alloc(size_t len, int *locked) {
    if (len == 0) len = 1;
    void *p = VirtualAlloc(NULL, len, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!p) return NULL;
    int ok = VirtualLock(p, len) ? 1 : 0;
    if (locked) *locked = ok;
    return p;
}
void acl_secure_free(void *p, size_t len) {
    if (!p) return;
    if (len == 0) len = 1;
    SecureZeroMemory(p, len);
    VirtualUnlock(p, len);
    VirtualFree(p, 0, MEM_RELEASE);
}

// No core dumps of a user process unless WER is configured to take them;
// nothing to turn off.
int acl_set_nondumpable(void) { return 0; }
int acl_get_dumpable(void) { return 0; }

// A pipe whose ends a child doesn't inherit unless handed them.
int acl_pipe_cloexec(int fds[2]) { return _pipe(fds, 65536, _O_BINARY | _O_NOINHERIT); }

// NTFS ACLs aren't POSIX access ACLs; SecureDir checks them itself.
int acl_has_access_acl(const char *path) { (void)path; return 0; }

int acl_accept_cloexec(int fd) { (void)fd; ACL_UNSUPPORTED(); }

// No systemd: readiness and the fd store are the service wrapper's business.
int acl_sd_notify(const char *state) { (void)state; return 0; }
int acl_sd_notify_fds(const char *state, const int *fds, int nfds) { (void)state; (void)fds; (void)nfds; return 0; }

// Firecracker's hybrid vsock client: Windows dials guests over HvSocket
// (HcsMachine), never through this.
int acl_hybrid_vsock_connect(const char *path, unsigned int port, int timeout_ms) {
    (void)path; (void)port; (void)timeout_ms; return -ENOSYS;
}

int acl_unblock_term_signals(void) { return 0; }
int acl_pidfd_open(int pid) { (void)pid; ACL_UNSUPPORTED(); }
int acl_pidfd_send_signal(int pidfd, int sig) { (void)pidfd; (void)sig; ACL_UNSUPPORTED(); }

// The preinit page lives in a Firecracker memfd; HCS VMs boot without it.
int acl_memfd_from_sparse(const char *path, int threads, uint64_t *size_out) {
    (void)path; (void)threads; (void)size_out; ACL_UNSUPPORTED();
}
int acl_template_memory(const char *src, const char *dst, uint64_t *offset_out, uint32_t *version_out,
                        uint64_t *data_bytes_out) {
    (void)src; (void)dst; (void)offset_out; (void)version_out; (void)data_bytes_out; ACL_UNSUPPORTED();
}
int acl_preinit_go(int memfd, uint64_t offset, uint32_t flags, uint64_t realtime_ns, const uint8_t *mac,
                   const uint8_t *seed, uint32_t ndisks, const char *const *names, const uint64_t *sectors,
                   const char *root) {
    (void)memfd; (void)offset; (void)flags; (void)realtime_ns; (void)mac; (void)seed; (void)ndisks;
    (void)names; (void)sectors; (void)root; ACL_UNSUPPORTED();
}
int64_t acl_preinit_state(int memfd, uint64_t offset) { (void)memfd; (void)offset; _set_errno(ENOSYS); return -1; }
uint32_t acl_preinit_version(void) { return BROMURE_PREINIT_VERSION; }
const char *acl_preinit_ready_line(void) { return BROMURE_PREINIT_READY_LINE; }

// Windows accounts are checked with LogonUserW (Swift side), not PAM.
int acl_pam_check(const char *service, const char *user, const char *password) {
    (void)service; (void)user; (void)password; return -1;
}
