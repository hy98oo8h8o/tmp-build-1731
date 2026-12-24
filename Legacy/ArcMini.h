// Tiny replacements for memcmp/memcpy/memset/strcmp: the iOS 10.3 SDK's libsystem_platform stubs don't
// resolve for armv7 with the current Xcode linker, so the bridge and the tweak avoid calling them.
#pragma once
#include <stddef.h>
static inline int arc_eq(const void *a, const void *b, size_t n) {
    const unsigned char *x = (const unsigned char *)a, *y = (const unsigned char *)b;
    for (size_t i = 0; i < n; i++) if (x[i] != y[i]) return 0;
    return 1;
}
static inline void arc_copy(void *d, const void *s, size_t n) {
    unsigned char *x = (unsigned char *)d; const unsigned char *y = (const unsigned char *)s;
    for (size_t i = 0; i < n; i++) x[i] = y[i];
}
static inline void arc_zero(void *d, size_t n) { volatile unsigned char *x = (unsigned char *)d; for (size_t i = 0; i < n; i++) x[i] = 0; }
static inline int arc_streq(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }
static inline int arc_prefix(const char *a, const char *p) { while (*p) if (*a++ != *p++) return 0; return 1; }
