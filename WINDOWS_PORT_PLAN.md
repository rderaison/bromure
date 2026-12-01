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
| Shared folders | virtiofsd | HCS Plan9 shares (vmcompute's own 9P server over HvSocket); the guest mounts `9p` with `trans=fd` on a vsock connection. |
| Guest NIC | Firecracker virtio-net on a datagram socketpair (`DgramPort`) | No virtio-net under HCS without HNS (which would bypass the switch). A guest agent (`bromure-vnet`) bridges a TAP to an HvSocket stream with 4-byte length framing (passt's), and the host side is a `FramePort` over it. The switch is unchanged. |
| Uplink | passt (`PasstUplink`) or tap + nftables | a userspace NAT on the same framing: gvproxy (gvisor-tap-vsock, `-listen-qemu`) as passt's analogue. |
| Secrets | the vault file + libsecret | the same vault, its key under DPAPI (`CryptProtectData`, user scope). |
| Service | systemd user unit, fd store, `sd_notify` | a per-user scheduled task / service wrapper; no fd store (the guests' agents re-dial). |
| Control socket | AF_UNIX, SO_PEERCRED | AF_UNIX (Windows 10 1803+), the peer's pid from `SIO_AF_UNIX_GETPEERPID`; the socket's directory ACL limits it to the user. |
| Processes | posix_spawn with inherited fds, pidfds | Foundation.Process (`ChildProcess`). |
| Accounts (multi-user, PAM) | PAM, per-user units | single-user first; multi-user later with `LogonUserW`. |

## Status (2026-12-01)

- **The whole server builds and links on Windows**: SandboxEngine (49 shared files), ACWindows (431 shared files: every ACLinux file but `FirecrackerMachine.swift`, plus the macOS shared core), `bromure-ac.exe`. Its CLI is Linux's, verbatim.
- **The daemon starts**: its lock, its runtime directory (`%LOCALAPPDATA%\bromure-ac`, made private by `SecureDir`'s ACL check), then its uplink.
- **Shared-source changes, all small and no-ops elsewhere:** `|| os(Windows)` at the six `os(Linux)` tests that mean "the Glibc platform", a Windows user agent, `fdClose` for `Foundation.close`, explicit `Int(...)` on one timespec, Windows defaults in `DaemonConfig.fromEnvironment`, gvproxy as the uplink binary in `PasstUplink.Config`, `bundledHelper`'s own-path lookup, `acl_ort.c`'s DLL name and wide model path, `ProcFS`'s `Glibc.read`.
- **Measured** (`win/spike/hcs`): HCS boot to init 0.47 s; HvSocket both ways; a differencing VHDX over a dynamic VHDX attaches non-elevated (sda at 0.1 s). Hyper-V refuses sparse files as disks and as conversion sources (0xC03A001A), hence `Vhdx.swift`.
- **The POSIX layer passes its self-test** (`winposix-selftest`): files, rename-over, stat, socketpair, send/recv, poll.

Not done yet, in order:
1. **Uplink**: gvproxy v0.9.1 (`gvproxy-windows.exe`, sha256 67d39fd2…71dc) is wired in passt's place (`-listen-stdio` on the same socket as passt's `--fd 0`) but hasn't run: confirm its stdio framing is passt's (4-byte big-endian length) and that its DHCP doesn't answer the switch's VMs. A daemon without it stops at the uplink.
2. **A real boot**: the amd64 image (`bromure-ac image install`), its kernel under `LinuxKernelDirect`, `/dev/vdX` → `/dev/sdX` in the guest (setup.sh and postinstall.sh name vda), the hv_sock/hv_storvsc modules in its initramfs, a TAP↔HvSocket bridge in the guest for its NIC (`bromure-vnet`).
3. **Host-side disk operations on VHDX**: the daemon edits and measures `disk.raw`/`home.img` (machine-id, fsck, checkpoints, clones, sizes, grow); on Windows the VM writes their VHDX copies. Each needs a VHDX-aware path.
4. **Restart adoption** (VMs end with the daemon), **Plan9 shares** (virtiofsd's), **the SSH menu's PTY** (ConPTY for `forkpty`), **LAN publishing** (SCM_RIGHTS), the **tokenizers** (a tokenizer.json implementation; the detectors run their model-unavailable path), **multi-user** (PAM → LogonUserW).
5. **Tests**: `ACLinuxTests` compiled for Windows.

## Phases

1. **Build** — done: toolchain, dependencies (NIOPosix, NIOSSH, NIOSSL patched, swift-crypto, swift-certificates, Yams), the POSIX layer, the source linking.
2. **Compile the shared core on Windows** — done: SandboxEngine, then ACWindows with the Linux platform files excluded, stubbed, or replaced.
3. **VMs**: `HcsMachine` (lifecycle, disks, HvSocket relay, serial console), the guest kernel with Hyper-V drivers (vmbus, storvsc, hv_sock, 9p), `vm run / ls / exec / kill`.
4. **Network**: `bromure-vnet` in the guest, the HvSocket frame port, the gvproxy uplink.
5. **Control plane**: control.sock, the automation API, the SSH front door; the Mac's fat client connects.
6. **The rest** as on Linux: P2P, enrollment, Kubernetes, the detectors.

Every phase ends with the Linux test suite's portable tests passing on Windows (`ACLinuxTests` compiled into `ACWindowsTests`).
