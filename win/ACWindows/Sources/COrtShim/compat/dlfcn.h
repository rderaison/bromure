// dlopen for Windows, for the shared acl_ort.c (onnxruntime loaded at run
// time): LoadLibrary / GetProcAddress. Only this target sees it.
#ifndef BROMURE_COMPAT_DLFCN_H
#define BROMURE_COMPAT_DLFCN_H
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#define RTLD_NOW 2
#define RTLD_LOCAL 0
static __declspec(thread) char bromure_dlerror_buf[64];
static __declspec(thread) int bromure_dlerror_set;
static inline void *dlopen(const char *path, int mode) {
    (void)mode;
    HMODULE h = LoadLibraryExA(path, NULL, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS | LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR);
    if (!h) h = LoadLibraryA(path);
    if (!h) { snprintf(bromure_dlerror_buf, sizeof bromure_dlerror_buf, "LoadLibrary error %lu", GetLastError()); bromure_dlerror_set = 1; }
    return (void *)h;
}
static inline void *dlsym(void *h, const char *name) { return (void *)GetProcAddress((HMODULE)h, name); }
static inline int dlclose(void *h) { return FreeLibrary((HMODULE)h) ? 0 : -1; }
static inline const char *dlerror(void) {
    if (!bromure_dlerror_set) return NULL;
    bromure_dlerror_set = 0;
    return bromure_dlerror_buf;
}
#endif
