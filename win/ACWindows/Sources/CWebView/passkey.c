// Passkeys for the guest's pages (macOS: AuthenticationServices in
// CredentialBridge): Windows' WebAuthn API (webauthn.dll), which asks the
// user through Windows Hello (or a security key, or a phone) for every
// request, the relying party shown.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <webauthn.h>
#include <stdlib.h>
#include <string.h>
#include "bromure_webview.h"

static uint8_t *dup_bytes(const BYTE *p, DWORD n) {
    uint8_t *d = malloc(n ? n : 1);
    if (d && n) memcpy(d, p, n);
    return d;
}

static wchar_t *wide(const char *s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    wchar_t *w = malloc((size_t)(n > 0 ? n : 1) * sizeof(wchar_t));
    if (w) {
        if (n > 0) MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
        else w[0] = 0;
    }
    return w;
}

long bromure_passkey_create(void *owner, const char *rp_id, const char *rp_name, const uint8_t *user_id, unsigned user_id_len,
                            const char *user_name, const char *display_name, const uint8_t *client_data,
                            unsigned client_data_len, bromure_bytes *credential_id, bromure_bytes *attestation) {
    memset(credential_id, 0, sizeof *credential_id);
    memset(attestation, 0, sizeof *attestation);
    wchar_t *rp = wide(rp_id), *rpn = wide(rp_name), *un = wide(user_name), *dn = wide(display_name);
    HRESULT hr = E_OUTOFMEMORY;
    if (rp && rpn && un && dn) {
        WEBAUTHN_RP_ENTITY_INFORMATION rpi = {WEBAUTHN_RP_ENTITY_INFORMATION_CURRENT_VERSION, rp, rpn, NULL};
        WEBAUTHN_USER_ENTITY_INFORMATION ui = {WEBAUTHN_USER_ENTITY_INFORMATION_CURRENT_VERSION, user_id_len,
                                               (PBYTE)user_id, un, NULL, dn};
        // ES256 first, then RS256 (what browsers offer by default).
        WEBAUTHN_COSE_CREDENTIAL_PARAMETER params[2] = {
            {WEBAUTHN_COSE_CREDENTIAL_PARAMETER_CURRENT_VERSION, WEBAUTHN_CREDENTIAL_TYPE_PUBLIC_KEY, WEBAUTHN_COSE_ALGORITHM_ECDSA_P256_WITH_SHA256},
            {WEBAUTHN_COSE_CREDENTIAL_PARAMETER_CURRENT_VERSION, WEBAUTHN_CREDENTIAL_TYPE_PUBLIC_KEY, WEBAUTHN_COSE_ALGORITHM_RSASSA_PKCS1_V1_5_WITH_SHA256},
        };
        WEBAUTHN_COSE_CREDENTIAL_PARAMETERS cose = {2, params};
        WEBAUTHN_CLIENT_DATA cd = {WEBAUTHN_CLIENT_DATA_CURRENT_VERSION, client_data_len, (PBYTE)client_data,
                                   WEBAUTHN_HASH_ALGORITHM_SHA_256};
        WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS opt;
        memset(&opt, 0, sizeof opt);
        opt.dwVersion = WEBAUTHN_AUTHENTICATOR_MAKE_CREDENTIAL_OPTIONS_VERSION_1;
        opt.dwTimeoutMilliseconds = 120000;
        opt.dwAuthenticatorAttachment = WEBAUTHN_AUTHENTICATOR_ATTACHMENT_ANY;
        opt.bRequireResidentKey = TRUE;  // a passkey: discoverable
        opt.dwUserVerificationRequirement = WEBAUTHN_USER_VERIFICATION_REQUIREMENT_REQUIRED;
        opt.dwAttestationConveyancePreference = WEBAUTHN_ATTESTATION_CONVEYANCE_PREFERENCE_NONE;
        PWEBAUTHN_CREDENTIAL_ATTESTATION att = NULL;
        hr = WebAuthNAuthenticatorMakeCredential((HWND)owner, &rpi, &ui, &cose, &cd, &opt, &att);
        if (SUCCEEDED(hr) && att) {
            credential_id->data = dup_bytes(att->pbCredentialId, att->cbCredentialId);
            credential_id->len = att->cbCredentialId;
            attestation->data = dup_bytes(att->pbAttestationObject, att->cbAttestationObject);
            attestation->len = att->cbAttestationObject;
            WebAuthNFreeCredentialAttestation(att);
        }
    }
    free(rp); free(rpn); free(un); free(dn);
    return hr;
}

long bromure_passkey_get(void *owner, const char *rp_id, const uint8_t *client_data, unsigned client_data_len,
                         const bromure_bytes *allowed, unsigned allowed_count, bromure_bytes *credential_id,
                         bromure_bytes *authenticator_data, bromure_bytes *signature, bromure_bytes *user_handle) {
    memset(credential_id, 0, sizeof *credential_id);
    memset(authenticator_data, 0, sizeof *authenticator_data);
    memset(signature, 0, sizeof *signature);
    memset(user_handle, 0, sizeof *user_handle);
    wchar_t *rp = wide(rp_id);
    if (!rp) return E_OUTOFMEMORY;
    WEBAUTHN_CREDENTIAL *list = allowed_count ? calloc(allowed_count, sizeof *list) : NULL;
    for (unsigned i = 0; list && i < allowed_count; ++i) {
        list[i].dwVersion = WEBAUTHN_CREDENTIAL_CURRENT_VERSION;
        list[i].cbId = allowed[i].len;
        list[i].pbId = allowed[i].data;
        list[i].pwszCredentialType = WEBAUTHN_CREDENTIAL_TYPE_PUBLIC_KEY;
    }
    WEBAUTHN_CLIENT_DATA cd = {WEBAUTHN_CLIENT_DATA_CURRENT_VERSION, client_data_len, (PBYTE)client_data,
                               WEBAUTHN_HASH_ALGORITHM_SHA_256};
    WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS opt;
    memset(&opt, 0, sizeof opt);
    opt.dwVersion = WEBAUTHN_AUTHENTICATOR_GET_ASSERTION_OPTIONS_VERSION_1;
    opt.dwTimeoutMilliseconds = 120000;
    opt.CredentialList.cCredentials = list ? allowed_count : 0;
    opt.CredentialList.pCredentials = list;
    opt.dwAuthenticatorAttachment = WEBAUTHN_AUTHENTICATOR_ATTACHMENT_ANY;
    opt.dwUserVerificationRequirement = WEBAUTHN_USER_VERIFICATION_REQUIREMENT_REQUIRED;
    PWEBAUTHN_ASSERTION a = NULL;
    HRESULT hr = WebAuthNAuthenticatorGetAssertion((HWND)owner, rp, &cd, &opt, &a);
    if (SUCCEEDED(hr) && a) {
        credential_id->data = dup_bytes(a->Credential.pbId, a->Credential.cbId);
        credential_id->len = a->Credential.cbId;
        authenticator_data->data = dup_bytes(a->pbAuthenticatorData, a->cbAuthenticatorData);
        authenticator_data->len = a->cbAuthenticatorData;
        signature->data = dup_bytes(a->pbSignature, a->cbSignature);
        signature->len = a->cbSignature;
        user_handle->data = dup_bytes(a->pbUserId, a->cbUserId);
        user_handle->len = a->cbUserId;
        WebAuthNFreeAssertion(a);
    }
    free(list);
    free(rp);
    return hr;
}

int bromure_passkey_cancelled(long hr) {
    // NTE_USER_CANCELLED, ERROR_CANCELLED
    return hr == (long)0x80090036 || hr == (long)0x800704C7;
}
