// An update's publisher (signer.c).
#ifndef BROMURE_SIGNER_H
#define BROMURE_SIGNER_H
#include <stddef.h>
#include <wchar.h>
/// 1 when `path` has a valid Authenticode signature (WinVerifyTrust), its
/// signer's subject in `subject`; 0 otherwise.
int bromure_authenticode(const wchar_t *path, wchar_t *subject, unsigned cap);
/// SHA-256 of data into out[32]; 1 when done.
int bromure_sha256(const void *data, size_t len, unsigned char *out);
#endif
