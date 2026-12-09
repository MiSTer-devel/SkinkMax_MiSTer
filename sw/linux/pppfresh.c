/* SPDX-License-Identifier: BSD-2-Clause */
/*
 * pppfresh: pppd's connect program for the link to the MiSTer
 * (etc/ppp/peers/mister), run with the serial port as its standard input
 * and output, set up by pppd. It makes sure the MiSTer's pppd is a fresh
 * one, started at least WAIT seconds ago, before pppd starts the link.
 *
 * Why: the MiSTer's dhcpcd (9.4.0) manages every interface, its ppp0 too.
 * When it brings a point-to-point interface up (dhcp_static() in its
 * dhcp.c), it takes an address that's on it already as a static one and
 * adds it again, with the far end's address as its broadcast address; the
 * MiSTer then takes Skink Max's address for a broadcast one, and neither
 * sends to it nor answers ARP for it on the network (proxy ARP is only for
 * unicast addresses). An address that comes after dhcpcd has brought ppp0
 * up is left alone. So the link must come up a while after the MiSTer's
 * pppd starts, and never be negotiated again by the same one (which takes
 * ppp0 down and up with its address on it: Skink Max restarted without
 * shutting down, say).
 *
 * How: LCP's Terminate-Request (RFC 1661, 5.5), in an HDLC-like frame
 * (RFC 1662). The MiSTer's pppd answers it in any state with a
 * Terminate-Ack; if it had a link up, it ends it and exits (no persist),
 * and its uartmode script starts another 1 second later. So once one has
 * answered, WAIT seconds is long enough for a new one to have started, and
 * for dhcpcd to have brought its ppp0 up. Until one answers (the MiSTer's
 * UART menu not at PPP yet), it asks again every 2 seconds.
 */
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

#define WAIT 10    /* seconds after the first answer */
#define ASK  2     /* seconds between requests */

/* RFC 1662, appendix C.2: FCS-16 */
static uint16_t
fcs16(uint16_t fcs, const uint8_t *p, size_t n)
{
	while (n--) {
		fcs ^= *p++;
		for (int i = 0; i < 8; i++)
			fcs = fcs & 1 ? (fcs >> 1) ^ 0x8408 : fcs >> 1;
	}
	return fcs;
}

/* A frame's byte, escaped as the async control character map that holds
 * before LCP has agreed one has it: all of 0x00-0x1F, and 0x7D and 0x7E */
static size_t
put(uint8_t *out, uint8_t c)
{
	if (c < 0x20 || c == 0x7D || c == 0x7E) {
		out[0] = 0x7D;
		out[1] = c ^ 0x20;
		return 2;
	}
	out[0] = c;
	return 1;
}

static void
termreq(uint8_t id)
{
	/* Address, control, LCP, Terminate-Request, id, length 4 */
	uint8_t pkt[10] = { 0xFF, 0x03, 0xC0, 0x21, 5, id, 0, 4 };
	uint8_t out[2 + 2 * sizeof(pkt)];
	size_t n = 0;
	uint16_t fcs = ~fcs16(0xFFFF, pkt, 8);

	pkt[8] = fcs & 0xFF;
	pkt[9] = fcs >> 8;
	out[n++] = 0x7E;
	for (size_t i = 0; i < sizeof(pkt); i++)
		n += put(out + n, pkt[i]);
	out[n++] = 0x7E;
	write(1, out, n);
}

/* Bytes from the line, unescaped into frames; 1 on a good Terminate-Ack */
static uint8_t frame[1600];
static size_t len;
static int escaped, toolong;

static int
take(uint8_t c)
{
	if (c == 0x7E) {
		int ack = !toolong && len >= 8 &&
		          fcs16(0xFFFF, frame, len) == 0xF0B8 &&
		          frame[0] == 0xFF && frame[1] == 0x03 &&
		          frame[2] == 0xC0 && frame[3] == 0x21 && frame[4] == 6;
		len = 0;
		escaped = toolong = 0;
		return ack;
	}
	if (c == 0x7D) {
		escaped = 1;
		return 0;
	}
	if (escaped) {
		c ^= 0x20;
		escaped = 0;
	}
	if (len < sizeof(frame))
		frame[len++] = c;
	else
		toolong = 1;
	return 0;
}

static double
now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

int
main(void)
{
	struct pollfd pfd = { .fd = 0, .events = POLLIN };
	uint8_t buf[256], id = 1;
	double next = 0, until = 0;
	int answered = 0;

	for (;;) {
		double t = now();
		if (answered && t >= until)
			break;
		if (!answered && t >= next) {
			termreq(id++);
			next = t + ASK;
		}
		double left = (answered ? until : next) - t;
		if (poll(&pfd, 1, (int)(left * 1000) + 1) > 0) {
			ssize_t n = read(0, buf, sizeof(buf));
			if (n <= 0)
				return 1;
			for (ssize_t i = 0; i < n; i++)
				if (take(buf[i]) && !answered) {
					answered = 1;
					until = now() + WAIT;
					fprintf(stderr, "pppfresh: the MiSTer's pppd answered; "
					        "starting in %d seconds\n", WAIT);
				}
		}
	}
	return 0;
}
