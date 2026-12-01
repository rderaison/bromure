# Bromure Agentic Coding on Windows — port plan

Goal: the same headless `bromure-ac` server on Windows as on Linux (see `LINUX_PORT_PLAN.md`), at 1:1 parity with the Linux and macOS servers: workspaces in VMs on the same guest image, the MITM proxy, guardrails, the control plane, the SSH front door, P2P. The macOS app and the other clients manage it as they manage a Linux host.

It is a port of `linux/ACLinux`, not a rewrite: the Windows build compiles ACLinux's sources (and, through them, the macOS shared core) unchanged wherever possible, and replaces only the platform files. The C# app on the `windows` branch is a separate, older effort (an app, not this server).

## Decisions (2026-11-30)

- **Swift for Windows** (6.4.3, `winget install Swift.Toolchain`), one package: `win/ACWindows`.
- **Hyper-V Host Compute Service (HCS)** for VMs: `computecore.dll`, direct kernel boot (`LinuxKernelDirect`), no QEMU, no WHPX. A user in *Hyper-V Administrators* needs no elevation (`win/spike/hcs`: boot to init in 0.47 s, HvSocket both ways).
- **HvSocket** (AF_HYPERV) for vsock. The guest keeps plain AF_VSOCK (`hv_sock` transport).
- **Emulate Firecracker's contract, not the daemon's callers.** ACLinux talks to Firecracker through a small surface (`FirecrackerMachine`, the hybrid-vsock Unix sockets `<uds>_<port>` and `CONNECT <port>`). `HcsMachine` provides the same surface, relaying HvSocket to those Unix sockets, so GuestShell, the MITM listener, the AWS/MCP/token bridges and the rest of the daemon are shared as is.
- **A POSIX layer named `Glibc`** (`win/ACWindows/Sources/Glibc`). The shared sources `import Glibc` and use sockets as descriptors; this module gives them Linux's names and semantics over Winsock and the CRT, so they compile unchanged. The CRT's own POSIX names are hidden (`-D_CRT_DECLARE_NONSTDC_NAMES=0`) so these are the only ones in scope.
- **`BROMURE_LINUX` means "the headless server build"** in shared code; Windows defines it too, plus `BROMURE_WINDOWS` where behavior differs.

## The build (`win/ACWindows`)

