// The Windows platform's C surface for ACWindows: the Host Compute Service
// (computecore: VMs), its storage helpers (computestorage), virtual disks
// (virtdisk: VHD/VHDX differencing disks, the APFS-clone analogue), and
// Hyper-V sockets (AF_HYPERV: the vsock analogue).
#ifndef CWINPLATFORM_H
#define CWINPLATFORM_H
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <objbase.h>
#include <computecore.h>
#include <computestorage.h>
#include <virtdisk.h>
#include <stdint.h>

// hvsocket.h isn't in every SDK: its two definitions.
#define BROMURE_AF_HYPERV 34
#define BROMURE_HV_PROTOCOL_RAW 1
typedef struct BROMURE_SOCKADDR_HV {
    ADDRESS_FAMILY Family;
    USHORT Reserved;
    GUID VmId;
    GUID ServiceId;
} BROMURE_SOCKADDR_HV;

// afunix.h's sockaddr_un (AF_UNIX streams, Windows 10 1803+).
#define BROMURE_UNIX_PATH_MAX 108
typedef struct BROMURE_SOCKADDR_UN {
    ADDRESS_FAMILY sun_family;
    char sun_path[BROMURE_UNIX_PATH_MAX];
} BROMURE_SOCKADDR_UN;

// GUID helpers (Swift can't call the macros).
int bromure_guid_parse(const char *text, GUID *out);
void bromure_guid_format(const GUID *g, char out[37]);


// Virtual disks (vhd.c).
// Appends a fixed-VHD footer to a raw disk image (a multiple of 512 bytes),
// making it a VHD Hyper-V attaches: the data isn't touched or copied.
// 0, or a Win32 error.
DWORD bromure_vhd_make_fixed(const wchar_t *path);
// Whether `path` already ends with a VHD footer.
int bromure_vhd_has_footer(const wchar_t *path);
// Creates `child` (.vhdx) as a differencing disk of `parent` (.vhd/.vhdx).
// 0, or a Win32 error.
DWORD bromure_vhd_create_differencing(const wchar_t *child, const wchar_t *parent);
// Creates `path` (.vhdx) as an empty dynamic disk of `bytes`. 0 or a Win32 error.
DWORD bromure_vhd_create_dynamic(const wchar_t *path, unsigned long long bytes);
// A differencing disk's recorded parent locations into `out` (`chars` wide
// characters): NUL-separated, ended by an empty one. 0, or a Win32 error
// (a disk with no parent: ERROR_VHD_INVALID_TYPE or similar).
DWORD bromure_vhd_parent(const wchar_t *path, wchar_t *out, DWORD chars);

// image.c: a favicon (any format WIC reads; untrusted bytes, at most
// 4 MiB) as a premultiplied 32-bit top-down DIB of size x size, or NULL.
HBITMAP bromure_decode_icon(const unsigned char *data, unsigned int len, int size);

// draw.c: anti-aliased shapes (GDI+) for the browser's native chrome.
// Colors are 0xAARRGGBB. A rounded rectangle (radius r; a border when
// border > 0), and a tab: rounded top corners and feet that curve out into
// what's below it (Edge's and Chromium's tab shape).
void bromure_fill_round_rect(HDC dc, float x, float y, float w, float h, float r, unsigned argb,
                             unsigned border_argb, float border);
void bromure_fill_tab(HDC dc, float x, float y, float w, float h, float r, unsigned argb);

// init.c: start-up (the CRT's invalid-parameter handler).
int bromure_startup_linked(void);
int bromure_crt_fd_for_handle_dup(unsigned long long h);
#endif
