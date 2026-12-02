# Bromure (web) on Windows — port plan and status

Branch `wt/windows-browser-port`, off `wt/windows-server-port` (the headless
`bromure-ac` server on HCS, `WINDOWS_PORT_PLAN.md`). Goal: the browser's
disposable sessions on Windows, with an x86 guest image built locally and an
accelerated graphics path equivalent to macOS's (macOS 27: a custom Virtio GPU
with virglrenderer on ANGLE/Metal; `tools/gpu/README.md`).

## Status (2026-12-02)

Working end to end on an Intel Core Ultra 7 / Windows 11 host, each piece
checked on the real window or the guest's behaviour:

| | |
|---|---|
| Image | `bromure-browser image build`: the amd64 browser image, built locally in about 6 minutes, from the same `vm-setup/setup.sh` as macOS (patched Mesa VirGL included) |
| App | `bromure-browser` (no subcommand; `--profile NAME`): browser windows, one disposable VM each; a VM kept booted for the next window (Chromium on screen 0.6 s after a window opens; 7.3 s from a cold boot); New window from the "..." menu, the system menu, Ctrl+N or Ctrl+Alt+Shift+N. A GUI program (its command line still prints in a terminal); it stays in the notification area with no window open (macOS: the Dock), and a second launch opens its window in the running one. The first run builds the browser image if there's none (from Bromure AC's image) |
| Native tabs | Edge's look (light and dark with the system): tabs in the title bar, Edge's caption buttons (snap layouts), the profile's avatar, tab actions, a pill address field (Edge's suggestion list under it as you type: history and favorites) whose lock opens Windows' certificate dialog on the site's chain, and "...": new tab/window, History, Favorites, Downloads, Print (the page as a PDF, to Windows' PDF handler), the profile's settings |
| Profiles | macOS's `Profile` model and files (`%LOCALAPPDATA%\bromure\profiles\<UUID>\profile.json`, the same layout and JSON). Each window runs one, shown as Edge shows its profile (an avatar at the left of the title bar, its name in the title). The guest's config is built from it as on macOS (`GuestConfig.swift`, a port of VMPool.applyConfig). A profile that keeps its data has a disk (`profile.vhdx`, 20 GB dynamic) attached as SCSI LUN 1, LUKS-encrypted when asked, its key protected with DPAPI (macOS: the Keychain) |
| Launch picker | macOS's LaunchPickerView before every session (launch, Ctrl+N, the tray's New window): the brand band with rings rippling out from the mark, the profiles (edit, New Profile...), the network, Open (`ui/picker.*`, `LaunchPicker.swift`) |
| Profile settings | macOS's ProfileSettingsView, category by category (General, Performance, Media, File Transfer, Host Isolation, Network Isolation, Privacy & Safety, Extensions, VPN & Ads, Enterprise, Advanced), its texts and rules, as a Windows 11 Settings page (Mica, cards, Fluent controls, light/dark, Windows' accent); files through Windows' Open dialog; the camera's effects with live previews (`ui/settings.*`, `ProfileSettingsWindow.swift`). Pages are WebView2 in native windows (`CWebView`, `WebWindow.swift`; the SDK from NuGet, `scripts/fetch-webview2.py`). Settings macOS has that Windows doesn't yet: Match Keyboard Layout, passkeys (Windows Hello would be webauthn.dll) and system passwords (no Windows equivalent), Allow Automation (no automation server), Session Recording (no host recorder/viewer), the camera/microphone/speaker choice (Windows' defaults), the network interface (no bridging): hidden until they exist |
| Downloads scan | VirusTotal (macOS's client): a download stays hidden until scanned; Block Threats / Block Unscannable Files delete it, with a notification |
| Network isolation | macOS's NetworkFilter rules on every VM frame between the switch and the uplink (`NetworkIsolation.swift`): LAN isolation (private, link-local; the gateway and the profile's VPN server allowed), allowed outgoing ports (DNS always) |
| Graphics | a virtio-gpu emulated in the session process (HDV); 3D through VirGL in a sandboxed renderer process; scanouts shared as D3D11 textures and presented with a DXGI flip swap chain. WebGL Aquarium at 60 fps on the host GPU |
| Video decoding | H.264 decoded by the host GPU (macOS: VideoToolbox): virglrenderer's video backend on Media Foundation over a hardware D3D11 device (`gpu-worker/virgl_video_mf.c`, `patches/virglrenderer/003-video-windows.patch`), offered to the guest's VA-API (the same patched Mesa as macOS) |
| Sound | a virtio-snd emulated the same way, to WASAPI (paced by the real devices; it follows Windows' default device, and retries when there's none); the microphone as its input stream when enabled (off by default, as on macOS) |
| Input | keyboard and wheel (uinput agent, vsock 5822), pointer (the image's `pointer-agent.py`, 5821), live resize, Windows' display scale (in quarters: 1.25, 1.5, ...) |
| Native tabs (mechanics) | as on macOS (on by default): the window draws the tab strip (titles, favicons, close, new tab) and toolbar (back, forward, reload, address field) from the guest's `tab-agent.py` (vsock 5810), and crops Chromium's own (the guest's display is 86 CSS px taller than the view). The guest's Ctrl+T/W/L/R/[/]/N reach the host through Openbox, as macOS's ⌘ chords do |
| Clipboard | text, both ways, through the guest's spice-vdagentd (its port relayed over vsock 5823); off unless enabled, as on macOS |
| Files | downloads to `Downloads\Bromure` with a Mark of the Web; uploads through Windows' Open dialog when a page's file input opens (macOS's FilePickerBridge, port 5600), or dropped on the window (onto the page under the pointer); each direction off unless enabled, as on macOS |
| Camera | Media Foundation's source reader (YUYV at the session's size) for the image's webcam-agent / v4l2loopback (port 5400), only while Chrome has the camera open; off by default, as on macOS. `BROMURE_TEST_CAMERA=1`: a test pattern. macOS's quality levels and effects ("Camera...": the name and title, the city and its time, the logo) drawn over the frames, and its face swap: macOS's FaceSwapEngine in C over ONNX Runtime (`CFaceSwap`; Microsoft's NuGet package, pinned, `scripts/fetch-onnxruntime.py`), InsightFace's detector where macOS uses Vision, the same ArcFace and inswapper models (pinned SHA-256, downloaded when it's turned on) |
| Bridges | link sender (port 5300: "open in another profile" asks which), phishing analysis (5950, relayed to the analysis server) |
| Installer | `scripts/package-browser.sh VERSION`: a release build laid out with the Swift/MSVC runtimes, the renderer, gvproxy and vm-setup (`dist/bromure-browser-x64`), and `installer/BromureBrowser.nsi`'s setup: per machine, Start menu, turns Hyper-V on if needed and adds the user to Hyper-V Administrators. Bromure's icon is the program's resource (`assets/`) |
| Image download | the published image, in macOS's browser-catalog format on its own channel (`browser-images-amd64/`, domain separator `bromure-browser-amd64-img-catalog-v1`): the catalog verified against the pinned Sparkle Ed25519 key with macOS's rollback guard, each gzipped artifact's SHA-256 checked, the VHDX made non-sparse (virtdisk refuses sparse files), the image replaced whole. The first run offers it before building one; `bromure-browser image download`. `scripts/make-browser-catalog.py` stages and signs a baked image for the CDN (checked: its signature verifies in the app, a tampered catalog doesn't; a download from a local server boots) |
| Updates | as Bromure Client's (`web-client/electron/updater.ts`): a JSON feed (`BROMURE_BROWSER_UPDATE_FEED`), checked 2 minutes after start and every 12 hours and from the tray; the setup downloaded, its SHA-256 checked, and run only when Windows accepts its Authenticode signature and its signer is the one that signed the running copy (an unsigned or uninstalled copy doesn't update); the setup's `/UPDATE` waits for the app and opens it again as the user. `bromure-browser update --feed ...` tests it |
| Debugging | `BROMURE_DEBUG_CLAUDE=1`: the image's shell agent (5800) as on macOS; `run --guest-cmd CMD` runs a command in the guest and logs its output |
| Network | the AC server's switch and uplink (gvproxy) |

