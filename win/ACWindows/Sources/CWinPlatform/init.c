// Process start-up for the Windows server (runs before main, from the CRT's
// initializer table).
//
// The CRT calls its "invalid parameter" handler on a bad argument to a CRT
// function (signal() with a signal it doesn't know, a closed descriptor to
// _close, ...), and the default handler ends the process. POSIX code expects
// such calls to fail with EINVAL or EBADF: the shared sources call
// signal(SIGPIPE, SIG_IGN), for one. A handler that returns makes the CRT
// function fail that way instead.
#include "CWinPlatform.h"
#include <stdlib.h>
#include <crtdbg.h>

static void __cdecl bromure_invalid_parameter(const wchar_t *expression, const wchar_t *function,
                                              const wchar_t *file, unsigned int line, uintptr_t reserved) {
    (void)expression; (void)function; (void)file; (void)line; (void)reserved;
}

static void __cdecl bromure_startup(void) {
    _set_invalid_parameter_handler(bromure_invalid_parameter);
    _set_thread_local_invalid_parameter_handler(bromure_invalid_parameter);
    _CrtSetReportMode(_CRT_ASSERT, 0);
}

#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) void(__cdecl *bromure_startup_entry)(void) = bromure_startup;
#pragma comment(linker, "/include:bromure_startup_entry")

int bromure_startup_linked(void) { return 1; }
