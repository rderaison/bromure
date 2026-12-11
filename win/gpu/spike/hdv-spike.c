// HDV feasibility spike: boot an HCS Linux VM with a user-mode emulated PCI
// device (FlexibleIov + HdvCreateDeviceInstance) and log what the guest does.
#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <computecore.h>
#include <hypervdevicevirtualization.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>
#include <objbase.h>

static void logf_(const char *fmt, ...) {
    va_list a; va_start(a, fmt); vfprintf(stderr, fmt, a); va_end(a); fflush(stderr);
}

static UINT32 cfg[1024];
static UINT32 bar0[1024];
static HRESULT CALLBACK d_init(PVOID c) { logf_("[dev] Initialize\n"); return S_OK; }
static void CALLBACK d_teardown(PVOID c) { logf_("[dev] Teardown\n"); }
static HRESULT CALLBACK d_setcfg(PVOID c, UINT32 n, const LPCWSTR *v) { logf_("[dev] SetConfiguration %u\n", n); for (UINT32 i=0;i<n;i++) logf_("   %ls\n", v[i]); return S_OK; }
static HRESULT CALLBACK d_details(PVOID c, PHDV_PCI_PNP_ID id, UINT32 nbars, UINT32 *bars) {
    logf_("[dev] GetDetails nbars=%u\n", nbars);
    id->VendorID = 0x1af4; id->DeviceID = 0x10f0; id->RevisionID = 1; id->ProgIf = 0;
    id->SubClass = 0x80; id->BaseClass = 0x03; id->SubVendorID = 0x1af4; id->SubSystemID = 0x1100;
    for (UINT32 i=0;i<nbars;i++) bars[i] = 0;
    bars[0] = 0xfffff000; // 4 KiB 32-bit memory BAR
    return S_OK;
}
static HRESULT CALLBACK d_start(PVOID c) { logf_("[dev] Start\n"); return S_OK; }
static void CALLBACK d_stop(PVOID c) { logf_("[dev] Stop\n"); }
static HRESULT CALLBACK d_rcfg(PVOID c, UINT32 off, UINT32 *v) { *v = (off/4 < 1024) ? cfg[off/4] : 0; logf_("[dev] cfg read %03x -> %08x\n", off, *v); return S_OK; }
static HRESULT CALLBACK d_wcfg(PVOID c, UINT32 off, UINT32 v) { logf_("[dev] cfg write %03x <- %08x\n", off, v); if (off/4 < 1024) cfg[off/4] = v; return S_OK; }
static HRESULT CALLBACK d_rmem(PVOID c, HDV_PCI_BAR_SELECTOR b, UINT64 off, UINT64 len, BYTE *v) {
    memset(v, 0, len); if (off + len <= sizeof bar0) memcpy(v, (BYTE*)bar0 + off, len);
    logf_("[dev] mmio read bar%d +%llx len %llu\n", b, off, len); return S_OK; }
static HRESULT CALLBACK d_wmem(PVOID c, HDV_PCI_BAR_SELECTOR b, UINT64 off, UINT64 len, const BYTE *v) {
    if (off + len <= sizeof bar0) memcpy((BYTE*)bar0 + off, v, len);
    logf_("[dev] mmio write bar%d +%llx len %llu\n", b, off, len); return S_OK; }

static HDV_PCI_DEVICE_INTERFACE iface = { HdvPciDeviceInterfaceVersion1, d_init, d_teardown, d_setcfg, d_details,
    d_start, d_stop, d_rcfg, d_wcfg, d_rmem, d_wmem };

static wchar_t *readall(const char *path) {
    FILE *f = fopen(path, "rb"); if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    char *b = malloc(n + 1); fread(b, 1, n, f); b[n] = 0; fclose(f);
    wchar_t *w = malloc((n + 1) * sizeof(wchar_t)); MultiByteToWideChar(CP_UTF8, 0, b, -1, w, n + 1); return w;
}

static DWORD WINAPI console(LPVOID p) {
    const wchar_t *name = p; HANDLE h = INVALID_HANDLE_VALUE;
    for (int i = 0; i < 400 && h == INVALID_HANDLE_VALUE; i++) { h = CreateFileW(name, GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL); if (h == INVALID_HANDLE_VALUE) Sleep(25); }
    if (h == INVALID_HANDLE_VALUE) { logf_("no console pipe\n"); return 0; }
    char buf[4096]; DWORD n;
    while (ReadFile(h, buf, sizeof buf, &n, NULL) && n) fwrite(buf, 1, n, stdout), fflush(stdout);
    return 0;
}

static void check(const char *what, HRESULT hr, HCS_OPERATION op) {
    PWSTR res = NULL;
    if (op) { hr = HcsWaitForOperationResult(op, INFINITE, &res); }
    logf_("%s: hr=%08lx %ls\n", what, hr, res ? res : L"");
    if (FAILED(hr)) exit(1);
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: hdv-spike <hcs.json> <system-id> <seconds> [grant paths...]\n"); return 2; }
    wchar_t *doc = readall(argv[1]);
    wchar_t id[256]; MultiByteToWideChar(CP_UTF8, 0, argv[2], -1, id, 256);
    for (int i = 4; i < argc; i++) { wchar_t p[1024]; MultiByteToWideChar(CP_UTF8, 0, argv[i], -1, p, 1024); HRESULT hr = HcsGrantVmAccess(id, p); logf_("grant %s: %08lx\n", argv[i], hr); }
    HCS_SYSTEM sys = NULL; HCS_OPERATION op = HcsCreateOperation(NULL, NULL);
    HRESULT hr = HcsCreateComputeSystem(id, doc, op, NULL, &sys);
    check("create", hr, op); HcsCloseOperation(op);
    HDV_HOST host = NULL;
    hr = HdvInitializeDeviceHost(sys, &host); logf_("HdvInitializeDeviceHost: %08lx\n", hr); if (FAILED(hr)) goto out;
    GUID cls, inst;
    CLSIDFromString(L"{6f5a2b1e-3c4d-4e5f-8a9b-0c1d2e3f4a5b}", &cls);
    CLSIDFromString(L"{11111111-2222-3333-4444-555555555555}", &inst);
    HDV_DEVICE dev = NULL;
    cfg[0] = 0x10f01af4;
    hr = HdvCreateDeviceInstance(host, HdvDeviceTypePCI, &cls, &inst, &iface, NULL, &dev); logf_("HdvCreateDeviceInstance: %08lx\n", hr); if (FAILED(hr)) goto out;
    {
        wchar_t pipe[300]; swprintf(pipe, 300, L"\\\\.\\pipe\\hdvspike-com1");
        CreateThread(NULL, 0, console, pipe, 0, NULL);
        op = HcsCreateOperation(NULL, NULL); hr = HcsStartComputeSystem(sys, op, NULL); check("start", hr, op); HcsCloseOperation(op);
        Sleep(atoi(argv[3]) * 1000);
    }
out:
    op = HcsCreateOperation(NULL, NULL); hr = HcsTerminateComputeSystem(sys, op, NULL); check("terminate", hr, op);
    return 0;
}
