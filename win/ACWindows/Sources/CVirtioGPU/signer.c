// An update's publisher (the web client's updater does it with
// Get-AuthenticodeSignature): WinVerifyTrust (the Authenticode signature
// matches the file and chains to a trusted root), then the signer's
// certificate subject, to compare with the running program's.
#include <windows.h>
#include <wincrypt.h>
#include <wintrust.h>
#include <softpub.h>
#include "bromure_signer.h"

int bromure_authenticode(const wchar_t *path, wchar_t *subject, unsigned cap) {
    if (subject && cap) subject[0] = 0;
    WINTRUST_FILE_INFO fi = {0};
    fi.cbStruct = sizeof fi;
    fi.pcwszFilePath = path;
    WINTRUST_DATA wd = {0};
    wd.cbStruct = sizeof wd;
    wd.dwUIChoice = WTD_UI_NONE;
    wd.fdwRevocationChecks = WTD_REVOKE_WHOLECHAIN;
    wd.dwUnionChoice = WTD_CHOICE_FILE;
    wd.pFile = &fi;
    wd.dwStateAction = WTD_STATEACTION_VERIFY;
    wd.dwProvFlags = WTD_CACHE_ONLY_URL_RETRIEVAL;
    GUID action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    LONG trust = WinVerifyTrust(NULL, &action, &wd);
    int valid = trust == ERROR_SUCCESS;
    if (valid) {
        CRYPT_PROVIDER_DATA *pd = WTHelperProvDataFromStateData(wd.hWVTStateData);
        CRYPT_PROVIDER_SGNR *sg = pd ? WTHelperGetProvSignerFromChain(pd, 0, FALSE, 0) : NULL;
        CRYPT_PROVIDER_CERT *pc = sg ? WTHelperGetProvCertFromChain(sg, 0) : NULL;
        if (pc && pc->pCert && subject && cap) {
            // The subject's full name (CN, O, ...), as Get-AuthenticodeSignature's Subject.
            CertNameToStrW(X509_ASN_ENCODING, &pc->pCert->pCertInfo->Subject, CERT_X500_NAME_STR | CERT_NAME_STR_REVERSE_FLAG,
                           subject, cap);
        }
        if (!subject || !cap || !subject[0]) valid = 0;
    }
    wd.dwStateAction = WTD_STATEACTION_CLOSE;
    WinVerifyTrust(NULL, &action, &wd);
    return valid;
}

#include <bcrypt.h>

int bromure_sha256(const void *data, size_t len, unsigned char *out) {
    // BCRYPT_SHA256_ALG_HANDLE: Windows 10's pseudo-handle, no provider to open.
    return BCryptHash(BCRYPT_SHA256_ALG_HANDLE, NULL, 0, (PUCHAR)data, (ULONG)len, out, 32) >= 0;
}
