// Skink Max bring-up steps 4 and 5: the first program Linux runs, /sbin/init on
// the card's root filesystem. Built against the kernel's own nolibc
// (tools/include/nolibc), so it needs no C library.
//
// It shows on the console that userland runs, checks the clock and the
// FPU, then the card: what the root is, a count of boots kept on it, a read
// of /test/data.bin checked against its CRC-32 (made by Python's zlib when
// the card was built), and a write read back after the cache is dropped.
// Then step 5's devices: the clock's time, the input devices, 5 s of a
// tone through ALSA (timed), and after the kernel's log, 30 s of whatever's
// typed, moved or pressed. Then the random number generator: whether
// hw_random picked it, whether the kernel's own generator is seeded, and
// 1 MiB from /dev/hwrng, timed. Then musl: /bin/hello, linked against the
// shared C library and on its own, each run with what it prints shown.
// Then starting again: the first boot leaves a note on the card with the
// time and reboots; the boot after it finds the note, says how long the
// reboot took, does the 30 s of input, and powers off.
// Then it copies the kernel's log into the bring-up log (0x1000_0000,
// rtl/skinkmax_io.sv) through /dev/mem: the log has OpenSBI's console up to
// the point Linux's framebuffer console takes over, and this is the rest.

#include <fcntl.h>
#include <linux/input.h>
#include <linux/rtc.h>
#include <poll.h>
#include <sound/asound.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/random.h>
#include <sys/reboot.h>
#include <sys/utsname.h>
#include <sys/wait.h>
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

// ---- Bring-up step 5 ----

// A line on the console and in the bring-up log
#define say(...)                                                                                   \
	do {                                                                                       \
		char line_[256];                                                                   \
		snprintf(line_, sizeof line_, __VA_ARGS__);                                        \
		fputs(line_, stdout);                                                              \
		log_str(line_);                                                                    \
	} while (0)

// The clock: what rtc-goldfish reads, and the system's time, set from it
// at boot (CONFIG_RTC_HCTOSYS)
static void test_rtc(void)
{
	struct rtc_time tm;
	int fd = open("/dev/rtc0", O_RDONLY);
	if (fd < 0 || ioctl(fd, RTC_RD_TIME, &tm) != 0) {
		say("Clock: no /dev/rtc0\n");
		if (fd >= 0) close(fd);
		return;
	}
	close(fd);
	struct timespec now;
	clock_gettime(CLOCK_REALTIME, &now);
	say("Clock: %d-%d-%d %d:%d:%d, system time %lu s since 1970\n", tm.tm_year + 1900, tm.tm_mon + 1,
	    tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, (unsigned long)now.tv_sec);
}

// A line of a file in sysfs into line, its newline dropped; "?" if there's
// none
static const char *sys_line(const char *path, char *line, size_t size)
{
	int fd = open(path, O_RDONLY);
	ssize_t n = fd < 0 ? -1 : read(fd, line, size - 1);
	if (fd >= 0) close(fd);
	if (n <= 0) return "?";
	line[n] = 0;
	char *nl = strchr(line, '\n');
	if (nl) *nl = 0;
	return line;
}

// The random number generator: hw_random's choice and the quality it
// credits, whether the kernel's generator is seeded (getrandom without
// waiting), and how fast /dev/hwrng reads (8 bytes a word, 68,359 words a
// second: 546,875 bytes a second)
static void test_rng(void)
{
	char name[64], quality[16];
	say("Random: hw_random has '%s', quality %s\n",
	    sys_line("/sys/class/misc/hw_random/rng_current", name, sizeof name),
	    sys_line("/sys/class/misc/hw_random/rng_quality", quality, sizeof quality));
	unsigned char b[32];
	struct timespec up;
	clock_gettime(CLOCK_BOOTTIME, &up);
	long r = getrandom(b, sizeof b, GRND_NONBLOCK);
	say("Random: getrandom without waiting, at %lu ms after boot: %s\n", ms(&up),
	    r == (long)sizeof b ? "seeded" : "not seeded yet");

	int fd = open("/dev/hwrng", O_RDONLY);
	if (fd < 0) {
		say("Random: no /dev/hwrng\n");
		return;
	}
	long total = 0;
	unsigned long t = now_ms();
	while (total < (1 << 20)) {
		ssize_t n = read(fd, buf, sizeof buf);
		if (n <= 0) break;
		total += n;
	}
	t = now_ms() - t;
	close(fd);
	say("Random: %ld bytes from /dev/hwrng in %lu ms, %lu bytes/s (546,875 expected)\n", total, t,
	    t ? (unsigned long)(total * 1000 / (long)t) : 0);
}

