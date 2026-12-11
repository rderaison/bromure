// Virtual disks for the HCS VMs: the APFS-clone analogue (a workspace's
// system disk is a differencing VHDX over the read-only base).
#include "CWinPlatform.h"
#include <string.h>

static const GUID vendorMicrosoft = { 0xEC984AEC, 0xA0F9, 0x47e9, { 0x90, 0x1F, 0x71, 0x41, 0x5A, 0x66, 0x34, 0x5B } };

static void put32(unsigned char *p, unsigned int v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static void put64(unsigned char *p, unsigned long long v) { put32(p, (unsigned int)(v >> 32)); put32(p + 4, (unsigned int)v); }

// The VHD spec's CHS geometry for a disk of `sectors` 512-byte sectors.
static unsigned int geometry(unsigned long long sectors) {
    unsigned long long total = sectors > 65535ULL * 16 * 255 ? 65535ULL * 16 * 255 : sectors;
    unsigned int spt, heads;
    unsigned long long cth;
    if (total >= 65535ULL * 16 * 63) { spt = 255; heads = 16; cth = total / spt; }
    else {
        spt = 17; cth = total / spt;
        heads = (unsigned int)((cth + 1023) / 1024);
        if (heads < 4) heads = 4;
        if (cth >= (unsigned long long)heads * 1024 || heads > 16) { spt = 31; heads = 16; cth = total / spt; }
        if (cth >= (unsigned long long)heads * 1024) { spt = 63; heads = 16; cth = total / spt; }
    }
    unsigned int cyl = (unsigned int)(cth / heads);
    return (cyl << 16) | (heads << 8) | spt;
}

int bromure_vhd_has_footer(const wchar_t *path) {
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                           OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    LARGE_INTEGER size;
    int found = 0;
    if (GetFileSizeEx(h, &size) && size.QuadPart >= 512) {
        LARGE_INTEGER at; at.QuadPart = size.QuadPart - 512;
        unsigned char cookie[8]; DWORD got = 0;
        if (SetFilePointerEx(h, at, NULL, FILE_BEGIN) && ReadFile(h, cookie, 8, &got, NULL) && got == 8)
            found = memcmp(cookie, "conectix", 8) == 0;
    }
    CloseHandle(h);
    return found;
}

DWORD bromure_vhd_make_fixed(const wchar_t *path) {
    if (bromure_vhd_has_footer(path)) return 0;
    HANDLE h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) return GetLastError();
    LARGE_INTEGER size;
    if (!GetFileSizeEx(h, &size)) { DWORD e = GetLastError(); CloseHandle(h); return e; }
    if (size.QuadPart % 512) { CloseHandle(h); return ERROR_INVALID_PARAMETER; }
    unsigned char f[512];
    memset(f, 0, sizeof f);
    memcpy(f, "conectix", 8);
    put32(f + 8, 2);                       // features: reserved bit
    put32(f + 12, 0x00010000);             // format version
    put64(f + 16, 0xFFFFFFFFFFFFFFFFULL);  // data offset: none (fixed)
    put32(f + 24, 0);                      // timestamp
    memcpy(f + 28, "brmr", 4);             // creator application
    put32(f + 32, 0x00010000);             // creator version
    memcpy(f + 36, "Wi2k", 4);             // creator host OS
    put64(f + 40, (unsigned long long)size.QuadPart);
    put64(f + 48, (unsigned long long)size.QuadPart);
    put32(f + 56, geometry((unsigned long long)size.QuadPart / 512));
    put32(f + 60, 2);                      // disk type: fixed
    GUID id; CoCreateGuid(&id);
    memcpy(f + 68, &id, 16);
    unsigned int sum = 0;
    for (int i = 0; i < 512; i++) sum += f[i];
    put32(f + 64, ~sum);
    LARGE_INTEGER end; end.QuadPart = 0;
    DWORD put = 0;
    BOOL ok = SetFilePointerEx(h, end, NULL, FILE_END) && WriteFile(h, f, 512, &put, NULL) && put == 512;
    DWORD e = ok ? 0 : GetLastError();
    if (ok) FlushFileBuffers(h);
    CloseHandle(h);
    return e;
}

