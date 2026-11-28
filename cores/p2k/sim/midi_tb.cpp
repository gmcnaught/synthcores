// SPDX-License-Identifier: GPL-3.0-or-later
// p2k_midi + UART1 (sim/midi_bench.sv): 400 MIDI bytes back to back while the CPU does not read the
// receive buffer for 60 ms (a flash write waiting for the flash save), then reads every byte as soon
// as USR says RxRDY. Usage: midi_tb [bypass]. Prints "received N of M (K in order), overrun O,
// dropped D"; exit 0 when all M arrive in order with no overrun.
#include "Vmidi_bench.h"
#include "verilated.h"
#include <cstdio>
#include <cstring>
#include <vector>

enum { USR1 = 0x144, UCR1 = 0x148, RB1 = 0x14c, UBG1 = 0x158, UBG2 = 0x15c };
static const int BIT = 32;               // clocks a bit (1 MHz, 31250 baud)
static Vmidi_bench *t;
static std::vector<int> sent;
static long cyc = 0;

static int level(long c) {
	const long t0 = 2000;
	if (c < t0) return 1;
	long b = (c - t0) / (10 * BIT), k = (c - t0) / BIT % 10;
	if (b >= (long)sent.size()) return 1;
	if (k == 0) return 0;
	if (k == 9) return 1;
	return (sent[b] >> (k - 1)) & 1;
}
static int access_(bool sel, bool wr, int offs, bool uds, bool lds, int din) {
	t->line = level(cyc);
	t->sel = sel; t->wr = wr; t->offs = offs & 0x3fe; t->uds = uds; t->lds = lds; t->din = din & 0xffff;
	t->clk = 0; t->eval();
	int dout = t->dout;
	t->clk = 1; t->eval();
	t->sel = 0; t->wr = 0;
	cyc++;
	return dout;
}
static void clk() { access_(false, false, 0, false, false, 0); }
static int rd8(int a) { int d = access_(true, false, a & ~1, !(a & 1), a & 1, 0); return a & 1 ? d & 0xff : d >> 8; }
static void wr8(int a, int d) { access_(true, true, a & ~1, !(a & 1), a & 1, (a & 1) ? d : d << 8); }

int main(int argc, char **argv) {
	bool bypass = argc > 1 && !strcmp(argv[1], "bypass");
	Verilated::commandArgs(argc, argv);
	t = new Vmidi_bench;
	for (int i = 0; i < 400; i++) sent.push_back(i % 3 == 0 ? (0x80 | (i >> 4 & 0x1F)) : (i * 37) & 0x7F);
	t->bypass = bypass; t->line = 1; t->reset = 1;
	for (int i = 0; i < 8; i++) clk();
	t->reset = 0; clk();
	wr8(UBG1, 0); wr8(UBG2, 1);          // 32 clocks a bit
	wr8(UCR1, 0x05);                     // RX and TX enable
	const long pause0 = 2000 + 100L * 10 * BIT, pause1 = pause0 + 60000;   // 60 ms at 1 MHz
	const long end = pause1 + (long)(sent.size() + 50) * 10 * BIT;
	std::vector<int> got;
	bool overrun = false;
	int poll = 0;
	while (cyc < end) {
		bool paused = cyc >= pause0 && cyc < pause1;
		if (!paused && ++poll >= 5) {
			poll = 0;
			int usr = rd8(USR1);
			if (usr & 0x10) overrun = true;
			if (usr & 0x01) got.push_back(rd8(RB1));
		} else clk();
	}
	size_t ok = 0;
	while (ok < got.size() && ok < sent.size() && got[ok] == sent[ok]) ok++;
	fprintf(stderr, "%s: received %zu of %zu (%zu in order), overrun %d, dropped %d\n",
	        bypass ? "bypass" : "p2k_midi", got.size(), sent.size(), ok, overrun, (int)t->dropped);
	bool pass = got.size() == sent.size() && ok == sent.size() && !overrun;
	delete t;
	return pass ? 0 : 1;
}
