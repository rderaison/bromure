#ifndef CACLINUXSHIMS_H
#define CACLINUXSHIMS_H
#include <stdint.h>


/// Attaches to the tap `name` (IFF_TAP | IFF_NO_PI): one Ethernet frame per
/// read()/write(). A persistent tap owned by the caller needs no privilege.
/// Returns the fd (O_CLOEXEC), or -errno.
int acl_tap_open(const char *name);

/// posix_spawn `path` with `argv` (NULL-terminated) and the current
/// environment; the child's stdin/stdout/stderr are `in_fd`/`out_fd`/`err_fd`
/// (-1: /dev/null), every other descriptor is closed, the signal mask and
/// dispositions are reset. Returns 0 and the pid, or an errno.
int acl_spawn(const char *path, char *const argv[], int in_fd, int out_fd, int err_fd, int *pid_out);

/// acl_spawn, and `extra[i]` (up to 64) become the child's descriptor 3 + i;
/// everything above them is closed.
int acl_spawn_fds(const char *path, char *const argv[], int in_fd, int out_fd, int err_fd,
                  const int *extra, int nextra, int *pid_out);

/// Blocks until `pid` has exited, WITHOUT reaping it (waitid WNOWAIT): the
/// zombie keeps the pid reserved, so it can't be recycled until acl_reap.
/// Returns the exit status, or 128 + signal, or -1.
int acl_wait_exited(int pid);

/// Reaps an exited child (after acl_wait_exited).
void acl_reap(int pid);

#include <stddef.h>

/// struct ucred's layout (SO_PEERCRED), without needing _GNU_SOURCE in Swift.
typedef struct { int32_t pid; uint32_t uid; uint32_t gid; } acl_ucred;

/// Page-aligned, zeroed memory for key material: mlock'ed (best effort; see
/// *locked) and excluded from core dumps (MADV_DONTDUMP). NULL on failure.
void *acl_secure_alloc(size_t len, int *locked);

/// Zeroes (explicit_bzero), unlocks and frees acl_secure_alloc memory.
void acl_secure_free(void *p, size_t len);

/// prctl(PR_SET_DUMPABLE, 0): no core dumps, no same-user ptrace or
/// /proc/<pid>/mem. Returns 0, or -errno.
int acl_set_nondumpable(void);

/// pipe2(fds, O_CLOEXEC). Returns 0, or -errno.
int acl_pipe_cloexec(int fds[2]);
/// 1 if `path` (followed) carries a POSIX access ACL, 0 if not, -errno on
/// another error (an image file's trust check).
int acl_has_access_acl(const char *path);

/// accept4(fd, NULL, NULL, SOCK_CLOEXEC): no spawned child inherits the
/// connection. Returns the descriptor, or -errno.
int acl_accept_cloexec(int fd);

/// sd_notify(3) without libsystemd: sends `state` (e.g. "READY=1") as one
/// datagram to $NOTIFY_SOCKET (path or @abstract). 1 if sent, 0 if there's
/// no NOTIFY_SOCKET (not under systemd), or -errno.
int acl_sd_notify(const char *state);

/// sd_notify with descriptors attached (SCM_RIGHTS): `FDSTORE=1\nFDNAME=…`
/// puts them in the service manager's fd store. 0 without NOTIFY_SOCKET,
/// 1 when sent, -errno on failure.
int acl_sd_notify_fds(const char *state, const int *fds, int nfds);



/// Firecracker's hybrid vsock, host -> guest: connects to the VM's vsock Unix
/// socket `path`, sends `CONNECT <port>\n` and consumes the `OK <n>\n` reply.
/// Returns the stream (to the guest's `port`), or -errno.
int acl_hybrid_vsock_connect(const char *path, unsigned int port, int timeout_ms);

/// Unblocks SIGTERM and SIGINT in the calling thread's (and so the
/// process's future threads') mask: a parent that spawned us with them blocked
/// (Foundation's Process does) mustn't take away the graceful-stop path.
/// Returns 0, or -errno.
int acl_unblock_term_signals(void);

/// prctl(PR_GET_DUMPABLE).
int acl_get_dumpable(void);

/// mallopt(M_MMAP_THRESHOLD, bytes): blocks of `bytes` and over are mapped
/// on their own and unmapped when freed; fixed, glibc no longer raises it as
/// big blocks are freed. 1 when set (glibc), else 0.
int acl_set_mmap_threshold(int bytes);

/// pidfd_open(2): a descriptor that becomes readable when `pid` exits (-errno on failure).
int acl_pidfd_open(int pid);