`bromure-browser run` opens one session with flags instead of settings
(`--virgl --clipboard --uploads --downloads --microphone --no-audio --url U`), plus test
hooks; `--snapshot file.bmp` writes the screen every 10 s.

## The graphics driver

HCS has no virtio-gpu and no custom-device API like macOS 27's
`VZCustomVirtioDevice`. It has the **Host Device Virtualization** API
(`hypervdevicevirtualization.h`, `vmdevicehost.dll`): a process can emulate a
PCI device for a compute system. The VM document names it
(`Devices.FlexibleIov.{instance}: {EmulatorId: <class>, HostingModel: "External"}`;
"ExternalRestricted" fails Initialize, "Internal" wants a registered COM
emulator), and `HdvInitializeDeviceHost` (once per VM) +
`HdvCreateDeviceInstance` (per device) between `HcsCreateComputeSystem` and
its start supply the callbacks. The guest sees each device on a Hyper-V
virtual PCI bus (`pci-hyperv`, in Ubuntu's modules-extra); the stock
`virtio-pci`, `virtio_gpu` and `virtio_snd` drivers bind to them. Two devices'
instance GUIDs must differ in their leading fields (vPCI takes the bus's
identity from them; otherwise the VM won't start, 0xC0350005).

`win/ACWindows/Sources/CVirtioGPU`:

| file | what |
|---|---|
| `vpci.c` | the virtio 1.x PCI transport: config-space capabilities, BAR0 (common cfg, ISR, device cfg, notify, MSI-X), split virtqueues through `HdvRead/WriteGuestMemory`, interrupts through `HdvDeliverGuestInterrupt`, a worker thread; requests a device may complete later |
| `vgpu.c`, `vgpu_cmd.c` | virtio-gpu: 2D resources (guest backing copied into host BGRA copies), scanouts, flushes, EDID, cursor |
| `vgpu_remote.c` | VirGL: the renderer worker's client. The worker never sees guest memory: this side reads the bytes a command needs (transfers, the transfers inside command streams) and sends copies, and writes back what the worker returns (`CVirtioGPUWire/include/vgpu_wire.h`) |
| `vgpu_present.c` | presentation: a keyed-mutex D3D11 texture shared with the worker (NT handle), drawn into a flip-model swap chain; 2D frames uploaded to it |
| `vsnd.c` | virtio-snd: an output stream (S16, 44.1/48 kHz) to WASAPI, and with the microphone an input stream from it (silence at the stream's rate when there's no device) |

`gpu-worker/main.c` is `bromure-gpu.exe`, the renderer (macOS: the renderer
XPC worker): virglrenderer on host OpenGL (WGL, core profile, one share
group), in an AppContainer with no capabilities (no network, none of the
user's files or devices; its directory is granted read and execute) and a
job object (killed with its parent; one process; no clipboard, other
processes' windows or system settings). Without an AppContainer it runs at
low integrity (`BROMURE_GPU_NO_APPCONTAINER=1` forces that). Frames
go GL → `WGL_NV_DX_interop2` (a private texture: this Intel driver refuses to
register shared keyed-mutex ones) → D3D11 copy into the shared texture. It's
plain C built by `scripts/build-gpu-worker.sh` (SwiftPM links its executables
with the Swift runtime), which `build.sh` runs with `bromure-browser`.

virglrenderer is built from source (`scripts/build-virgl.sh`, run by
`build-gpu-worker.sh`): upstream virglrenderer 1.3.0 and libepoxy 1.5.10 at
pinned commits, with MSYS2's two Windows patches (`patches/virglrenderer/`),
by MSYS2's UCRT64 gcc/meson/ninja (and python-yaml). Without MSYS2 (or with
`BROMURE_VIRGL_BINARIES=1`) it takes MSYS2's binaries of the same versions
(`scripts/fetch-virgl.py`, SHA-256 pinned in `scripts/virgl-packages.sha256`).
macOS's own patches (UTM's fork, ANGLE/Metal) don't apply to the WGL path.

Debugging: `BROMURE_VGPU_TRACE=1` (every control command and the transfers
inside VirGL submits), `BROMURE_GPU_NO_SANDBOX=1` (the worker at the user's
integrity), `BROMURE_KEEP_SESSION=1` (keep the run directory).

## Other pieces

- `BrowserImageBake.swift`: the installer VM is the agentic-coding image (it
  boots on HCS with networking); its `bromure.setup=` boot mode
  (HyperVBootAdapter) runs `setup.sh` onto a second SCSI disk through the
  bake's package proxy. `setup.sh` takes `DEB_ARCH` and `TARGET_DISK` (macOS
  defaults unchanged), uses apt when the installer isn't Alpine, labels the
  root file system, adds Hyper-V's storage drivers to the amd64 initramfs,
  probes the network with curl when there's no wget, and accepts a kernel
  that ships v4l2loopback (Ubuntu amd64 does).
- `BrowserBootAdapter.swift`: what Hyper-V lacks for the browser, carried in
  the appended initrd: the keyboard/wheel uinput agent (5822) and the SPICE
  agent port relay (5823). HyperVBootAdapter installs units from appended
  archives.
- `HcsMachine`: emulated devices (`addEmulatedDevice`), a per-VM initrd
  adapter, base images that are already VHDX.
- `Sources/bromure-browser`: `BrowserApp` (windows, warm VM, settings),
  `BrowserSession` (VM, network, devices, config, input), `BrowserWindow`
  (Win32: the frame with the native chrome, the guest's view as its child;
  DPI, drag and drop, clipboard listener), `TabLink` (macOS's TabBridge
  protocol), `SpiceClipboard`, `FileTransfer`. Favicons are decoded with WIC
  (`bromure_decode_icon`, CWinPlatform).
- `HcsMachine`'s VhdxCache prunes converted bases (and bakes' leftovers)
  that no workspace disk has as its parent, once per process; a base a
  running VM holds can't be deleted and stays.
- Display scale: the guest takes fractional scales (`config-agent.py`,
  `xinitrc`; the macOS-only shared-window code keeps whole ones), so a
  Windows host sends its own (`BROMURE_DISPLAY_SCALE` overrides it).

## Next

0. The settings macOS has that Windows doesn't yet (Profile settings, above).
1. ANGLE/D3D11 as virglrenderer's GL backend, for hosts whose OpenGL driver
   is poor.
2. A Windows build agent in CI, `windows-builder` (none exists: every
   pipeline runs on macosx-builder or kube-builder-a), for
   `Jenkinsfile.browser-windows`: the release build, signed with the
   ESIGNER_* credentials (SIGN), the setup and its feed to
   `dl.bromure.io/releases-browser-windows/` (PUSH_RELEASE), the amd64 image
   baked, signed with SPARKLE_PRIVATE_KEY and published to
   `browser-images-amd64/` (PUSH_IMAGE). Its header lists what the agent
   needs. Retiring the previous image's uuid (as the arm64 publisher does) is
   still to add.
3. A camera check on a host that has one (the effects and face swap ran
   on still pictures: `BROMURE_TEST_CAMERA=<image>`).
4. A microphone check on a host that has one (this one has no capture
   device: the input stream's fallback is what ran).
