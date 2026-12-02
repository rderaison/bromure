// The site's certificate in Windows' certificate dialog (the address
// field's lock; macOS shows SFCertificatePanel): the chain the guest's
// Chromium got (DER, leaf first) in a memory store, the leaf shown with it.
#include <windows.h>
#include <wincrypt.h>
#include <cryptuiapi.h>
#include "bromure_certview.h"

int bromure_show_certificates(void *owner, const unsigned char *const *ders, const unsigned int *lens, int count,
                              const wchar_t *title) {
    if (count <= 0) return 0;
    HCERTSTORE store = CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, NULL);
    if (!store) return 0;
    PCCERT_CONTEXT leaf = NULL;
    for (int i = 0; i < count; i++) {
        PCCERT_CONTEXT c = NULL;
        if (CertAddEncodedCertificateToStore(store, X509_ASN_ENCODING, ders[i], lens[i], CERT_STORE_ADD_ALWAYS,
                                             i == 0 ? &c : NULL) && i == 0)
            leaf = c;
    }
    int shown = 0;
    if (leaf) {
        CRYPTUI_VIEWCERTIFICATE_STRUCTW v = {0};
        v.dwSize = sizeof v;
        v.hwndParent = (HWND)owner;
        v.szTitle = title;
        v.pCertContext = leaf;
        v.cStores = 1;
        v.rghStores = &store;
        v.dwFlags = CRYPTUI_DISABLE_ADDTOSTORE | CRYPTUI_DISABLE_EDITPROPERTIES;
        BOOL changed = FALSE;
        shown = CryptUIDlgViewCertificateW(&v, &changed) ? 1 : 0;
        CertFreeCertificateContext(leaf);
    }
    CertCloseStore(store, 0);
    return shown;
}
