// The browser is a GUI program (no console window when it's opened from the
// Start menu); its command line (image build, run) still prints in the
// terminal it was started from: the parent's console, attached when output
// isn't redirected already.
#include <windows.h>
#include <stdio.h>
#include "bromure_console.h"

void bromure_console_for_cli(void) {
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (out && out != INVALID_HANDLE_VALUE && GetFileType(out) != FILE_TYPE_UNKNOWN) return;  // a file or a pipe
    if (!AttachConsole(ATTACH_PARENT_PROCESS)) return;  // started from Explorer: nowhere to print
    FILE *f;
    freopen_s(&f, "CONOUT$", "w", stdout);
    freopen_s(&f, "CONOUT$", "w", stderr);
    freopen_s(&f, "CONIN$", "r", stdin);
}
