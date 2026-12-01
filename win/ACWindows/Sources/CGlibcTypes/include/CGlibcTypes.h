// Linux's `struct stat`, for the Windows POSIX layer (Sources/Glibc). In C
// because Swift can't declare a type and a function both named `stat` in
// one module, and the shared sources use both (`var st = stat()`,
// `stat(path, &st)`). The CRT's own struct stat is hidden
// (_CRT_DECLARE_NONSTDC_NAMES=0), so this is the only one.
#ifndef CGLIBCTYPES_H
#define CGLIBCTYPES_H
#include <stdint.h>
#include <time.h>

struct stat {
    uint64_t st_dev;
    uint64_t st_ino;
    uint64_t st_nlink;
    uint32_t st_mode;
    uint32_t st_uid;
    uint32_t st_gid;
    uint64_t st_rdev;
    int64_t st_size;
    int64_t st_blksize;
    int64_t st_blocks;
    struct timespec st_atim;
    struct timespec st_mtim;
    struct timespec st_ctim;
};
#endif
