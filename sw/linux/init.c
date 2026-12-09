// Skink Max's /sbin/init on the card's root filesystem, for now: it reports
// the DDR3 port's counters (rtl/skinkmax_memstat.sv) from power-up to here,
// the measurement of what the caches' misses cost; copies the kernel's log
// into the bring-up log (0x1000_0000, rtl/skinkmax_io.sv) through /dev/mem,
// as the log has OpenSBI's console up to the point Linux's framebuffer
// console takes over and this is the rest; and powers off. Built against the
// kernel's own nolibc (tools/include/nolibc), so it needs no C library.

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <unistd.h>

#define LOG_ADDR 0x10000000
#define MEMSTAT_ADDR 0x10009000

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
	// EPIPE: records were overwritten before they were read; the next read
	// goes on from the oldest left
	while ((n = read(fd, rec, sizeof rec - 1)) > 0 || (n < 0 && errno == EPIPE)) {
		if (n < 0) {
			log_str("init: some of the kernel's log was overwritten\n");
			continue;
		}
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

// The DDR3 port's counters, in rtl/skinkmax_memstat.sv's order. Reading
// CYCLES first takes the rest at the same clock.
enum { MS_CYCLES, MS_FETCH_REFILLS, MS_FETCH_WAIT, MS_DATA_REFILLS, MS_DATA_WAIT, MS_WRITEBACKS,
       MS_WRITEBACK_WAIT, MS_REFILL_WAIT, MS_BUSY, MS_N };

static unsigned long per(uint64_t a, uint64_t b) { return b ? (unsigned long)(a / b) : 0; }

static void say(const char *s)
{
	fputs(s, stdout);
	log_str(s);
}

static void report_memstat(volatile uint64_t *ms)
{
	uint64_t c[MS_N];
	for (int i = 0; i < MS_N; i++) c[i] = ms[i];
	unsigned long tenths = (unsigned long)(c[MS_CYCLES] ? c[MS_REFILL_WAIT] * 1000 / c[MS_CYCLES] : 0);
	char line[256];
	snprintf(line, sizeof line,
	         "Memory, from power-up to /init (the loader too): %lu M cycles\n"
	         "  refills: %lu instruction, %lu data (%lu and %lu cycles each); %lu write-backs\n"
	         "  waiting on refills: %lu.%lu%% of the cycles\n",
	         (unsigned long)(c[MS_CYCLES] / 1000000), (unsigned long)c[MS_FETCH_REFILLS],
	         (unsigned long)c[MS_DATA_REFILLS], per(c[MS_FETCH_WAIT], c[MS_FETCH_REFILLS]),
	         per(c[MS_DATA_WAIT], c[MS_DATA_REFILLS]), (unsigned long)c[MS_WRITEBACKS], tenths / 10,
	         tenths % 10);
	say(line);
}

int main(void)
{
	volatile uint64_t *memstat = NULL;
	int mem = open("/dev/mem", O_RDWR | O_SYNC);
	if (mem >= 0) {
		void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mem, LOG_ADDR);
		if (p != MAP_FAILED) bringup_log = p;
		p = mmap(NULL, 4096, PROT_READ, MAP_SHARED, mem, MEMSTAT_ADDR);
		if (p != MAP_FAILED) memstat = p;
	}

	say("\nSkink Max: userland is running.\n");
	if (memstat)
		report_memstat(memstat);
	else
		say("Memory: no counters\n");

	log_str("\n---- the kernel's log, copied by /init ----\n");
	copy_kmsg();
	log_str("---- end of the kernel's log ----\n");

	say("Powering off.\n");
	log_str("\nDone.\n");
	if (mount(NULL, "/", NULL, MS_REMOUNT | MS_RDONLY, NULL) != 0)
		say("The root wouldn't go read-only\n");
	reboot(LINUX_REBOOT_CMD_POWER_OFF);
	say("reboot(POWER_OFF) came back\n");
	for (;;) sleep(3600);
}