DWORD bromure_vhd_create_differencing(const wchar_t *child, const wchar_t *parent) {
    VIRTUAL_STORAGE_TYPE type = { VIRTUAL_STORAGE_TYPE_DEVICE_VHDX, vendorMicrosoft };
    CREATE_VIRTUAL_DISK_PARAMETERS p;
    memset(&p, 0, sizeof p);
    p.Version = CREATE_VIRTUAL_DISK_VERSION_2;
    p.Version2.ParentPath = parent;
    p.Version2.BlockSizeInBytes = 0;
    p.Version2.SectorSizeInBytes = 512;
    p.Version2.PhysicalSectorSizeInBytes = 4096;
    HANDLE h = NULL;
    DWORD e = CreateVirtualDisk(&type, child, VIRTUAL_DISK_ACCESS_NONE, NULL, CREATE_VIRTUAL_DISK_FLAG_NONE, 0, &p, NULL, &h);
    if (e == ERROR_SUCCESS) CloseHandle(h);
    return e;
}

DWORD bromure_vhd_create_dynamic(const wchar_t *path, unsigned long long bytes) {
    VIRTUAL_STORAGE_TYPE type = { VIRTUAL_STORAGE_TYPE_DEVICE_VHDX, vendorMicrosoft };
    CREATE_VIRTUAL_DISK_PARAMETERS p;
    memset(&p, 0, sizeof p);
    p.Version = CREATE_VIRTUAL_DISK_VERSION_2;
    p.Version2.MaximumSize = bytes;
    p.Version2.SectorSizeInBytes = 512;
    p.Version2.PhysicalSectorSizeInBytes = 4096;
    HANDLE h = NULL;
    DWORD e = CreateVirtualDisk(&type, path, VIRTUAL_DISK_ACCESS_NONE, NULL, CREATE_VIRTUAL_DISK_FLAG_NONE, 0, &p, NULL, &h);
    if (e == ERROR_SUCCESS) CloseHandle(h);
    return e;
}

DWORD bromure_vhd_parent(const wchar_t *path, wchar_t *out, DWORD chars) {
    VIRTUAL_STORAGE_TYPE type = {VIRTUAL_STORAGE_TYPE_DEVICE_UNKNOWN, {0}};
    OPEN_VIRTUAL_DISK_PARAMETERS params;
    memset(&params, 0, sizeof params);
    params.Version = OPEN_VIRTUAL_DISK_VERSION_2;
    params.Version2.GetInfoOnly = TRUE;
    HANDLE h = NULL;
    DWORD e = OpenVirtualDisk(&type, path, VIRTUAL_DISK_ACCESS_NONE, OPEN_VIRTUAL_DISK_FLAG_NO_PARENTS, &params, &h);
    if (e) return e;
    ULONG size = 8192;
    GET_VIRTUAL_DISK_INFO *info = (GET_VIRTUAL_DISK_INFO *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, size);
    if (!info) { CloseHandle(h); return ERROR_OUTOFMEMORY; }
    info->Version = GET_VIRTUAL_DISK_INFO_PARENT_LOCATION;
    e = GetVirtualDiskInformation(h, &size, info, NULL);
    if (!e) {
        // ParentLocationBuffer: one path when resolved, else every recorded
        // location (relative, absolute, volume), each NUL-terminated, the
        // list ended by an empty one. Copied whole, double-NUL terminated.
        const wchar_t *loc = info->ParentLocation.ParentLocationBuffer;
        size_t n = 0;
        if (info->ParentLocation.ParentResolved) n = wcslen(loc) + 1;
        else while (loc[n]) n += wcslen(loc + n) + 1;
        if (n + 1 > chars) e = ERROR_INSUFFICIENT_BUFFER;
        else { memcpy(out, loc, n * sizeof(wchar_t)); out[n] = 0; }
    }
    HeapFree(GetProcessHeap(), 0, info);
    CloseHandle(h);
    return e;
}