/// openat2(2) of the directory `path` (absolute) with RESOLVE_NO_SYMLINKS
/// and RESOLVE_NO_MAGICLINKS: an O_PATH | O_DIRECTORY | O_CLOEXEC descriptor
/// of what that very spelling names now, never through a link (-errno on
/// failure). Where openat2 answers ENOSYS (before Linux 5.6, or under
/// systemd's RestrictSUIDSGID= seccomp filter, as bromure-ac@.service
/// runs), acl_open_dir_nofollow_walk instead.
int acl_open_dir_nofollow(const char *path);

/// The same, without openat2: from "/", one component at a time with
/// openat(O_PATH | O_DIRECTORY | O_NOFOLLOW) ("." skipped, ".." the real
/// parent, as openat2 takes it); a link anywhere is -ELOOP.
int acl_open_dir_nofollow_walk(const char *path);

/// pidfd_send_signal(2): signals the process the pidfd refers to, never a recycled pid.
int acl_pidfd_send_signal(int pidfd, int sig);

// --- boot templates (BootTemplate.swift, linux/preinit) ---
#include "bromure_preinit_params.h"

/// A memfd (O_CLOEXEC) holding a copy of the file `path`: a guest's memory,
/// started from a template's. Only the file's data is copied (it is sparse),
/// by up to `threads` threads. Returns the fd and its size, or -errno.
int acl_memfd_from_sparse(const char *path, int threads, uint64_t *size_out);

/// Copies a template's memory file `src` to `dst` (created; all-zero pages
/// become holes) and finds preinit's parameter page in it: the page that
/// starts with its magic, in state READY, with the highest counter (the
/// kernel may have left a stale copy behind). Returns 0 with the page's
/// offset, its version and the bytes of data kept; -ENOENT when there is
/// no such page; or -errno.
int acl_template_memory(const char *src, const char *dst, uint64_t *offset_out, uint32_t *version_out,
                        uint64_t *data_bytes_out);

/// Fills in the parameter page at `offset` of a guest's memory and tells
/// preinit to go (written last). `mac`: 6 bytes or NULL; `seed`: 64 random
/// bytes; `names`/`sectors`: the guest's disks, in order, with their real
/// sizes; `root`: a root= value, or "" for the command line's. 0 or -errno.
int acl_preinit_go(int memfd, uint64_t offset, uint32_t flags, uint64_t realtime_ns, const uint8_t *mac,
                   const uint8_t *seed, uint32_t ndisks, const char *const *names, const uint64_t *sectors,
                   const char *root);

/// The parameter page's state (BROMURE_PREINIT_READY, _HANDOFF, _FAILED), or -errno.
int64_t acl_preinit_state(int memfd, uint64_t offset);

/// preinit's version (BROMURE_PREINIT_VERSION) and its console line once ready.
uint32_t acl_preinit_version(void);
const char *acl_preinit_ready_line(void);

#endif

/// PAM authentication of `user` with `password` under `service` (an unknown
/// service falls back to PAM's "other"): pam_authenticate then pam_acct_mgmt.
/// libpam is dlopen'ed (libpam.so.0), so nothing links it. Returns 0 when
/// authenticated, a PAM error code (> 0) when not, -1 when PAM can't be loaded.
int acl_pam_check(const char *service, const char *user, const char *password);

// Content-coding decoders (decode.c): 0 and a malloc'd buffer the caller
// frees; -1 corrupt or truncated; -2 past `cap`.
int acl_inflate(const uint8_t *in, size_t n, int window_bits, size_t cap, uint8_t **out, size_t *out_len);
/* One raw-deflate stream (a permessage-deflate message), as macOS's decoder
   sees it: 0 once its final block is decoded (what follows isn't read);
   -3 truncated; -1 corrupt; -2 past `cap`. */
int acl_inflate_raw_message(const uint8_t *in, size_t n, size_t cap, uint8_t **out, size_t *out_len);
int acl_brotli_decode(const uint8_t *in, size_t n, size_t cap, uint8_t **out, size_t *out_len);
/* A permessage-deflate inflater (RFC 7692) kept across messages: its LZ77
   window carries over (context takeover) until reset. acl_ws_inflate
   decodes all of one message's bytes (the caller appends 00 00 FF FF):
   0 and a malloc'd buffer; -1 corrupt; -2 past `cap`. */
typedef struct acl_ws_inflater acl_ws_inflater;
acl_ws_inflater *acl_ws_inflater_new(void);
void acl_ws_inflater_free(acl_ws_inflater *z);
int acl_ws_inflater_reset(acl_ws_inflater *z);
int acl_ws_inflate(acl_ws_inflater *z, const uint8_t *in, size_t n, size_t cap, uint8_t **out, size_t *out_len);
/* Raw deflate (no zlib or gzip wrapper) of all of `in`, malloc'ed into *out. */
int acl_deflate_raw(const uint8_t *in, size_t n, uint8_t **out, size_t *out_len);
