// Skink Max bring-up step 3: the first program Linux runs, /init in the
// kernel's built-in initramfs. Built against the kernel's own nolibc
// (tools/include/nolibc), so it needs no C library.
//
// It shows on the console that userland runs, checks the clock and the
// FPU, and copies the kernel's log into the bring-up log (0x1000_0000,
// rtl/skinkmax_io.sv) through /dev/mem: the log has OpenSBI's console up to
// the point Linux's framebuffer console takes over, and this is the rest.

#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

#define LOG_ADDR 0x10000000

static volatile unsigned char *bringup_log;

static void log_bytes(const char *s, size_t n)
{
	if (!bringup_log) return;
	for (size_t i = 0; i < n; i++) *bringup_log = (unsigned char)s[i];
}

static void log_str(const char *s) { log_bytes(s, strlen(s)); }

// "[    s.uuuuuu] " as the kernel prints it, s right-aligned in five places;
// nolibc's printf has no widths or zero padding
static int format_stamp(char *out, unsigned long us)
{
	char digits[24];
	int n = 0, len = 0;
	unsigned long s = us / 1000000;
	do {
		digits[n++] = (char)('0' + s % 10);
		s /= 10;
	} while (s);
	out[len++] = '[';
	for (int i = n; i < 5; i++) out[len++] = ' ';
	while (n) out[len++] = digits[--n];
	out[len++] = '.';
	for (unsigned long d = 100000, f = us % 1000000; d; d /= 10) out[len++] = (char)('0' + f / d % 10);
	out[len++] = ']';
	out[len++] = ' ';
	return len;
}

// Each /dev/kmsg record is "priority,sequence,microseconds,flags;text\n",
// then continuation lines starting with a space; it goes to the log as
// "[seconds.micro] text"
static void copy_kmsg(void)
{
	int fd = open("/dev/kmsg", O_RDONLY | O_NONBLOCK);
	if (fd < 0) {
		log_str("init: no /dev/kmsg\n");
		return;
	}
	static char rec[8192];
	ssize_t n;
	while ((n = read(fd, rec, sizeof rec - 1)) > 0) {
		rec[n] = 0;
		char *f = strchr(rec, ',');
		char *t = f ? strchr(f + 1, ',') : NULL;
		char *text = strchr(rec, ';');
		if (!t || !text) continue;
		unsigned long us = strtoul(t + 1, NULL, 10);
		char stamp[32];
		log_bytes(stamp, (size_t)format_stamp(stamp, us));
		char *end = strchr(text + 1, '\n');
		log_bytes(text + 1, end ? (size_t)(end - text) : strlen(text + 1));
	}
	close(fd);
}

static unsigned long ms(const struct timespec *t)
{
	return (unsigned long)t->tv_sec * 1000 + (unsigned long)t->tv_nsec / 1000000;
}

int main(void)
{
	int mem = open("/dev/mem", O_RDWR | O_SYNC);
	if (mem >= 0) {
		void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mem, LOG_ADDR);
		if (p != MAP_FAILED) bringup_log = p;
	}

	printf("\nSkink Max: userland is running.\n");

	struct utsname u;
	if (uname(&u) == 0) printf("%s %s %s\n", u.sysname, u.release, u.machine);

	struct timespec boot;
	clock_gettime(CLOCK_BOOTTIME, &boot);
	printf("Up %lu.%03lu s after the kernel started\n", ms(&boot) / 1000, ms(&boot) % 1000);

	struct timespec t0, t1;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	sleep(1);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	printf("sleep(1) took %lu ms\n", ms(&t1) - ms(&t0));

	// Newton's square root of 2 in doubles: 1.414213562373095...
	volatile double two = 2.0;
	double x = 1.0;
	for (int i = 0; i < 6; i++) x = (x + two / x) / 2;
	printf("FPU: sqrt(2) = 1.%09lu (1.414213562 expected)\n",
	       (unsigned long)((x - 1.0) * 1e9));

	log_str("\n---- the kernel's log, copied by /init ----\n");
	copy_kmsg();
	log_str("---- end of the kernel's log ----\n");
	printf("Kernel log copied to the bring-up log.\n");

	printf("Bring-up step 3 done.\n");
	log_str("\nDone.\n");
	for (;;) sleep(3600);
}
