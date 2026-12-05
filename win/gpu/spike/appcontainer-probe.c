// Probe: run a program (gl-probe.exe) in an AppContainer with no
// capabilities, its directory readable by the container, and show its output.
//   appcontainer-probe <exe>
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>
#include <userenv.h>
#include <stdio.h>

int wmain(int argc, wchar_t **argv)
{
    if (argc < 2) return 2;
    PSID sid = NULL;
    HRESULT hr = CreateAppContainerProfile(L"Bromure.GpuProbe", L"Bromure GPU probe", L"Bromure GPU probe", NULL, 0, &sid);
    if (hr == HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS)) hr = DeriveAppContainerSidFromAppContainerName(L"Bromure.GpuProbe", &sid);
    if (FAILED(hr)) { printf("profile: %08lx\n", hr); return 1; }
    // The exe's directory: read and execute for the container.
    wchar_t dir[MAX_PATH];
    wcscpy_s(dir, MAX_PATH, argv[1]);
    wchar_t *slash = wcsrchr(dir, L'\\');
    if (slash) *slash = 0;
    EXPLICIT_ACCESSW ea = {0};
    ea.grfAccessPermissions = GENERIC_READ | GENERIC_EXECUTE;
    ea.grfAccessMode = GRANT_ACCESS;
    ea.grfInheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT;
    ea.Trustee.TrusteeForm = TRUSTEE_IS_SID;
    ea.Trustee.TrusteeType = TRUSTEE_IS_WELL_KNOWN_GROUP;
    ea.Trustee.ptstrName = (LPWSTR)sid;
    PACL old = NULL, acl = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    GetNamedSecurityInfoW(dir, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, &old, NULL, &sd);
    SetEntriesInAclW(1, &ea, old, &acl);
    DWORD e = SetNamedSecurityInfoW(dir, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, acl, NULL);
    printf("grant %ls: %lu\n", dir, e);

    SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
    HANDLE r, w;
    CreatePipe(&r, &w, &sa, 0);
    SetHandleInformation(r, HANDLE_FLAG_INHERIT, 0);
    SECURITY_CAPABILITIES caps = {0};
    caps.AppContainerSid = sid;
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 2, 0, &size);
    LPPROC_THREAD_ATTRIBUTE_LIST attrs = HeapAlloc(GetProcessHeap(), 0, size);
    InitializeProcThreadAttributeList(attrs, 2, 0, &size);
    UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, &caps, sizeof caps, NULL, NULL);
    HANDLE inherit[1] = {w};
    UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherit, sizeof inherit, NULL, NULL);
    STARTUPINFOEXW si = {0};
    si.StartupInfo.cb = sizeof si;
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdOutput = w;
    si.StartupInfo.hStdError = w;
    si.lpAttributeList = attrs;
    PROCESS_INFORMATION pi;
    if (!CreateProcessW(argv[1], NULL, NULL, NULL, TRUE, EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW, NULL, dir,
                        &si.StartupInfo, &pi)) { printf("CreateProcess: %lu\n", GetLastError()); return 1; }
    CloseHandle(w);
    char buf[4096];
    DWORD n;
    while (ReadFile(r, buf, sizeof buf - 1, &n, NULL) && n) { buf[n] = 0; printf("%s", buf); }
    WaitForSingleObject(pi.hProcess, 10000);
    DWORD code = 0;
    GetExitCodeProcess(pi.hProcess, &code);
    printf("exit %lu\n", code);
    return 0;
}
