// The browser is a GUI program (no console window when it's opened from the
// Start menu); its command line (image build, run) still prints in the
// terminal it was started from: the parent's console, attached when output
// isn't redirected already.
//
// Started from Explorer, the Start menu or its installer (an update's
// relaunch), it has no console to attach and no standard output or error at
// all: Foundation's FileHandle.standardError then fails every write, and
// FileHandle.write(_:) fails fatally (the first session log line crashed the
// app a few seconds in). Fixing the handles in this process doesn't take:
// the C runtime and Foundation set theirs up from what the process was born
// with. So it starts itself again, at once, born with both pointing at
// %LOCALAPPDATA%\bromure\logs\bromure.log (the previous one kept as
// bromure.log.1 past 8 MB), and exits; the copy runs as a launch from a
// terminal does. BROMURE_STDIO_LOG in the copy's environment: no second
// relaunch.
#include <windows.h>
#include <stdio.h>
#include <wchar.h>
#include "bromure_console.h"

static int usable(HANDLE h) {
    return h && h != INVALID_HANDLE_VALUE && GetFileType(h) != FILE_TYPE_UNKNOWN;
}

// Returns only when the relaunch didn't happen (this process goes on).
static void relaunch_with_log(void) {
    wchar_t mark[4];
    if (GetEnvironmentVariableW(L"BROMURE_STDIO_LOG", mark, 4)) return;  // the relaunched copy
    wchar_t base[MAX_PATH], dir[MAX_PATH], path[MAX_PATH], old[MAX_PATH], exe[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", base, MAX_PATH);
    if (!n || n >= MAX_PATH) return;
    if (swprintf(dir, MAX_PATH, L"%ls\\bromure", base) < 0) return;
    CreateDirectoryW(dir, NULL);
    if (swprintf(dir, MAX_PATH, L"%ls\\bromure\\logs", base) < 0) return;
    CreateDirectoryW(dir, NULL);
    if (swprintf(path, MAX_PATH, L"%ls\\bromure.log", dir) < 0) return;
    WIN32_FILE_ATTRIBUTE_DATA a;
    if (GetFileAttributesExW(path, GetFileExInfoStandard, &a) && (a.nFileSizeHigh || a.nFileSizeLow > (8u << 20))) {
        if (swprintf(old, MAX_PATH, L"%ls.1", path) >= 0) MoveFileExW(path, old, MOVEFILE_REPLACE_EXISTING);
    }
    DWORD len = GetModuleFileNameW(NULL, exe, MAX_PATH);
    if (!len || len >= MAX_PATH) return;

    SECURITY_ATTRIBUTES inherit = { sizeof inherit, NULL, TRUE };
    // Write access at the end (not FILE_APPEND_DATA alone, which writers
    // that also query or move the file pointer refuse).
    HANDLE log = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
                             OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (log == INVALID_HANDLE_VALUE) return;
    LARGE_INTEGER zero = { 0 };
    SetFilePointerEx(log, zero, NULL, FILE_END);
    HANDLE nul = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, OPEN_EXISTING, 0, NULL);
    SYSTEMTIME t;
    GetLocalTime(&t);
    char line[128];
    int k = snprintf(line, sizeof line, "--- Bromure started %04d-%02d-%02d %02d:%02d:%02d ---\r\n", t.wYear, t.wMonth,
                     t.wDay, t.wHour, t.wMinute, t.wSecond);
    DWORD w;
    if (k > 0) WriteFile(log, line, (DWORD)k, &w, NULL);

    STARTUPINFOW si = { sizeof si };
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = nul != INVALID_HANDLE_VALUE ? nul : NULL;
    si.hStdOutput = log;
    si.hStdError = log;
    PROCESS_INFORMATION pi;
    SetEnvironmentVariableW(L"BROMURE_STDIO_LOG", L"1");
    BOOL ok = CreateProcessW(exe, GetCommandLineW(), NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi);
    SetEnvironmentVariableW(L"BROMURE_STDIO_LOG", NULL);
    CloseHandle(log);
    if (nul != INVALID_HANDLE_VALUE) CloseHandle(nul);
    if (!ok) return;  // this process goes on, as before
    // Our own app's foreground right (an Explorer launch's) to the copy.
    AllowSetForegroundWindow(pi.dwProcessId);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    ExitProcess(0);
}

void bromure_console_for_cli(void) {
    if (usable(GetStdHandle(STD_OUTPUT_HANDLE)) && usable(GetStdHandle(STD_ERROR_HANDLE))) return;  // files, pipes
    if (!AttachConsole(ATTACH_PARENT_PROCESS)) {  // started from Explorer: nowhere to print
        relaunch_with_log();
        return;
    }
    FILE *f;
    freopen_s(&f, "CONOUT$", "w", stdout);
    freopen_s(&f, "CONOUT$", "w", stderr);
    freopen_s(&f, "CONIN$", "r", stdin);
}
