// The site's certificate chain in Windows' certificate dialog (certview.c).
#ifndef BROMURE_CERTVIEW_H
#define BROMURE_CERTVIEW_H
#include <wchar.h>
/// Shows ders[0] (with the rest of the chain), modal to owner (an HWND).
int bromure_show_certificates(void *owner, const unsigned char *const *ders, const unsigned int *lens, int count,
                              const wchar_t *title);
#endif
