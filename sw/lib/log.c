// Skink Max bring-up: a small printf into the log.
#include <stdarg.h>
#include <stdint.h>
#include "log.h"
#include "skinkmax.h"

static int put_num(uint64_t v, int neg, unsigned base, int width, char pad)
{
	char buf[24];
	int n = 0, out = 0;
	do {
		unsigned d = (unsigned)(v % base);
		buf[n++] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
		v /= base;
	} while (v);
	if (neg) buf[n++] = '-';
	for (; width > n; width--, out++) skinkmax_log_putc(pad);
	while (n) skinkmax_log_putc(buf[--n]), out++;
	return out;
}

int log_printf(const char *fmt, ...)
{
	va_list ap;
	int out = 0;
	va_start(ap, fmt);
	for (; *fmt; fmt++) {
		if (*fmt != '%') {
			skinkmax_log_putc(*fmt);
			out++;
			continue;
		}
		fmt++;
		char pad = ' ';
		int width = 0, lng = 0;
		if (*fmt == '0') pad = '0', fmt++;
		while (*fmt >= '0' && *fmt <= '9') width = width * 10 + (*fmt++ - '0');
		while (*fmt == 'l') lng++, fmt++;
		switch (*fmt) {
		case 'c':
			skinkmax_log_putc((char)va_arg(ap, int));
			out++;
			break;
		case 's': {
			const char *s = va_arg(ap, const char *);
			int n = 0;
			while (s[n]) n++;
			for (; width > n; width--, out++) skinkmax_log_putc(' ');
			while (*s) skinkmax_log_putc(*s++), out++;
			break;
		}
		case 'd': {
			int64_t v = lng ? va_arg(ap, int64_t) : va_arg(ap, int);
			out += put_num(v < 0 ? -(uint64_t)v : (uint64_t)v, v < 0, 10, width, pad);
			break;
		}
		case 'u':
		case 'x': {
			uint64_t v = lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned);
			out += put_num(v, 0, *fmt == 'u' ? 10 : 16, width, pad);
			break;
		}
		case '%':
			skinkmax_log_putc('%');
			out++;
			break;
		default:
			break;
		}
	}
	va_end(ap);
	return out;
}