// ---- musl ----

// Runs a program with its output and errors into a pipe, and shows what it
// printed, its exit status, and how long it took from fork to exit
static void run_program(const char *path)
{
	int p[2];
	if (pipe(p) != 0) {
		say("musl: no pipe for %s\n", path);
		return;
	}
	unsigned long t = now_ms();
	pid_t pid = fork();
	if (pid == 0) {
		dup2(p[1], 1);
		dup2(p[1], 2);
		close(p[0]);
		close(p[1]);
		char *argv[] = {(char *)path, NULL}, *envp[] = {NULL};
		execve(path, argv, envp);
		_exit(127);
	}
	close(p[1]);
	if (pid < 0) {
		close(p[0]);
		say("musl: fork failed for %s\n", path);
		return;
	}
	static char out[2048];
	size_t n = 0;
	ssize_t r;
	while (n < sizeof out - 1 && (r = read(p[0], out + n, sizeof out - 1 - n)) > 0) n += (size_t)r;
	out[n] = 0;
	close(p[0]);
	int status = 0;
	waitpid(pid, &status, 0);
	t = now_ms() - t;
	for (char *line = out, *nl; *line; line = nl ? nl + 1 : line + strlen(line)) {
		nl = strchr(line, '\n');
		if (nl) *nl = 0;
		say("  %s\n", line);
	}
	if (WIFEXITED(status))
		say("musl: %s exited with %d in %lu ms%s\n", path, WEXITSTATUS(status), t,
		    WEXITSTATUS(status) == 127 ? " (127: it didn't start)" : "");
	else
		say("musl: %s was killed by signal %d after %lu ms\n", path, status & 0x7f, t);
}

static void test_musl(void)
{
	run_program("/bin/hello");
	run_program("/bin/hello-static");
}

// ---- Starting again ----

#define REBOOT_NOTE "/var/reboot-note"

// The boot after a reboot finds the note left by the one before: 1 if so
static int read_reboot_note(void)
{
	char text[32] = {0};
	int fd = open(REBOOT_NOTE, O_RDONLY);
	if (fd < 0) return 0;
	ssize_t n = read(fd, text, sizeof text - 1);
	close(fd);
	unlink(REBOOT_NOTE);
	struct timespec now;
	clock_gettime(CLOCK_REALTIME, &now);
	unsigned long then = n > 0 ? strtoul(text, NULL, 10) : 0;
	say("Reboot: back, %lu s from the request to here (the clock's seconds)\n",
	    (unsigned long)now.tv_sec - then);
	return 1;
}

// Leaves the note, puts the root filesystem away and reboots
static void reboot_now(void)
{
	char text[32];
	struct timespec now;
	clock_gettime(CLOCK_REALTIME, &now);
	int len = snprintf(text, sizeof text, "%lu\n", (unsigned long)now.tv_sec);
	int fd = open(REBOOT_NOTE, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0 || write(fd, text, (size_t)len) != len || fsync(fd) != 0) {
		say("Reboot: can't leave the note\n");
		return;
	}
	close(fd);
	fd = open("/var", O_RDONLY);
	if (fd >= 0) {
		fsync(fd);
		close(fd);
	}
	if (mount(NULL, "/", NULL, MS_REMOUNT | MS_RDONLY, NULL) != 0)
		say("Reboot: the root wouldn't go read-only\n");
	say("Reboot: rebooting\n");
	reboot(LINUX_REBOOT_CMD_RESTART);
	say("Reboot: reboot() came back\n");
}

