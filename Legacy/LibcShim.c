// The iOS 10.3 SDK's libsystem_platform stubs don't link for armv7 with today's Xcode, so these
// basic routines are provided here. Written with volatile pointers so the compiler can't turn them
// back into calls to themselves.
#include <stddef.h>
void *memcpy(void *d, const void *s, size_t n) { volatile unsigned char *x = d; const volatile unsigned char *y = s; while (n--) *x++ = *y++; return d; }
void *memmove(void *d, const void *s, size_t n) {
    volatile unsigned char *x = d; const volatile unsigned char *y = s;
    if (x < y) { while (n--) *x++ = *y++; } else { x += n; y += n; while (n--) *--x = *--y; }
    return d;
}
void *memset(void *d, int c, size_t n) { volatile unsigned char *x = d; while (n--) *x++ = (unsigned char)c; return d; }
int memcmp(const void *a, const void *b, size_t n) {
    const volatile unsigned char *x = a, *y = b;
    for (; n; n--, x++, y++) if (*x != *y) return *x - *y;
    return 0;
}
int bcmp(const void *a, const void *b, size_t n) { return memcmp(a, b, n); }
int strcmp(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return (unsigned char)*a - (unsigned char)*b; }
int strncmp(const char *a, const char *b, size_t n) {
    for (; n; n--, a++, b++) { if (*a != *b) return (unsigned char)*a - (unsigned char)*b; if (!*a) return 0; }
    return 0;
}
size_t strlen(const char *s) { const char *p = s; while (*p) p++; return (size_t)(p - s); }
