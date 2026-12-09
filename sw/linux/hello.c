// Skink Max's first program on musl. It goes on the card twice: /bin/hello,
// linked against /usr/lib/libc.so through the dynamic linker at
// /lib/ld-musl-riscv64.so.1, and /bin/hello-static. /sbin/init runs both and
// shows what they print.
//
// Each check prints what it got and what it expected, and the program exits
// 0 only if all of them held. The expected values are published ones:
//   sqrtl(2) to 30 decimals, 1.414213562373095048801688724210: OEIS A002193,
//     1.41421356237309504880168872420969807..., rounded. long double is
//     IEEE quad on RV64, done in software (compiler-rt's builtins), and
//     printing it takes musl's printf through the same.
//   sin(1) to 15 decimals, 0.841470984807897: OEIS A049469,
//     0.84147098480789650665..., rounded.
//   0.1 read by strtod and printed with %a, 0x1.999999999999ap-4: the
//     IEEE 754 double nearest 0.1.
//   1 MiB from malloc, filled and read back.

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failed;

static void check(const char *what, const char *got, const char *want)
{
	int ok = strcmp(got, want) == 0;
	printf("%s: %s %s\n", what, got, ok ? "ok" : "WRONG");
	if (!ok) {
		printf("  expected %s\n", want);
		failed = 1;
	}
}

int main(int argc, char **argv)
{
	(void)argc;
	printf("hello from musl, as %s\n", argv[0]);

	char s[64];
	// volatile, or the compiler works them out itself
	volatile long double two = 2;
	snprintf(s, sizeof s, "%.30Lf", sqrtl(two));
	check("sqrtl(2)", s, "1.414213562373095048801688724210");

	volatile double one = 1;
	snprintf(s, sizeof s, "%.15f", sin(one));
	check("sin(1)", s, "0.841470984807897");

	snprintf(s, sizeof s, "%a", strtod("0.1", NULL));
	check("strtod(\"0.1\")", s, "0x1.999999999999ap-4");

	size_t n = 1 << 20;
	unsigned char *p = malloc(n);
	size_t bad = p ? 0 : n;
	for (size_t i = 0; p && i < n; i++) p[i] = (unsigned char)(i * 7 + (i >> 8));
	for (size_t i = 0; p && i < n; i++) bad += p[i] != (unsigned char)(i * 7 + (i >> 8));
	free(p);
	snprintf(s, sizeof s, "%zu bad bytes", bad);
	check("malloc(1 MiB)", s, "0 bad bytes");

	return failed;
}
