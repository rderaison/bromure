#include "CWinPlatform.h"
#include <stdio.h>

// "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx", braces optional. 0 on success.
int bromure_guid_parse(const char *text, GUID *out) {
    unsigned long d1; unsigned int d2, d3, b[8];
    const char *s = text[0] == '{' ? text + 1 : text;
    if (sscanf_s(s, "%8lx-%4x-%4x-%2x%2x-%2x%2x%2x%2x%2x%2x", &d1, &d2, &d3,
                 &b[0], &b[1], &b[2], &b[3], &b[4], &b[5], &b[6], &b[7]) != 11) return -1;
    out->Data1 = d1; out->Data2 = (unsigned short)d2; out->Data3 = (unsigned short)d3;
    for (int i = 0; i < 8; i++) out->Data4[i] = (unsigned char)b[i];
    return 0;
}

void bromure_guid_format(const GUID *g, char out[37]) {
    snprintf(out, 37, "%08lx-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x",
             g->Data1, g->Data2, g->Data3, g->Data4[0], g->Data4[1], g->Data4[2], g->Data4[3],
             g->Data4[4], g->Data4[5], g->Data4[6], g->Data4[7]);
}

// Test helper: a CRT descriptor holding a duplicate of handle `h`.
#include <io.h>
int bromure_crt_fd_for_handle_dup(unsigned long long h) {
    HANDLE dup = NULL;
    if (!DuplicateHandle(GetCurrentProcess(), (HANDLE)(uintptr_t)h, GetCurrentProcess(), &dup, 0, FALSE, DUPLICATE_SAME_ACCESS)) return -1;
    return _open_osfhandle((intptr_t)dup, 0);
}
