// The one pthread use of the shared acl_ort.c (a static mutex), as an SRW
// lock. Only this target sees it.
#ifndef BROMURE_COMPAT_PTHREAD_H
#define BROMURE_COMPAT_PTHREAD_H
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef SRWLOCK pthread_mutex_t;
#define PTHREAD_MUTEX_INITIALIZER SRWLOCK_INIT
static inline int pthread_mutex_lock(pthread_mutex_t *m) { AcquireSRWLockExclusive(m); return 0; }
static inline int pthread_mutex_unlock(pthread_mutex_t *m) { ReleaseSRWLockExclusive(m); return 0; }
#endif
