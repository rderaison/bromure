// The Windows build of CACLinuxShims: Linux's header, linked from
// linux/ACLinux/Sources/CACLinuxShims by scripts/link-sources.py, so both
// builds declare one API. shims_win.c implements it for Windows; decode.c
// (zlib and brotli, vendored here as CZlib and CBrotliDec) is shared.
#ifndef ACL_WINDOWS_H
#define ACL_WINDOWS_H
#include "../_linked/include/CACLinuxShims.h"
#endif
