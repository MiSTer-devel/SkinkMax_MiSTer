// Skink Max bring-up step 4: the first program Linux runs, /sbin/init on
// the card's root filesystem. Built against the kernel's own nolibc
// (tools/include/nolibc), so it needs no C library.
//
// It shows on the console that userland runs, checks the clock and the
// FPU, then the card: what the root is, a count of boots kept on it, a read
// of /test/data.bin checked against its CRC-32 (made by Python's zlib when
// the card was built), and a write read back after the cache is dropped.
// Then it copies the kernel's log into the bring-up log (0x1000_0000,
// rtl/skinkmax_io.sv) through /dev/mem: the log has OpenSBI's console up to
// the point Linux's framebuffer console takes over, and this is the rest.

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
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

static unsigned long now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return ms(&t);
}

// CRC-32 as zlib's: reflected, polynomial 0xEDB88320, starting and ending
// inverted
static unsigned crc_table[256];

static void crc_init(void)
{
	for (unsigned i = 0; i < 256; i++) {
		unsigned c = i;
		for (int b = 0; b < 8; b++) c = c & 1 ? (c >> 1) ^ 0xEDB88320u : c >> 1;
		crc_table[i] = c;
	}
}

static unsigned crc32(unsigned c, const unsigned char *p, size_t n)
{
	c = ~c;
	while (n--) c = crc_table[(c ^ *p++) & 0xFF] ^ (c >> 8);
	return ~c;
}

static unsigned char buf[64 << 10];

// A file's CRC-32 and size, read 64K at a time; -1 if it can't be read
static long crc_file(const char *path, unsigned *crc)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) return -1;
	long total = 0;
	ssize_t n;
	*crc = 0;
	while ((n = read(fd, buf, sizeof buf)) > 0) {
		*crc = crc32(*crc, buf, (size_t)n);
		total += n;
	}
	close(fd);
	return n < 0 ? -1 : total;
}

// KB/s, from bytes and ms
static unsigned long rate(long bytes, unsigned long t)
{
	return t ? (unsigned long)bytes * 1000 / 1024 / t : 0;
}

static void show_root(void)
{
	int fd = open("/proc/mounts", O_RDONLY);
	if (fd < 0) return;
	ssize_t n = read(fd, buf, sizeof buf - 1);
	close(fd);
	if (n <= 0) return;
	buf[n] = 0;
	for (char *l = (char *)buf; *l;) {
		char *end = strchr(l, '\n');
		if (end) *end = 0;
		char *sp = strchr(l, ' ');
		if (sp && sp[1] == '/' && sp[2] == ' ') printf("Root: %s\n", l);
		if (!end) break;
		l = end + 1;
	}
}

static void count_boots(void)
{
	char text[24] = {0};
	unsigned long boots = 0;
	int fd = open("/var/bootcount", O_RDWR | O_CREAT, 0644);
	if (fd < 0) {
		printf("Can't open /var/bootcount\n");
		return;
	}
	if (read(fd, text, sizeof text - 1) > 0) boots = strtoul(text, NULL, 10);
	boots++;
	int len = snprintf(text, sizeof text, "%lu\n", boots);
	lseek(fd, 0, SEEK_SET);
	if (write(fd, text, (size_t)len) != len || fsync(fd) != 0)
		printf("Can't write /var/bootcount\n");
	close(fd);
	printf("Boot %lu on this card\n", boots);
}

static void test_read(void)
{
	char want[16] = {0};
	int fd = open("/test/data.crc", O_RDONLY);
	if (fd < 0 || read(fd, want, sizeof want - 1) <= 0) {
		printf("Read test: no /test/data.crc\n");
		return;
	}
	close(fd);
	unsigned crc;
	unsigned long t0 = now_ms();
	long n = crc_file("/test/data.bin", &crc);
	unsigned long t = now_ms() - t0;
	if (n < 0) {
		printf("Read test: can't read /test/data.bin\n");
		return;
	}
	int ok = strtoul(want, NULL, 16) == crc;
	printf("Read test: %ld KB in %lu ms, %lu KB/s, CRC-32 %x %s\n", n >> 10, t, rate(n, t), crc,
	       ok ? "right" : "WRONG");
}

static void test_write(void)
{
	const long size = 4 << 20;
	unsigned want = 0, seed = 12345;
	int fd = open("/tmp/write-test", O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		printf("Write test: can't create /tmp/write-test\n");
		return;
	}
	unsigned long t0 = now_ms();
	for (long done = 0; done < size; done += sizeof buf) {
		for (size_t i = 0; i < sizeof buf; i++) {
			seed = seed * 1103515245u + 12345u;
			buf[i] = (unsigned char)(seed >> 16);
		}
		want = crc32(want, buf, sizeof buf);
		if (write(fd, buf, sizeof buf) != (ssize_t)sizeof buf) {
			printf("Write test: write failed\n");
			close(fd);
			return;
		}
	}
	fsync(fd);
	close(fd);
	unsigned long t = now_ms() - t0;

	// Read back from the card, not the page cache
	int dc = open("/proc/sys/vm/drop_caches", O_WRONLY);
	if (dc >= 0) {
		write(dc, "3\n", 2);
		close(dc);
	}
	unsigned got;
	long n = crc_file("/tmp/write-test", &got);
	unlink("/tmp/write-test");
	printf("Write test: %ld KB in %lu ms, %lu KB/s, read back %s\n", size >> 10, t, rate(size, t),
	       n == size && got == want ? "right" : "WRONG");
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

	crc_init();
	mount("proc", "/proc", "proc", 0, NULL);
	show_root();
	count_boots();
	test_read();
	test_write();

	log_str("\n---- the kernel's log, copied by /init ----\n");
	copy_kmsg();
	log_str("---- end of the kernel's log ----\n");
	printf("Kernel log copied to the bring-up log.\n");

	printf("Bring-up step 4 done.\n");
	log_str("\nDone.\n");
	for (;;) sleep(3600);
}
