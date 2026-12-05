# HCS spike (2026-11-30)

Proves the Windows platform for the server, non-elevated (the user is in
Hyper-V Administrators): an HCS compute system with direct kernel boot,
HvSocket both ways, the serial console on a named pipe.

- `init.c`: a static guest init (build in WSL: `gcc -static -O2 -o init init.c`):
  connects to host port 5800 over AF_VSOCK, then echoes on 5801 and powers
  off when told `off`.
- `mkcpio.py init initrd.cpio`: a newc initrd holding it.
- `swift build` (with `../../ACWindows/scripts/env.sh` and `--build-system native
  -Xswiftc -use-ld=lld`), then `hcsspike.exe <initrd.cpio>`: boots WSL's kernel
  (`C:\Program Files\WSL\tools\kernel`) with it.

Measured on a Ryzen/Win11 26200 box:

| step | result |
|---|---|
| create + start | 0.19 s |
| guest init → host HvSocket connect (5800) | 0.47 s from create |
| host → guest connect (5801) + echo | works |
| guest `reboot(POWER_OFF)` | `Stopped: true, ExitType: GracefulExit` |

The HvSocket address of a compute system is its `RuntimeId` (from
`HcsGetComputeSystemProperties`), the service id for vsock port P is
`P-facb-11e6-bd58-64006a7986d3`, and `HvSocketConfig`'s default bind/connect
security descriptors in the VM document allow the host's sockets without
registry entries (which would need admin).
