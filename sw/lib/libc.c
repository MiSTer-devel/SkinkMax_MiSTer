// Skink Max bring-up: the C library functions GCC may call by itself, even
// in a freestanding program.
#include <stddef.h>
#include <stdint.h>

void *memset(void *d, int c, size_t n)
{
	uint8_t *p = d;
	while (n--) *p++ = (uint8_t)c;
	return d;
}

void *memcpy(void *d, const void *s, size_t n)
{
	uint8_t *p = d;
	const uint8_t *q = s;
	while (n--) *p++ = *q++;
	return d;
}
