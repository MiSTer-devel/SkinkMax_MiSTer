// Skink Max: the serial port's test (rtl/skinkmax_uart.sv), for measuring
// how fast the link to the ARM side's ttyS1 runs. Results go to the log.
//
// On the board it's an echo server for tools/uartbench.py, which runs on the
// MiSTer and does the measuring. It starts at divisor 54 (115,741 baud, what
// the ARM side makes of 115200), 8N1, auto flow control on, and takes
// commands, each a line:
//   R<d>   answers "OK <d>", then, once that's sent, switches to divisor d
//   E<n>   sends back the next n bytes as they come, then answers
//          "END <errors>": the characters that came with a parity, framing
//          or break error, or an overrun
//
// In the simulator (UARTTEST_SIM) the testbench joins the port's pins to
// each other (TX to RX, RTS to CTS, DTR to DSR), and the program checks
// itself: at each of 4 rates it sends 64 random bytes and reads them back,
// and logs the time they took against the rate.
#include <stdint.h>
#include "log.h"
#include "skinkmax.h"

#define UART      0x10008000ul
#define REG(o)    ((volatile uint32_t *)(UART + (o)))
#define RBR       REG(0x00)
#define THR       REG(0x00)
#define DLL       REG(0x00)
#define IER       REG(0x04)
#define DLH       REG(0x04)
#define FCR       REG(0x08)
#define LCR       REG(0x0C)
#define MCR       REG(0x10)
#define LSR       REG(0x14)
#define TFL       REG(0x80)
#define RFL       REG(0x84)
#define CPR       REG(0xF4)

#define LSR_DR    0x01
#define LSR_ERR   0x1E    // overrun, parity, framing, break
#define LSR_TEMT  0x40

static uint32_t depth;
static uint64_t hz;

static void set_divisor(unsigned d)
{
	*LCR = 0x83;
	*DLL = d & 0xFF;
	*DLH = d >> 8;
	*LCR = 0x03;          // 8N1
}

static void put(uint8_t c)
{
	while (*TFL >= depth)
		;
	*THR = c;
}

static uint8_t get(unsigned *errors)
{
	uint32_t l;
	while (!((l = *LSR) & LSR_DR))
		;
	if (l & LSR_ERR) (*errors)++;
	return (uint8_t)*RBR;
}

static void init(unsigned d)
{
	uint32_t cpr = *CPR;
	depth = ((cpr >> 16) & 0xFF) * 16;
	*IER = 0;
	set_divisor(d);
	*FCR = 0x87;          // FIFOs on and emptied, the trigger at half
	*MCR = 0x2B;          // DTR, RTS, OUT2, auto flow control
	log_printf("  CPR %08x: FIFOs of %u bytes\n", (unsigned)cpr, (unsigned)depth);
}

#ifdef UARTTEST_SIM

static uint64_t seed = 0x5EED;
static uint8_t rnd(void)
{
	seed = seed * 6364136223846793005ull + 1442695040888963407ull;
	return (uint8_t)(seed >> 56);
}

int main(void)
{
	static const unsigned divs[] = {54, 7, 2, 1};
	int wrong = 0;
	hz = skinkmax_timebase();
	log_printf("Skink Max: the serial port, looped at its pins\n");
	init(54);
	for (unsigned k = 0; k < sizeof divs / sizeof divs[0]; k++) {
		unsigned d = divs[k], n = 64, bad = 0, errors = 0;
		uint8_t sent[64];
		uint64_t t0, t1;
		set_divisor(d);
		t0 = skinkmax_mtime();
		for (unsigned i = 0; i < n; i++) put(sent[i] = rnd());
		uint8_t back[64];
		for (unsigned i = 0; i < n; i++)
			if ((back[i] = get(&errors)) != sent[i]) bad++;
		if (bad)
			for (unsigned i = 0; i < 6; i++)
				log_printf("    sent %02x back %02x\n", sent[i], back[i]);
		t1 = skinkmax_mtime();
		// 10 bits a byte at 100 MHz / (16 d); the last is in at its stop
		// bit's middle, half a bit before its end
		uint64_t want_us = (uint64_t)n * 10 * 16 * d / 100;
		uint64_t bit_us = 16 * d / 100 + 1;
		uint64_t took_us = (t1 - t0) * 1000000 / hz;
		log_printf("  divisor %u: %u bytes back, %u wrong, %u errors, %u us (the bits: %u us)\n",
			   d, n, bad, errors, (unsigned)took_us, (unsigned)want_us);
		if (bad || errors || took_us + bit_us < want_us || took_us > want_us + want_us / 10 + 20)
			wrong++;
	}
	log_printf("%d wrong\nDone.\n", wrong);
	return 0;
}

#else

static void put_str(const char *s)
{
	while (*s) put((uint8_t)*s++);
}

static void put_num(uint64_t n)
{
	char b[24];
	int i = 0;
	do b[i++] = '0' + n % 10; while (n /= 10);
	while (i) put((uint8_t)b[--i]);
}

static void wait_sent(void)
{
	while (!(*LSR & LSR_TEMT))
		;
}

static unsigned read_line(char *b, unsigned size)
{
	unsigned n = 0, errors = 0;
	for (;;) {
		uint8_t c = get(&errors);
		if (c == '\n') break;
		if (n + 1 < size) b[n++] = (char)c;
	}
	b[n] = 0;
	return n;
}

static uint64_t num(const char *s)
{
	uint64_t n = 0;
	while (*s >= '0' && *s <= '9') n = n * 10 + (uint64_t)(*s++ - '0');
	return n;
}

int main(void)
{
	char line[32];
	hz = skinkmax_timebase();
	log_printf("Skink Max: the serial port's echo server, divisor 54\n");
	init(54);
	for (;;) {
		read_line(line, sizeof line);
		if (line[0] == 'R') {
			unsigned d = (unsigned)num(line + 1);
			put_str("OK ");
			put_num(d);
			put('\n');
			wait_sent();
			set_divisor(d);
			log_printf("  divisor %u\n", d);
		} else if (line[0] == 'E') {
			uint64_t n = num(line + 1), done = 0;
			unsigned errors = 0;
			while (done < n) {
				uint32_t k = *RFL;
				while (k-- && done < n) {
					put(get(&errors));
					done++;
				}
			}
			put_str("END ");
			put_num(errors);
			put('\n');
			log_printf("  echoed %u bytes, %u errors\n", (unsigned)n, errors);
		} else
			log_printf("  what's '%s'?\n", line);
	}
}

#endif