| piece | what |
|---|---|
| `scripts/build.sh` | Finds the toolchain (`scripts/env.sh`), links the sources, vendors the patched dependencies, `swift build --build-system native -Xswiftc -use-ld=lld`. |
| `scripts/link-sources.py` + `sources.json` | Windows can't make symlinks without admin rights, so ACLinux's `_shared` symlinks are resolved and **hardlinked** into each target's `_linked/` (gitignored). A hardlink is the same file: shared code stays shared. A Windows file with the same name replaces the Linux one; `exclude` lists Linux files with no Windows counterpart yet. |
| `scripts/vendor-deps.py` + `patches/` | swift-nio-ssl 2.37.8 with a Windows patch (its Swift layer had no Windows branch), zlib 1.3.1 and brotli 1.1.0 from source (Linux links the system's). |
| `Glibc` | the POSIX layer (above). |
| `CACLinuxShims` | Linux's C shim header and `decode.c`, shared; `shims_win.c` implements the rest for Windows (locked memory, pipes) or fails with ENOSYS where the Swift caller is replaced. |
| `CWinPlatform` | HCS, virtdisk, HvSocket declarations. |
| `SandboxEngine`, `ACWindows`, `bromure-ac` | ACLinux's targets. `ACWindows` is imported as `ACLinux` by the shared executable and tests (`-module-alias`). |

Toolchain notes (all handled by `env.sh` / `build.sh`):
- SwiftPM 6.4's default build system ignores `INCLUDE` for C files; the native one doesn't.
- Git Bash's `/usr/bin/link` shadows MSVC's `link.exe`: link with lld.
- Dependencies are checked out with `core.symlinks=false`, then `materialize-symlinks.py` replaces the symlink text files.
- A Visual Studio without the C++ CRT (no `vcruntime.h`) can be completed without admin rights by `scripts/fetch-msvc-crt.py`, which fetches only the CRT packages from Microsoft's VS channel.
- swift-transformers (the prompt-injection detectors' tokenizers) doesn't build on Windows (swift-huggingface's file lock is POSIX-only); the detectors run their "model unavailable" path, as on Linux before onnxruntime.

## Subsystem map (Linux → Windows)

| subsystem | Linux | Windows |
|---|---|---|
| VM | Firecracker (`FirecrackerMachine`), memfd preinit page, boot templates | `HcsMachine`: an HCS compute system, `LinuxKernelDirect` boot of the bake's kernel and initrd, the same cmdline. Suspend/resume: `HcsSaveComputeSystem` / restore from the saved state. |
| Disks | raw sparse copy of the base image | the base as a fixed VHD (the raw image plus a 512-byte footer), the overlay a differencing VHDX (`CreateVirtualDisk` with a parent): the APFS-clone analogue. SCSI attachments. |
| vsock | hybrid vsock (`<uds>_<port>`) | HvSocket. `HcsMachine` listens on AF_HYPERV per daemon port (VmId = the system's RuntimeId, service id `port-facb-11e6-bd58-64006a7986d3`) and relays into the same Unix sockets; host→guest dials answer the `CONNECT` protocol. |
| Shared folders | virtiofsd | HCS Plan9 shares (vmcompute's own 9P server over HvSocket, port 564); `bromure-hv-shares` in the guest mounts each `9p` with `trans=fd` on a vsock connection (`HyperVBootAdapter`). |
| Guest NIC | Firecracker virtio-net on a datagram socketpair (`DgramPort`) | No virtio-net under HCS without HNS (which would bypass the switch). `bromure-hv-net` in the guest makes a TAP `eth0` with the VM's MAC and carries its frames on an HvSocket stream to host port 5899 (4-byte big-endian length each); `HvNetBridge` relays them to the VM's end of its switch port, the datagram socket Firecracker would hold. The switch is unchanged. MTU 1500. |
| Uplink | passt (`PasstUplink`) or tap + nftables | gvproxy v0.9.1 (gvisor-tap-vsock) as passt's analogue: `-listen-qemu` on a Unix socket in the runtime dir (passt's framing; its `-listen-stdio` is 2-byte little-endian), the daemon connects. |
| Secrets | the vault file + libsecret | the same vault, its key under DPAPI (`CryptProtectData`, user scope). |
| Service | systemd user unit, fd store, `sd_notify` | a per-user scheduled task / service wrapper; no fd store (the guests' agents re-dial). |
| Control socket | AF_UNIX, SO_PEERCRED | AF_UNIX (Windows 10 1803+), the peer's pid from `SIO_AF_UNIX_GETPEERPID`; the socket's directory ACL limits it to the user. |
| Processes | posix_spawn with inherited fds, pidfds | Foundation.Process (`ChildProcess`). |
| Accounts (multi-user, PAM) | PAM, per-user units | single-user first; multi-user later with `LogonUserW`. |

## Status (2026-12-01, evening)

- **Builds and links**: SandboxEngine, ACWindows (every ACLinux file but `FirecrackerMachine.swift`), `bromure-ac.exe`, `control-relay.exe`, `winposix-selftest.exe`, `tls-probe.exe`. The CLI is Linux's, verbatim.
- **The daemon runs**: its private runtime dir, the gvproxy uplink, control.sock, the SSH front door (the Mac's fat client connects), image install (gunzip to a raw image, then a dynamic VHDX).
- **VMs boot under HCS**: the real amd64 image, direct kernel boot with `HyperVBootAdapter`'s initrd hooks, a differencing VHDX over the base, home as its own VHDX, Plan9 shares, agentd over HvSocket, `workspaces exec`. A new workspace's first start is about 17 s.
- **Guest network**: DHCP from the uplink, DNS, HTTPS through the MITM (npm, GitHub, api.anthropic.com, `git ls-remote`; about 17 MB/s). The MITM trusts the Windows ROOT store (`patches/swift-nio-ssl.patch`: `WindowsCABundle.swift`; NIOSSL had no Windows default trust).
- **E2E** (`Tests/ac-e2e.mjs`, the Mac's fat client over the SSH tunnel, 2026-12-01): 171 passed, 2 failed, 8 skipped of 181, the browser-VM tests included (Linux's best: 172/1/8). Failing: 27.1 (environmental: this host's bromure.io points at staging) and 31.6 (the tmux index race Linux has too; e82361df isn't in linux-port). Skipped: 30.2-30.6 and 33.5-33.6, as always in remote-server mode.
- **SSH agents**: each workspace's in the daemon's process (`WindowsSSHAgent`: Windows' OpenSSH agent is one machine-wide service keeping keys in the registry); `ssh-add.exe` loads keys over its private pipe.

Fixed on the way: libdispatch on Windows never fires a read source on a listening socket, so `listen` re-points the descriptor at a pipe a watcher fills while a connection waits (`ListenWatch`); Landlock rules on 9p need their dentries pinned (`bromure_openshell.py`'s `_PINNED_9P`: `cache=none` makes a new inode per lookup); `ftruncate` grows a file sparse (NTFS otherwise writes the zeros: a 16 GiB home took minutes to convert), `close` on a socket never shuts it down (a socket handed to a child outlives the descriptor, as on Linux). Also: NIO's Windows send/writev/recv treated WSAEWOULDBLOCK as an error, so a full socket closed the channel (`patches/swift-nio.patch`; swift-nio is vendored); `fcntl(O_NONBLOCK)` on a pipe was a no-op, so a drained wake pipe blocked TCPFlow's reader; libdispatch's global pool is capped near the CPU count on Windows (no blocked-worker growth that fast), so long blocking I/O gets threads of its own (the bake proxy); TCPFlow retransmits (a lossy path stalled a flow).

Postinstall (`HyperVPostinstall.swift`): the downloaded image boots writable under HCS with `systemd.unit=bromure-hv-postinstall.target`; its service runs `postinstall.sh` live (`BROMURE_POSTINSTALL_LIVE`: root mounted again at /mnt, /run bound in, no final e2fsck) with the `setup` and `postinstall` 9p shares, then powers off; the disk goes to a VHDX and back (`Vhdx.extract`). The image's machine-id is kept and that boot's journal stays in memory.

Not done yet:
1. **Local bakes** (setup.sh from scratch): only Linux and macOS have the installer VM; Windows installs the prebuilt image and runs its postinstall steps itself (below).
2. Host-side disk operations on VHDX (fsck, checkpoints, clones, sizes, grow): the daemon edits `disk.raw`/`home.img`, the VM writes their VHDX copies.
3. Restart adoption and suspend/resume (`HcsSaveComputeSystem`), the SSH menu's PTY (ConPTY for `forkpty`), LAN publishing (SCM_RIGHTS), tokenizers, multi-user.
4. NIO on Windows: a failed IPv6 connect is sometimes reported only at the connect timeout (10051 should fail at once), which slows fallbacks when v6 is unroutable.
5. `stat`'s `st_blocks` reports the size, not the allocation.
6. Tests: `ACLinuxTests` compiled for Windows.

## Phases

1. **Build** — done: toolchain, dependencies (NIOPosix, NIOSSH, NIOSSL patched, swift-crypto, swift-certificates, Yams), the POSIX layer, the source linking.
2. **Compile the shared core on Windows** — done: SandboxEngine, then ACWindows with the Linux platform files excluded, stubbed, or replaced.
3. **VMs**: `HcsMachine` (lifecycle, disks, HvSocket relay, serial console), the guest kernel with Hyper-V drivers (vmbus, storvsc, hv_sock, 9p), `vm run / ls / exec / kill`.
4. **Network**: `bromure-vnet` in the guest, the HvSocket frame port, the gvproxy uplink.
5. **Control plane**: control.sock, the automation API, the SSH front door; the Mac's fat client connects.
6. **The rest** as on Linux: P2P, enrollment, Kubernetes, the detectors.

Every phase ends with the Linux test suite's portable tests passing on Windows (`ACLinuxTests` compiled into `ACWindowsTests`).
