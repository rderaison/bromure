# Bromure (web) on Windows — port plan and status

Branch `wt/windows-browser-port`, off `wt/windows-server-port` (the headless
`bromure-ac` server on HCS, `WINDOWS_PORT_PLAN.md`). Goal: the browser's
disposable sessions on Windows, with an x86 guest image built locally and an
accelerated graphics path equivalent to macOS's (macOS 27: a custom Virtio GPU
with virglrenderer on ANGLE/Metal; `tools/gpu/README.md`).

## Status (2026-12-01)

Working end to end on an Intel Core Ultra 7 / Windows 11 host:

- **Image, built locally:** `bromure-browser image build` makes the amd64
  browser image in about 6 minutes (`%LOCALAPPDATA%\bromure\browser-image`:
  `base.vhdx`, `vmlinuz`, `initrd.img`), with the same `vm-setup/setup.sh` as
  macOS, including the patched Mesa VirGL stack (`gpu/build-guest-graphics.sh`).
- **Session:** `bromure-browser run [--virgl] [--url U]` boots it in an HCS VM
  and shows Chromium in a window. Network (the AC server's switch + uplink),
  claim-time config (config-agent on vsock 5000), keyboard, pointer, wheel and
  live resize work.
- **Graphics driver:** a virtio-gpu emulated in the host process (below). 2D
  shows the browser on Mesa's software renderer; `--virgl` runs Chromium's GL
  on the host GPU: WebGL Aquarium at 60 fps with 500 fish, Chromium in its
  own VirGL contexts.

## The graphics driver: a virtio-gpu over HDV

HCS has no virtio-gpu and no custom-device API like macOS 27's
`VZCustomVirtioDevice`. It has the **Host Device Virtualization** API
(`hypervdevicevirtualization.h`, `vmdevicehost.dll`): a process can emulate a
PCI device for a compute system. The VM document names it
(`Devices.FlexibleIov.{instance}: {EmulatorId: <class>, HostingModel: "External"}`;
"ExternalRestricted" fails Initialize, "Internal" wants a registered COM
emulator), and `HdvInitializeDeviceHost` + `HdvCreateDeviceInstance` between
`HcsCreateComputeSystem` and start supply its callbacks. The guest sees it on
a Hyper-V virtual PCI bus (`pci-hyperv`, in Ubuntu's modules-extra), and the
stock `virtio-pci` and `virtio_gpu` drivers bind to it.

`win/ACWindows/Sources/CVirtioGPU`:

| file | what |
|---|---|
| `vgpu.c` | virtio 1.x modern PCI transport: config-space capabilities, BAR0 (common cfg, ISR, device cfg, notify, MSI-X table and PBA), split virtqueues read and written with `HdvRead/WriteGuestMemory`, interrupts with `HdvDeliverGuestInterrupt`; a worker thread drains the control and cursor queues |
| `vgpu_cmd.c` | virtio-gpu 2D: resources with guest backing copied into host BGRA copies, scanouts, flushes, EDID, cursor |
| `vgpu_virgl.c` | VirGL: virglrenderer on host OpenGL (WGL, core profile, one share group); capsets, contexts, 3D resources, transfers, submits, fences; guest memory is never handed to the renderer (each 3D resource's backing is a host shadow synced on transfers, as the macOS worker's immutable copies) |

virglrenderer comes from MSYS2's UCRT64 build for now (`scripts/fetch-virgl.py`,
digests pinned in `scripts/virgl-packages.sha256`), loaded at run time from
`BROMURE_VIRGL_DIR` or beside the executable; without it the device offers 2D.

Debugging: `BROMURE_VGPU_TRACE=1` logs every control command and the transfers
inside VirGL submits; `run --snapshot <file.bmp>` writes the screen every 10 s.

## Other pieces

- `BrowserImageBake.swift`: the installer VM is the agentic-coding image (it
  already boots on HCS with networking), its `bromure.setup=` boot mode
  (HyperVBootAdapter) runs `setup.sh` onto a second SCSI disk, through the bake's
  package proxy. `setup.sh` takes `DEB_ARCH` and `TARGET_DISK` (macOS defaults
  unchanged), uses apt when the installer isn't Alpine, labels the root file
  system, adds Hyper-V's storage drivers to the amd64 initramfs, and accepts a
  kernel that ships v4l2loopback (Ubuntu amd64 does).
- `BrowserBootAdapter.swift`: keyboard and wheel over vsock 5822 into a uinput
  device (HCS VMs have no host-injectable keyboard); the pointer uses the
  image's `pointer-agent.py` (5821), the custom-GPU path's protocol on macOS.
- `HcsMachine`: emulated devices (`addEmulatedDevice`), a per-VM initrd adapter,
  and base images that are already VHDX.
- `bromure-browser` (`Sources/bromure-browser`): CLI, `BrowserSession` (VM,
  network, config, input), `BrowserWindow` (Win32, GDI presentation).

## Next

1. **Presentation without readback:** a 3D scanout is read back to the CPU on
   every flush and blitted with GDI. Present the scanout texture with GL (or
   D3D11 via WGL_NV_DX_interop) in the window, as macOS presents Metal textures.
2. **Renderer isolation:** run virglrenderer in a separate low-privilege
   process (AppContainer, no network or user files), as macOS's XPC worker,
   with the device forwarding immutable command copies to it.
3. **virglrenderer from source:** pinned and patched like the macOS recipe
   (and ANGLE/D3D11 as the alternative GL backend for hosts with poor GL drivers).
4. **The app:** profiles, the warm VM pool, session lifecycle, clipboard,
   file transfer, downloads, audio, webcam, HiDPI scaling, native chrome. The
   macOS UI is AppKit; Windows needs its own (Win32/WinUI).
5. **Published images:** an amd64 `browser-images/` catalog and the download
   path, instead of a local bake (which today needs the AC image installed).
6. Host-side fixes noticed on the way: the VhdxCache leaves a converted
   VHDX per AC image version (about 70 GB on this host); clean old ones.
