// Skink Max: skinkmax_soc in Verilator, against a model of MiSTer's DDRAM
// port and loader.
//
//   sim/run.sh [program.rom]
//
// The DDR3 model is an Avalon-MM slave that's deliberately awkward: it
// raises waitrequest (DDRAM_BUSY) on a random third of cycles, and answers a
// read burst only after a delay. The loader sends the program as hps_io
// does, a byte at a time, honouring ioctl_wait, and like MiSTer's Main it
// holds the core in reset (status bit 0) until the program is in. Registers
// start at random values (sim/run.sh), as nothing promises the FPGA's will be
// 0. The log's bytes are printed as they land in the DDR3, and the run ends
// at "Done." or the cycle limit.
#include "Vskinkmax_soc.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <vector>

static const uint64_t WINDOW_BASE = 0x30000000 / 8;     // DDRAM_ADDR of the window's start
static const uint64_t WINDOW_WORDS = (128u << 20) / 8;  // the first 128M
static const uint64_t LOG_HEADER = 0x0FFF0000 / 8;      // window word index
static const unsigned READ_LATENCY = 20;                // cycles to the first beat

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);  // +verilator+... options
	std::vector<const char *> args;
	for (int i = 1; i < argc; i++)
		if (argv[i][0] != '+') args.push_back(argv[i]);
	const char *rom = args.size() > 0 ? args[0] : "sw/bringup/build-sim/boot1.rom";
	uint64_t limit = args.size() > 1 ? strtoull(args[1], nullptr, 0) : 200000000ull;
	FILE *f = fopen(rom, "rb");
	if (!f) { perror(rom); return 1; }
	std::vector<uint8_t> prog;
	for (int c; (c = fgetc(f)) != EOF;) prog.push_back((uint8_t)c);
	fclose(f);

	std::vector<uint64_t> ram(WINDOW_WORDS, 0xDEADBEEFDEADBEEFull);
	std::vector<uint64_t> logmem(0x10000 / 8, 0);

	auto word = [&](uint64_t ddram_addr) -> uint64_t & {
		static uint64_t junk;
		uint64_t a = ddram_addr - WINDOW_BASE;
		if (a < WINDOW_WORDS) return ram[a];
		if (a >= LOG_HEADER && a < LOG_HEADER + logmem.size()) return logmem[a - LOG_HEADER];
		fprintf(stderr, "DDR3 access outside the model: word %#llx\n", (unsigned long long)ddram_addr);
		return junk = 0;
	};

	Vskinkmax_soc *t = new Vskinkmax_soc;
	uint32_t rnd = 12345;
	auto random = [&]() { rnd = rnd * 1103515245u + 12345u; return rnd >> 16; };

	struct Burst { uint64_t addr; unsigned left; uint64_t ready_at; };
	std::deque<Burst> reads;
	uint64_t waddr = 0;
	unsigned wleft = 0;

	size_t sent = 0;
	int load_phase = 0;  // 0: settle, 1: sending, 2: done
	uint64_t logged = 0;
	std::string out;
	uint64_t run_start = 0;

	t->clk = 0;
	t->reset = 1;
	t->ioctl_download = 0;
	t->ioctl_wr = 0;
	t->ioctl_wr = 0;
	t->eval();

	uint64_t cycle;
	uint64_t loaded_at = 0;
	for (cycle = 0; cycle < limit; cycle++) {
		// Main's reset: from the start until a little after the program is in
		if (load_phase == 2 && !loaded_at) loaded_at = cycle;
		t->reset = !(load_phase == 2 && cycle > loaded_at + 50);

		// The loader, a byte every 4 cycles when the core isn't waiting
		t->ioctl_wr = 0;
		if (load_phase == 0 && cycle == 100) { load_phase = 1; t->ioctl_download = 1; }
		if (load_phase == 1 && cycle % 4 == 0 && !t->ioctl_wait) {
			if (sent < prog.size()) {
				t->ioctl_wr = 1;
				t->ioctl_addr = sent;
				t->ioctl_dout = prog[sent];
				sent++;
			} else {
				t->ioctl_download = 0;
				load_phase = 2;
				fprintf(stderr, "loaded %zu bytes by cycle %llu\n", sent, (unsigned long long)cycle);
			}
		}

		// The DDR3's answers for this cycle
		t->DDRAM_BUSY = random() % 3 == 0;
		t->DDRAM_DOUT_READY = 0;
		if (!reads.empty() && reads.front().ready_at <= cycle) {
			Burst &b = reads.front();
			t->DDRAM_DOUT = word(b.addr);
			t->DDRAM_DOUT_READY = 1;
			b.addr++;
			if (--b.left == 0) reads.pop_front();
		}
		t->eval();

		// What the core asks of the DDR3 on this edge
		if (!t->DDRAM_BUSY) {
			if (t->DDRAM_RD) {
				unsigned n = t->DDRAM_BURSTCNT;
				reads.push_back({t->DDRAM_ADDR, n, cycle + READ_LATENCY});
			}
			if (t->DDRAM_WE) {
				if (wleft == 0) { waddr = t->DDRAM_ADDR; wleft = t->DDRAM_BURSTCNT; }
				uint64_t &w = word(waddr);
				for (int i = 0; i < 8; i++)
					if (t->DDRAM_BE >> i & 1)
						w = (w & ~(0xFFull << 8 * i)) | (t->DDRAM_DIN & (0xFFull << 8 * i));
				waddr++;
				wleft--;
			}
			if (t->DDRAM_RD && t->DDRAM_WE) fprintf(stderr, "RD and WE together at %llu\n", (unsigned long long)cycle);
		}

		t->clk = 1;
		t->eval();
		t->clk = 0;
		t->eval();

		if (t->running && !run_start) run_start = cycle;

		// The log: print what's new
		uint64_t count = logmem[0];
		while (logged < count && logged < 0xFFF8) {
			uint64_t i = 8 + logged;
			char c = (char)(logmem[i / 8] >> (8 * (i % 8)));
			out += c;
			fputc(c, stdout);
			fflush(stdout);
			logged++;
		}
		if (out.size() >= 6 && out.compare(out.size() - 6, 6, "Done.\n") == 0) break;
	}
	fprintf(stderr, "stopped at cycle %llu, the CPU ran from cycle %llu\n",
	        (unsigned long long)cycle, (unsigned long long)run_start);
	delete t;
	return 0;
}