// The input devices, from /proc/bus/input/devices: each one's name
static void show_input(void)
{
	int fd = open("/proc/bus/input/devices", O_RDONLY);
	if (fd < 0) {
		say("Input: no /proc/bus/input/devices\n");
		return;
	}
	ssize_t n = read(fd, buf, sizeof buf - 1);
	close(fd);
	if (n <= 0) return;
	buf[n] = 0;
	for (char *l = (char *)buf; *l;) {
		char *end = strchr(l, '\n');
		if (end) *end = 0;
		if (l[0] == 'N' && l[1] == ':') say("Input:%s\n", l + 2);
		if (l[0] == 'H' && l[1] == ':') say("      %s\n", l + 3);
		if (!end) break;
		l = end + 1;
	}
}

// ALSA's hardware parameters, as alsa-lib's snd_pcm_hw_params_any() starts
// them: every mask full, every interval [0, UINT_MAX]; then ours
static void hw_any(struct snd_pcm_hw_params *p)
{
	memset(p, 0, sizeof *p);
	for (int i = 0; i <= SNDRV_PCM_HW_PARAM_LAST_MASK - SNDRV_PCM_HW_PARAM_FIRST_MASK; i++)
		memset(p->masks[i].bits, 0xFF, sizeof p->masks[i].bits);
	for (int i = 0; i <= SNDRV_PCM_HW_PARAM_LAST_INTERVAL - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL; i++) {
		p->intervals[i].min = 0;
		p->intervals[i].max = ~0u;
	}
	p->rmask = ~0u;
}

static void hw_mask(struct snd_pcm_hw_params *p, int param, unsigned val)
{
	struct snd_mask *m = &p->masks[param - SNDRV_PCM_HW_PARAM_FIRST_MASK];
	memset(m->bits, 0, sizeof m->bits);
	m->bits[val / 32] = 1u << (val % 32);
}

static void hw_int(struct snd_pcm_hw_params *p, int param, unsigned val)
{
	struct snd_interval *i = &p->intervals[param - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL];
	i->min = i->max = val;
	i->integer = 1;
}

// The sound: 5 s of a 440 Hz sine (the A above middle C) at a quarter of
// full scale, written through ALSA's ioctls in 1024-frame periods, four to
// the buffer. It starts playing at the first write (ALSA's default start
// threshold), so the time from the first write to the end of the drain
// should be the 5 s, and a few ms.
static void test_sound(void)
{
	int fd = open("/dev/snd/pcmC0D0p", O_RDWR);
	if (fd < 0) {
		say("Sound: no /dev/snd/pcmC0D0p\n");
		return;
	}
	static struct snd_pcm_hw_params hw;
	hw_any(&hw);
	hw_mask(&hw, SNDRV_PCM_HW_PARAM_ACCESS, SNDRV_PCM_ACCESS_RW_INTERLEAVED);
	hw_mask(&hw, SNDRV_PCM_HW_PARAM_FORMAT, SNDRV_PCM_FORMAT_S16_LE);
	hw_mask(&hw, SNDRV_PCM_HW_PARAM_SUBFORMAT, SNDRV_PCM_SUBFORMAT_STD);
	hw_int(&hw, SNDRV_PCM_HW_PARAM_CHANNELS, 2);
	hw_int(&hw, SNDRV_PCM_HW_PARAM_RATE, 48000);
	hw_int(&hw, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, 1024);
	hw_int(&hw, SNDRV_PCM_HW_PARAM_PERIODS, 4);
	if (ioctl(fd, SNDRV_PCM_IOCTL_HW_PARAMS, &hw) != 0 || ioctl(fd, SNDRV_PCM_IOCTL_PREPARE, 0) != 0) {
		say("Sound: the stream wouldn't set up\n");
		close(fd);
		return;
	}
	say("Sound: 5 s of 440 Hz\n");

	// The sine by rotation: each frame turns (c, s) by 2 pi 440 / 48000
	static short frames[1024 * 2];
	const double k = 2 * 3.14159265358979323846 * 440 / 48000;
	const double ck = 1 - k * k / 2 + k * k * k * k / 24, sk = k - k * k * k / 6 + k * k * k * k * k / 120;
	double c = 1, s = 0;
	int xruns = 0;
	unsigned long t0 = now_ms();
	for (int done = 0; done < 48000 * 5; done += 1024) {
		for (int i = 0; i < 1024; i++) {
			double c2 = c * ck - s * sk;
			s = s * ck + c * sk;
			c = c2;
			frames[2 * i] = frames[2 * i + 1] = (short)(s * 8192);
		}
		struct snd_xferi x = {.buf = frames, .frames = 1024};
		while (ioctl(fd, SNDRV_PCM_IOCTL_WRITEI_FRAMES, &x) != 0) {
			// An underrun: start again
			xruns++;
			if (ioctl(fd, SNDRV_PCM_IOCTL_PREPARE, 0) != 0) {
				say("Sound: stopped by an error\n");
				close(fd);
				return;
			}
		}
	}
	ioctl(fd, SNDRV_PCM_IOCTL_DRAIN, 0);
	unsigned long t = now_ms() - t0;
	close(fd);
	say("Sound: played in %lu ms (5000 and a few expected), %d underruns\n", t, xruns);
}

static const char *const ev_types[] = {"SYN", "KEY", "REL", "ABS"};

// 30 s of whatever the input devices send
static void watch_input(void)
{
	struct pollfd fds[16];
	char names[16][64];
	int n = 0;
	for (int i = 0; i < 16; i++) {
		char path[32];
		snprintf(path, sizeof path, "/dev/input/event%d", i);
		int fd = open(path, O_RDONLY | O_NONBLOCK);
		if (fd < 0) continue;
		memset(names[n], 0, sizeof names[n]);
		ioctl(fd, EVIOCGNAME(sizeof names[n] - 1), names[n]);
		fds[n].fd = fd;
		fds[n].events = POLLIN;
		n++;
	}
	say("Input: 30 s of typing, the mouse and the pads, from %d devices\n", n);
	unsigned long end = now_ms() + 30000;
	while (now_ms() < end) {
		if (poll(fds, n, 500) <= 0) continue;
		for (int i = 0; i < n; i++) {
			if (!(fds[i].revents & POLLIN)) continue;
			struct input_event ev;
			while (read(fds[i].fd, &ev, sizeof ev) == (ssize_t)sizeof ev) {
				if (ev.type == EV_SYN || ev.type == EV_MSC) continue;
				say("  %s: %s %d %d\n", names[i], ev.type < 4 ? ev_types[ev.type] : "?", ev.code,
				    ev.value);
			}
		}
	}
	for (int i = 0; i < n; i++) close(fds[i].fd);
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
	mount("sysfs", "/sys", "sysfs", 0, NULL);
	int rebooted = read_reboot_note();
	show_root();
	count_boots();
	test_read();
	test_write();

	test_rtc();
	show_input();
	test_sound();
	test_rng();
	test_musl();

	log_str("\n---- the kernel's log, copied by /init ----\n");
	copy_kmsg();
	log_str("---- end of the kernel's log ----\n");
	printf("Kernel log copied to the bring-up log.\n");

	if (!rebooted) reboot_now();

	watch_input();
	printf("Bring-up done; powering off.\n");
	log_str("\nDone.\n");
	if (mount(NULL, "/", NULL, MS_REMOUNT | MS_RDONLY, NULL) != 0)
		printf("The root wouldn't go read-only\n");
	reboot(LINUX_REBOOT_CMD_POWER_OFF);
	printf("reboot(POWER_OFF) came back\n");
	for (;;) sleep(3600);
}
