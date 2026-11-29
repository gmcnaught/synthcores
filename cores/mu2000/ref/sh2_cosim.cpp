// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y2: S-MU2000's SH-2 replaced by srg320's SH_core (Verilated, cores/mu2000/sim/sh2_cosim.sv)
// and the SH7043 bus timing (BSC) from the hardware manual. Built into the reference only when
// SMU_COSIM is defined (cores/mu2000/ref/build.sh, MU2000_COSIM=1); MU2000_COSIM=1 at run time
// selects it. GPL-2.0-or-later because it links srg320's core; the reference tree built with it
// is a local test harness and is not distributed.
//
// One loop step is one CPU cycle (two clocks, CE on the first). A bus request is held for
// cost - 1 cycles (the bus-timing model below gives the cost when the request first appears);
// the device is read or written on the cycle the request completes, so S-MU2000's peripherals,
// the SWP30 sample boundary and its 440-cycle stall after a master SWP30 write all see the
// core's own cycles. Interrupts: S-MU2000's INTC gives the best pending level and vector; the
// request goes to the core when that level is above the core's mask (as srg320's SH7034 INTC
// does), and the source is taken (sh_intc_device::interrupt_taken) when the core's vector-read
// step reaches MA (INT_ACK).

#include "emu.h"
#include "mame/cpu/sh2.h"
#include "mame/cpu/sh7042.h"
#include "mame/cpu/sh_bsc.h"

#include "Vsh2_cosim.h"
#include "Vsh2_cosim___024root.h"
#include "Vsh2_cosim__Dpi.h"
#include "Vsh7043_periph_cosim.h"
#include "mame/cpu/sh_cmt.h"
#include "mame/cpu/sh_sci.h"
#include "mame/cpu/sh_intc.h"
#include "verilated.h"

#include <array>
#include <deque>
#include <map>

#include <cstdio>
#include <cstdlib>
#include <memory>
#include <vector>

namespace {

// ---- SH7043 bus timing (hardware manual REJ09B0044-0600O, section 10) ----------------------
// Costs are CPU cycles from the cycle the request appears to the cycle it completes, inclusive
// (1 = no wait). The external bus is shared by CS0-CS3 and DRAM; refreshes take it too.
struct bus_timing {
	sh_bsc_device *bsc = nullptr;
	u64 bus_free = 0;            // first cycle the external bus is free
	bool last_cs3_read = false;  // the last external bus cycle was a CS3 read (IW3 idle)
	bool row_open = false;
	u32 row = 0;
	u64 refresh_origin = 0, next_refresh = ~u64(0);
	u64 n_refresh = 0;

	static int area(u32 a)
	{
		if (a >= 0xfffff000u) return 10;                 // on-chip RAM
		if (a >= 0xffff8000u && a < 0xffff8800u) return 11;  // on-chip peripherals
		if ((a >> 24) == 0x01) return 4;                 // DRAM (16 MB at 01000000)
		if (a < 0x01000000u) return int(a >> 22);        // CS0-CS3, 4 MB each
		return 12;                                       // unused space
	}

	// on-chip peripheral access cycles (table 10.6): 2 for SCI, MTU, INTC, PFC, ports, CMT, A/D;
	// 3 for UBC, WDT, DMAC, DTC, cache (and the BSC's own registers, by address range)
	static int periph_cycles(u32 a)
	{
		const u32 o = a & 0xfff;
		if ((o >= 0x1a0 && o < 0x1c0) || (o >= 0x200 && o < 0x2c0) || (o >= 0x340 && o < 0x360) ||
		    (o >= 0x380 && o < 0x3d0) || (o >= 0x3d0 && o < 0x3e0) || (o >= 0x3e0 && o < 0x420))
			return 2;
		return 3;
	}

	void timer_reprogrammed(u64 now)
	{
		const u16 csr = bsc->rtcsr_r();
		static const unsigned div[8] = { 0, 2, 8, 32, 128, 512, 2048, 4096 };
		const unsigned d = div[(csr >> 2) & 7];
		if (!d || !(csr & 2) || (csr & 1)) { next_refresh = ~u64(0); return; }   // no CBR refresh
		refresh_origin = now;
		next_refresh = now + u64(d) * (u64(bsc->rtcor_r()) + 1 - bsc->rtcnt_r());
	}

	// run the refreshes due by cycle s; returns the first cycle the bus is free at or after s
	u64 bus_start(u64 s)
	{
		const u16 csr = bsc->rtcsr_r();
		static const unsigned div[8] = { 0, 2, 8, 32, 128, 512, 2048, 4096 };
		const u64 period = u64(div[(csr >> 2) & 7]) * (u64(bsc->rtcor_r()) + 1);
		while (next_refresh <= s && period) {
			const u64 r = std::max(next_refresh, bus_free);
			const unsigned tras = (bsc->dcr_r() >> 12) & 3;     // TRAS: 2.5..5.5 RAS cycles
			bus_free = r + 4 + tras;                              // TRp, TRr1..n, TRc, TRc (fig. 10.15)
			row_open = false;
			last_cs3_read = false;
			next_refresh += period;
			n_refresh++;
		}
		return std::max(s, bus_free);
	}

	// cost of an access of size bytes at a, requested at cycle now
	unsigned cost(u64 now, u32 a, int size, bool write)
	{
		const int ar = area(a);
		if (ar == 10) return 1;
		if (ar == 11) {
			const int width = ((a & 0xfff) >= 0x1a0 && (a & 0xfff) < 0x1c0) ? 1 : 2;   // SCI is 8-bit
			const int n = size > width ? size / width : 1;
			return unsigned(n * periph_cycles(a));
		}
		if (ar == 12) return 1;
		const u16 bcr1 = bsc->bcr1_r(), bcr2 = bsc->bcr2_r(), wcr1 = bsc->wcr1_r(), dcr = bsc->dcr_r();
		u64 s = bus_start(now);
		unsigned c = 0;
		if (ar == 4) {
			// DRAM: Tp (+Tpw with TPC), Tr (+Trw with RCD), Tc1, Tcw per DWR/DWW, Tc2
			const int width = (dcr & 8) ? 4 : (dcr & 4) ? 2 : 1;
			const int n = size > width ? size / width : 1;
			const unsigned col = 2 + ((write ? (dcr >> 10) : (dcr >> 8)) & 3);
			const unsigned shift = 9 + (dcr & 3);
			const u32 r = (a & 0xffffff) >> shift;
			const bool burst = dcr & 0x20, rasd = dcr & 0x10;
			for (int i = 0; i < n; i++) {
				const bool hit = burst && row_open && row == r;
				c += hit ? col : (1 + ((dcr >> 15) & 1)) + (1 + ((dcr >> 14) & 1)) + col;
				row = r;
				row_open = burst;   // page mode keeps the row; RAS up closes it after the access
			}
			if (burst && !rasd)
				row_open = false;   // RAS up mode: RAS goes high when DRAM access stops
			if (last_cs3_read && s < bus_free + ((bcr2 >> 14) & 3))
				s = bus_free + ((bcr2 >> 14) & 3);
			last_cs3_read = false;
		} else {
			// CS0-CS3: T1, Tw x W, T2, plus Th and Tf with the CS assert extension; a long access to
			// a narrower bus is several bus cycles that are not released
			int width;
			if (ar == 0) width = 4;   // CS0 32-bit (mode pins, on-chip ROM disabled)
			else if (bcr1 & (0x10 << ar)) width = 4;
			else width = (bcr1 & (1 << ar)) ? 2 : 1;
			const int n = size > width ? size / width : 1;
			const unsigned w = (wcr1 >> (4 * ar)) & 15;
			const unsigned ext = ((bcr2 >> ar) & 1) ? 2 : 0;
			c = unsigned(n) * (2 + w + ext);
			// idle after a CS3 read when this access is to another area or is a write (IW3)
			if (last_cs3_read && (ar != 3 || write)) {
				const unsigned iw = (bcr2 >> 14) & 3;
				if (s < bus_free + iw) s = bus_free + iw;
			}
			last_cs3_read = ar == 3 && !write;
		}
		bus_free = s + c;
		return unsigned(s - now) + c;
	}
};

// ---- Lockstep check (MU2000_COSIM_CHECK=1): S-MU2000's interpreter runs beside the core on its
// own (otherwise unused) CPU state. When the core retires instruction k, the interpreter executes
// one instruction; its data reads get the values the core read for k (address and size checked),
// its writes are compared with the core's for k, and then R0-R15, PR, SR, GBR and VBR are compared
// with the core's after k. An interrupt the core takes (its exception steps, tagged with the last
// instruction issued before them) is replayed in the interpreter before the handler's first
// instruction: push SR, push PC, set the mask to the accepted level, read the vector.
struct bus_access { u32 addr; int size; u32 value; };
struct group { std::deque<bus_access> reads, writes; std::deque<unsigned> levels; };   // levels: one per vector read
struct retire_rec { u32 seq, pc, ir; u64 cycle; std::array<u32, 17> r; };

// ---- Peripheral HDL check (MU2000_COSIM_PERIPH=1): the SH7043 peripheral HDL
// (sim/sh7043_periph_cosim.sv) sees every operation S-MU2000's peripheral sees, in the same order:
// a register read (after the reference's, values compared), a register write (before the
// reference's, since the reference's write ends with the global internal_update), and every
// catch-up (sh7042_device::internal_update, hooked). Interrupt raises are counted on both sides.
// The HDL's time advances one clock per CPU cycle (tick). Units so far: CMT, INTC, MTU (ch 0, 1, 3),
// SCI0/SCI1 (receive line changes are operations too; the transmit lines are compared every cycle).
// the reference SCIs' state for the log, and the board's analog inputs (set once the CPU exists)
void (*g_y2_sci_dbg)(int, u64 &, int &) = nullptr;
u16 (*g_y2_adc_in)(int) = nullptr;
u32 g_y2_port_ext[2] = {0, 0};   // the last values the reference's board gave port A and port E

struct periph_check {
	VerilatedContext ctx;
	Vsh7043_periph_cosim m{&ctx};
	u64 now = 0;
	u64 n_ops = 0, n_reads = 0, n_mismatch = 0;
	u64 hdl_irq[2] = {0, 0}, ref_irq[2] = {0, 0};
	u64 hdl_vec[256] = {}, ref_vec[256] = {};    // interrupt raises per vector (units with HDL)
	int ref_tx[2] = {1, 1};                      // the reference's SCI transmit lines
	u64 n_tx_edges[2] = {0, 0};
	std::deque<std::pair<int, int>> loop;        // MU2000_SCI_LOOP: (SCI, level) for the other SCI's receive line
	std::FILE *log = nullptr;                    // MU2000_COSIM_PERIPH_LOG

	bool sched = false;                          // MU2000_COSIM_SCHED: the HDL scheduler makes the catch-ups
	bool hwint = false;                          // MU2000_COSIM_HWINT: the HDL INTC takes the HDL units' raises and IRQ0/1
	u64 n_sched = 0, n_ref_cu = 0;
	void init()
	{
		m.sched_step = 0;
		m.hw_int = hwint;
		m.bq_valid = 0;
		m.brd_valid = 0;
		m.s4_valid = 0;
		m.clk = 0; m.rst_n = 1; m.tick = 0; m.x_op_valid = 0; m.now = 0;
		m.eval(); m.rst_n = 0; m.eval(); m.rst_n = 1; m.eval();
	}
	void clock() { m.clk = 1; m.eval(); m.clk = 0; m.eval(); }
	// clocks while a unit catches up: an SCI's divider phase (no operation), BSC refreshes (the query held)
	u64 n_busy = 0;
	void settle()
	{
		for (int i = 0; i < 256; i++) {
			m.now = now; m.tick = 0; m.x_op_valid = 0; m.brd_valid = 0; m.s4_valid = 0; m.sched_step = 0;
			m.eval();
			if (!m.periph_busy) return;
			collect();
			clock();
			n_busy++;
		}
		std::fprintf(stderr, "periph check: a unit stayed busy at cycle %llu\n", (unsigned long long)now);
	}
	// the units' interrupt raises on this clock (an operation's, or a scheduler catch-up's)
	void collect()
	{
		const unsigned irq = m.cmt_irq;
		const unsigned r0 = m.mtu_raise0, r1 = m.mtu_raise1, r3 = m.mtu_raise3;
		const unsigned s0 = m.sci_raise0, s1 = m.sci_raise1;
		const unsigned ad = m.adc_raise;
		hdl_irq[0] += irq & 1; hdl_irq[1] += (irq >> 1) & 1;
		hdl_vec[144] += irq & 1; hdl_vec[148] += (irq >> 1) & 1;
		hdl_vec[136] += ad & 1;
		hdl_vec[137] += (ad >> 1) & 1;
		for (int i = 0; i < 4; i++) {
			hdl_vec[128 + i] += (s0 >> i) & 1;
			hdl_vec[132 + i] += (s1 >> i) & 1;
		}
		for (int i = 0; i < 5; i++) {
			hdl_vec[88 + i] += (r0 >> i) & 1;
			hdl_vec[96 + i] += (r1 >> i) & 1;
			hdl_vec[112 + i] += (r3 >> i) & 1;
		}
	}
	// the scheduler's steps at the current time (sched mode): catch-ups it owes, then the new event time
	// top: at the top of the cycle, where the reference's run_cycles fires due events
	void pump(bool top = false)
	{
		if (!sched) return;
		m.sched_top = top;
		for (int i = 0; i < 64; i++) {
			settle();
			m.now = now; m.tick = 0; m.x_op_valid = 0; m.brd_valid = 0;
			m.eval();
			if (!m.sched_busy) return;
			m.sched_step = 1;
			m.eval();
			collect();
			clock();
			m.sched_step = 0;
			n_sched++;
		}
		std::fprintf(stderr, "periph check: the scheduler did not settle at cycle %llu\n", (unsigned long long)now);
	}
	void advance(u64 to)
	{
		while (now < to) {
			settle();
			m.now = now; m.tick = 1; m.x_op_valid = 0;
			clock();
			m.tick = 0;
			now++;
			settle();
			s4_timers();  // the top of the next cycle: the machine timers first, then the events
			pump(true);
		}
	}
	// one operation; returns the read value
	u16 op(unsigned kind, bool at_now, u32 addr, u16 wdata, u16 wmask, u64 at, unsigned vec = 0, unsigned line = 0,
	       bool state = false, bool size8 = false)
	{
		advance(at);
		settle();
		m.now = now; m.tick = 0;
		m.x_op_valid = 1; m.x_op_kind = kind; m.x_op_at_now = at_now; m.op_addr = addr; m.op_wdata = wdata; m.op_wmask = wmask;
		m.op_vec = vec; m.op_line = line; m.op_state = state; m.op_size8 = size8;
		m.port_ext_a = g_y2_port_ext[0];
		m.port_ext_e = u16(g_y2_port_ext[1]);
		if (g_y2_adc_in) {   // the board's analog inputs as the reference reads them now (pure callbacks)
			for (int i = 0; i < 8; i++) {
				const u32 v = g_y2_adc_in(i) & 0x3ff, b = 10 * i;
				m.adc_in[b >> 5] = (m.adc_in[b >> 5] & ~(0x3ffu << (b & 31))) | (v << (b & 31));
				if ((b & 31) > 22) m.adc_in[(b >> 5) + 1] = (m.adc_in[(b >> 5) + 1] & ~(0x3ffu >> (32 - (b & 31)))) | (v >> (32 - (b & 31)));
			}
		}
		m.eval();
		const unsigned irq = m.cmt_irq;
		const unsigned r0 = m.mtu_raise0, r1 = m.mtu_raise1, r3 = m.mtu_raise3;
		const unsigned s0 = m.sci_raise0, s1 = m.sci_raise1;
		collect();
		clock();
		m.x_op_valid = 0;
		settle();                 // the units' later clocks (MTU, CMT); then the read's value
		const u16 rd = m.rdata_q;
		pump();
		n_ops++;
		if (log)
			std::fprintf(log, "%llu %c%s %08x %04x/%04x v%u l%u=%d -> %04x irq %u mtu %x/%x/%x ev %llu sci %x/%x tx %u/%d%d ev %llu/%llu\n", (unsigned long long)now,
			             "RWCRLTX"[kind], at_now ? "@now" : "", addr, wdata, wmask, vec, line, state, rd, irq,
			             r0, r1, r3, (unsigned long long)m.mtu_next_event, s0, s1, unsigned(m.sci_txd), ref_tx[0], ref_tx[1],
			             (unsigned long long)m.sci_next_event0, (unsigned long long)m.sci_next_event1);
		if (log && g_y2_sci_dbg) {
			u64 e0, e1; int d0, d1;
			g_y2_sci_dbg(0, e0, d0); g_y2_sci_dbg(1, e1, d1);
			std::fprintf(log, "   hdl %07x/%07x  ref %07x/%07x ev %llu/%llu\n", unsigned(m.sci_dbg0), unsigned(m.sci_dbg1), d0, d1,
			             (unsigned long long)e0, (unsigned long long)e1);
		}
		return rd;
	}
	// the BSC's cost for an access starting at cycle at (compared with bus_timing::cost)
	u64 n_costs = 0;
	unsigned cost(u64 at, u32 addr, int size, bool wr)
	{
		advance(at);
		settle();
		m.now = now; m.tick = 0;
		m.x_op_valid = 0; m.bq_valid = 1; m.bq_addr = addr; m.bq_size = unsigned(size); m.bq_wr = wr;
		m.eval();
		for (int i = 0; i < 256 && m.bsc_hold; i++) {   // refreshes due first, one a clock
			clock();
			m.eval();
			n_busy++;
		}
		clock();                  // the query's first clock
		m.bq_valid = 0;
		m.eval();
		const unsigned c = m.bsc_cost;   // its cost, on the second
		clock();
		n_costs++;
		return c;
	}
	// an SCI4 operation (0 read, 1 write, 2 the timers due by now)
	u64 n_s4 = 0, n_s4_timers = 0;
	int ref_line[3] = {0, 0, 0};                 // the reference's IRQ0-2 lines (the INTC's inputs)
	u8 s4(unsigned kind, unsigned off, u8 data, u64 at)
	{
		advance(at);
		settle();
		m.now = now; m.tick = 0; m.x_op_valid = 0; m.brd_valid = 0;
		m.s4_valid = 1; m.s4_kind = kind; m.s4_off = off; m.s4_data = data;
		m.eval();
		clock();
		m.s4_valid = 0;
		settle();                 // the SCI4 takes the operation a clock later; then its read value
		const u8 r = m.s4_rdata;
		n_s4++;
		return r;
	}
	void s4_timers()
	{
		for (int i = 0; i < 64; i++) {
			settle();
			m.now = now; m.tick = 0; m.x_op_valid = 0; m.brd_valid = 0; m.s4_valid = 0;
			m.eval();
			if (!m.s4_due) return;
			m.s4_valid = 1; m.s4_kind = 2;
			m.eval();
			clock();
			m.s4_valid = 0;
			n_s4_timers++;
		}
	}
	// a board I/O operation (0 port E written, 1 port E read, 2 CS3 byte write, 3 CS3 byte read)
	u64 n_brd = 0;
	u16 brd(unsigned kind, u32 addr, u16 data, u64 at)
	{
		advance(at);
		settle();
		m.now = now; m.tick = 0; m.x_op_valid = 0;
		m.brd_valid = 1; m.brd_kind = kind; m.brd_addr = addr & 0xffffff; m.brd_data = data;
		m.eval();
		const u16 r = m.brd_rdata;
		clock();
		m.brd_valid = 0;
		n_brd++;
		return r;
	}
	void report(const char *what, u64 at, u32 addr)
	{
		n_mismatch++;
		if (n_mismatch <= 20)
			std::fprintf(stderr, "periph check: cycle %llu, %08x: %s\n", (unsigned long long)at, addr, what);
	}
};

static bool is_checked_periph(u32 a)
{
	return (a >= 0xffff83d0u && a < 0xffff83e0u)        // CMT
	    || (a >= 0xffff8348u && a < 0xffff835cu)        // INTC
	    || (a >= 0xffff8200u && a < 0xffff8300u)        // MTU
	    || (a >= 0xffff81a0u && a < 0xffff81a6u)        // SCI0
	    || (a >= 0xffff81b0u && a < 0xffff81b6u)        // SCI1
	    || (a >= 0xffff8400u && a < 0xffff8414u)        // A/D
	    || (a >= 0xffff8380u && a < 0xffff8390u)        // port A, PACRH, PACRL
	    || (a >= 0xffff8398u && a < 0xffff839eu)        // PBCR, PCCR
	    || (a >= 0xffff83b0u && a < 0xffff83b2u)        // port E DR
	    || (a >= 0xffff83b4u && a < 0xffff83bcu)        // port E IOR, PECR
	    || (a >= 0xffff83c8u && a < 0xffff83cau)        // IFCR
	    || (a >= 0xffff8620u && a < 0xffff8632u);       // BSC
}

// the MTU's 8-bit registers (the reference's map calls a byte handler for them; a word access
// to an even one is two byte calls, high first)
static bool reg8(u32 a)
{
	if ((a >= 0xffff81a0u && a < 0xffff81a6u) || (a >= 0xffff81b0u && a < 0xffff81b6u)) return true;   // SCI
	if (a >= 0xffff8410u && a < 0xffff8414u) return true;   // ADCSR0/1, ADCR0/1
	if (a < 0xffff8200u || a >= 0xffff8300u) return false;
	const u32 o = a & 0xfff;
	if (o >= 0x200 && o <= 0x20d) return true;
	if (o == 0x22c || o == 0x22d || o == 0x240 || o == 0x241) return true;
	const u32 l = o & 0xf;
	if ((o >> 4) == 0x26 || (o >> 4) == 0x28 || (o >> 4) == 0x2a) return l <= 5;
	return false;
}
// units whose raises the HDL check counts (vectors 88-92 MTU0, 96-100 MTU1, 112-116 MTU3, 144/148 CMT)
static bool checked_vec(int v) { return (v >= 88 && v <= 92) || (v >= 96 && v <= 100) || (v >= 112 && v <= 116) || v == 144 || v == 148 || (v >= 128 && v <= 137); }

struct cosim {
	VerilatedContext ctx;
	Vsh2_cosim top{&ctx};
	bus_timing bt;
	bool in_access = false;
	bool in_run = false;                         // inside cosim_run (the CPU's cycles), else the run loop's top
	unsigned remaining = 0;
	u32 key_a = 0; bool key_wr = false, key_id = false; unsigned key_ba = 0;
	u64 n_int = 0, n_cycles = 0, n_wait = 0;
	std::FILE *trace = nullptr;

	// lockstep check
	bool check = false;
	std::array<u32, 17> gpr{};                   // the core's R0-R15, PR in program order (WB)
	std::map<u32, std::vector<std::pair<int, u32>>> ctrl, ctrl_exc;   // seq -> (SR/GBR/VBR, value)
	std::map<u32, group> real_groups, exc_groups;
	std::deque<retire_rec> retires;
	u32 sr = 0xf0, gbr = 0, vbr = 0;             // the core's, rebuilt in program order
	u64 now = 0;
	u64 n_checked = 0, n_mismatch = 0, n_replayed_ints = 0;
	group *cur = nullptr;                        // the group the interpreter is consuming
	std::unique_ptr<periph_check> pc;            // MU2000_COSIM_PERIPH
	u32 cur_seq = 0;
	bool cur_bad = false;

	// one CPU cycle: one clock with CE (the MU2000's register file, hdl/sh2/sh2_regfile_1ce.sv, writes
	// both ports on the CE clock); MU2000_COSIM_CE2=1 adds a clock with CE low, as the Saturn drives it
	const bool ce2 = [] { const char *e = std::getenv("MU2000_COSIM_CE2"); return e && *e == '1'; }();
	void clock()
	{
		top.ce = 1; top.clk = 1; top.eval(); top.clk = 0; top.eval();
		if (ce2) { top.ce = 0; top.clk = 1; top.eval(); top.clk = 0; top.eval(); }
	}

	void reset()
	{
		top.clk = 0; top.rst_n = 1; top.res_n = 0; top.ce = 1;
		top.mem_rdata = 0; top.mem_wait = 0; top.int_lvl = 0; top.int_vec = 0; top.int_req = 0;
		top.eval();
		top.rst_n = 0; top.eval();
		top.rst_n = 1; top.eval();
		// R0-R15, PR, MACH and MACL 0, as the reference has them after reset (undefined on the chip)
		for (int r = 0; r < 17; r++) top.rootp->sh2_cosim__DOT__core__DOT__regfile__DOT__GR[r] = 0;
		top.rootp->sh2_cosim__DOT__core__DOT__regfile__DOT__GR0 = 0;
		top.rootp->sh2_cosim__DOT__mult__DOT__MACH = 0;
		top.rootp->sh2_cosim__DOT__mult__DOT__MACL = 0;
		for (int c = 0; c < 8; c++) { top.ce = c & 1; top.clk = 1; top.eval(); top.clk = 0; top.eval(); }
		top.res_n = 1;
		top.eval();
		in_access = false;
	}
};

// the board's devices and the on-chip peripherals (the accesses MU2000_COSIM_TRACE records)
bool is_dev(u32 a) { return (a >= 0x800000 && a < 0x1000000) || (a >= 0xffff8000u && a < 0xffffa000u); }

// byte lanes of a request: (address, size) from BA
bool lanes(u32 a, unsigned ba, u32 &addr, int &size, int &shift)
{
	a &= ~3u;
	switch (ba) {
	case 0xf: addr = a;     size = 4; shift = 0;  return true;
	case 0xc: addr = a;     size = 2; shift = 16; return true;
	case 0x3: addr = a | 2; size = 2; shift = 0;  return true;
	case 0x8: addr = a;     size = 1; shift = 24; return true;
	case 0x4: addr = a | 1; size = 1; shift = 16; return true;
	case 0x2: addr = a | 2; size = 1; shift = 8;  return true;
	case 0x1: addr = a | 3; size = 1; shift = 0;  return true;
	default: return false;
	}
}

} // namespace

bool sh2_device::cosim_enabled()
{
	const char *e = std::getenv("MU2000_COSIM");
	return e && *e && *e != '0';
}

static cosim *g_cosim = nullptr;

static bool want_check()
{
	const char *e = std::getenv("MU2000_COSIM_CHECK");
	return e && *e && *e != '0';
}

extern "C" svBit cosim_check_on() { return want_check(); }

static void cmt_irq_hook(int ch) { if (g_cosim && g_cosim->pc) g_cosim->pc->ref_irq[ch & 1]++; }
static u64 g_now_hook() ;
static void intc_raise_hook(int vec)
{
	if (!g_cosim || !g_cosim->pc) return;
	if (checked_vec(vec)) g_cosim->pc->ref_vec[vec & 255]++;
	if (g_cosim->pc->hwint && checked_vec(vec)) return;   // the HDL INTC takes the HDL unit's own raise
	g_cosim->pc->op(3, false, 0, 0, 0, g_now_hook(), unsigned(vec));
}
static void intc_line_hook(int line, int state)
{
	if (!g_cosim || !g_cosim->pc) return;
	if (line >= 0 && line < 3) g_cosim->pc->ref_line[line] = state != 0;
	if (g_cosim->pc->hwint && (line == 0 || line == 1)) {   // driven by the HDL SCI4
		if (g_cosim->pc->log) {
			g_cosim->pc->m.eval();
			std::fprintf(g_cosim->pc->log, "%llu ref IRQ%d=%d (HDL at %llu: SCI4 irq %x)\n", (unsigned long long)g_now_hook(), line, state,
			             (unsigned long long)g_cosim->pc->now, unsigned(g_cosim->pc->m.s4_irq));
		}
		return;
	}
	g_cosim->pc->op(4, false, 0, 0, 0, g_now_hook(), 0, unsigned(line), state != 0);
}
static void intc_taken_hook(int vec) { if (g_cosim && g_cosim->pc) g_cosim->pc->op(5, false, 0, 0, 0, g_now_hook(), unsigned(vec)); }

static sh2_device *g_cosim_cpu = nullptr;
static u64 g_now_hook() { return g_cosim_cpu ? g_cosim_cpu->total_cycles() : 0; }
static void port_read_hook(int port, u32 v)
{
	if (port == 16) g_y2_port_ext[0] = v;       // port A (port32 index 0)
	else if (port == 2) {                       // port E (port16 index 2): the LCD bus
		g_y2_port_ext[1] = v;
		if (g_cosim && g_cosim->pc) {
			const u16 h = g_cosim->pc->brd(1, 0, 0, g_now_hook());
			if (h != u16(v)) {
				char b[96];
				std::snprintf(b, sizeof b, "LCD bus read: HDL %04x, reference %04x", h, unsigned(u16(v)));
				g_cosim->pc->report(b, g_now_hook(), 0xffff83b0);
			}
		}
	}
}
static void port_write_hook(int port, u32 v)
{
	if (port == 2 && g_cosim && g_cosim->pc) g_cosim->pc->brd(0, 0, u16(v), g_now_hook());
}
static u16 adc_in_ref(int i) { return static_cast<sh7042_device *>(g_cosim_cpu)->do_read_adc(i); }
static void sci_dbg_ref(int k, u64 &ev, int &st)
{
	auto *sci = static_cast<sh7042_device *>(g_cosim_cpu)->sci(k);
	ev = sci->y2_clock_event();
	st = sci->y2_state();
}
static bool g_sci_loop = false;   // MU2000_SCI_LOOP: each SCI's transmit line drives the other's receive line
static void sci_tx_hook(int sci, int state)
{
	if (!g_cosim || !g_cosim->pc) return;
	auto &p = *g_cosim->pc;
	if (p.ref_tx[sci & 1] != state) p.n_tx_edges[sci & 1]++;
	p.ref_tx[sci & 1] = state;
	if (g_sci_loop) p.loop.push_back({1 - (sci & 1), state});
}
static void sci_rx_hook(int sci, int state)
{
	if (!g_cosim || !g_cosim->pc) return;
	// the Y4 replay bench (sim/mu2000_cpu_bench.cpp) applies MIDI-in line changes from the trace
	if (g_cosim->trace) std::fprintf(g_cosim->trace, "M %llu %d %d\n", (unsigned long long)g_now_hook(), sci & 1, state != 0);
	g_cosim->pc->op(6, false, 0, 0, 0, g_now_hook(), 0, unsigned(sci & 1), state != 0);
	// MIDI in comes at the top of a cycle (the run loop's midi_step): with patch 0009 an event it
	// makes due fires there, before the CPU's cycle
	if (!g_cosim->in_run) g_cosim->pc->pump(true);
}

// the INTC's request: the HDL's against the reference's (set_internal_interrupt)
void sh2_device::cosim_periph_compare(const char *where)
{
	cosim &c = *static_cast<cosim *>(m_cosim);
	if (!c.pc) return;
	c.pc->m.eval();
	const int hl = int(int8_t(u8(c.pc->m.intc_level) << 3) >> 3);
	const int hv = c.pc->m.intc_vector;
	const int rl = m_sh2_state->internal_irq_level;
	const int rv = m_internal_irq_vector;
	if (hl != rl || hv != rv) {
		char b[128];
		std::snprintf(b, sizeof b, "INTC request (%s): HDL level %d vector %d, reference level %d vector %d", where, hl, hv, rl, rv);
		c.pc->report(b, total_cycles(), 0xffff8348);
	}
}

void sh2_device::cosim_periph_catch_up(u64 current_time)
{
	cosim &c = *static_cast<cosim *>(m_cosim);
	if (!c.pc) return;
	const u64 tc = total_cycles();
	if (c.pc->sched) { c.pc->n_ref_cu++; return; }   // the HDL scheduler makes its own
	c.pc->op(2, current_time == tc, 0, 0, 0, tc);
}
extern "C" void cosim_ev_reg(unsigned n, unsigned v) { if (g_cosim && n < 17) g_cosim->gpr[n] = v; }
extern "C" void cosim_ev_ctrl(unsigned seq, svBit exc, unsigned which, unsigned v)
{
	if (g_cosim) (exc ? g_cosim->ctrl_exc : g_cosim->ctrl)[seq].push_back({int(which), v});
}
// MU2000_COSIM_COVERAGE=FILE (with MU2000_COSIM_CHECK=1): every opcode the core retires, counted,
// written at exit as "opcode count" lines (tools/sh2_coverage.py classifies them)
static std::vector<u64> *g_cov = nullptr;
static void cov_write()
{
	const char *f = std::getenv("MU2000_COSIM_COVERAGE");
	std::FILE *o = f ? std::fopen(f, "w") : nullptr;
	if (!o || !g_cov) return;
	for (unsigned i = 0; i < 0x10000; i++)
		if ((*g_cov)[i]) std::fprintf(o, "%04x %llu\n", i, (unsigned long long)(*g_cov)[i]);
	std::fclose(o);
}
extern "C" void cosim_ev_retire(unsigned seq, unsigned pc, unsigned ir)
{
	if (!g_cov && std::getenv("MU2000_COSIM_COVERAGE")) {
		g_cov = new std::vector<u64>(0x10000, 0);
		std::atexit(cov_write);
	}
	if (g_cov) (*g_cov)[ir & 0xffff]++;
	if (g_cosim) g_cosim->retires.push_back({seq, pc, ir, g_cosim->now, g_cosim->gpr});
}
static void cosim_report()
{
	if (g_cosim && std::getenv("MU2000_COSIM_STATS"))
		std::fprintf(stderr, "cosim: %llu cycles, %llu bus wait cycles, %llu interrupts, %llu refreshes\n",
		             (unsigned long long)g_cosim->n_cycles, (unsigned long long)g_cosim->n_wait,
		             (unsigned long long)g_cosim->n_int, (unsigned long long)g_cosim->bt.n_refresh);
	if (g_cosim && g_cosim->check)
		std::fprintf(stderr, "cosim check: %llu instructions checked against the interpreter, %llu interrupts replayed, "
		             "%llu mismatches\n", (unsigned long long)g_cosim->n_checked,
		             (unsigned long long)g_cosim->n_replayed_ints, (unsigned long long)g_cosim->n_mismatch);
	if (g_cosim && g_cosim->pc) {
		const periph_check &p = *g_cosim->pc;
		u64 mtu = 0, cmt = p.ref_vec[144] + p.ref_vec[148];
		for (int v = 88; v <= 116; v++) mtu += p.ref_vec[v];
		u64 sci = 0;
		for (int v = 128; v <= 135; v++) sci += p.ref_vec[v];
		std::fprintf(stderr, "periph A/D raises: ADI0 %llu ADI1 %llu\n", (unsigned long long)p.ref_vec[136], (unsigned long long)p.ref_vec[137]);
		std::fprintf(stderr, "periph board: %llu operations\n", (unsigned long long)p.n_brd);
		std::fprintf(stderr, "periph SCI4: %llu operations, %llu timer steps\n", (unsigned long long)p.n_s4, (unsigned long long)p.n_s4_timers);
		if (p.sched)
			std::fprintf(stderr, "periph scheduler: %llu steps; the reference made %llu catch-ups\n", (unsigned long long)p.n_sched,
			             (unsigned long long)p.n_ref_cu);
		std::fprintf(stderr, "periph BSC: %llu bus costs compared, refreshes HDL %u reference %llu; %llu catch-up clocks (BSC, SCI phase)\n",
		             (unsigned long long)p.n_costs, unsigned(const_cast<periph_check &>(p).m.bsc_n_refresh),
		             (unsigned long long)g_cosim->bt.n_refresh, (unsigned long long)p.n_busy);
		std::fprintf(stderr, "periph check: %llu operations, %llu reads compared, CMI raises HDL %llu/%llu reference %llu/%llu, "
		             "MTU raises %llu, SCI raises %llu, SCI tx edges %llu/%llu, %llu mismatches\n", (unsigned long long)p.n_ops, (unsigned long long)p.n_reads,
		             (unsigned long long)p.hdl_irq[0], (unsigned long long)p.hdl_irq[1],
		             (unsigned long long)p.ref_irq[0], (unsigned long long)p.ref_irq[1], (unsigned long long)mtu,
		             (unsigned long long)sci, (unsigned long long)p.n_tx_edges[0], (unsigned long long)p.n_tx_edges[1],
		             (unsigned long long)(p.n_mismatch + (p.hdl_irq[0] != p.ref_irq[0]) + (p.hdl_irq[1] != p.ref_irq[1])));
		(void)cmt;
		if (std::getenv("MU2000_COSIM_STATS"))
			std::fprintf(stderr, "periph SCI raises (ERI RXI TXI TEI): SCI0 %llu %llu %llu %llu, SCI1 %llu %llu %llu %llu\n",
			             (unsigned long long)p.ref_vec[128], (unsigned long long)p.ref_vec[129], (unsigned long long)p.ref_vec[130],
			             (unsigned long long)p.ref_vec[131], (unsigned long long)p.ref_vec[132], (unsigned long long)p.ref_vec[133],
			             (unsigned long long)p.ref_vec[134], (unsigned long long)p.ref_vec[135]);
	}
	if (g_cosim && g_cosim->trace)
		std::fflush(g_cosim->trace);
}

void sh2_device::cosim_reset()
{
	if (!m_cosim) {
		auto *c = new cosim;
		m_cosim = c;
		if (!g_cosim) { g_cosim = c; std::atexit(cosim_report); }
		if (const char *t = std::getenv("MU2000_COSIM_TRACE"); t && *t)
			c->trace = std::fopen(t, "w");
	}
	cosim &c = *static_cast<cosim *>(m_cosim);
	c.check = want_check();
	if (const char *e = std::getenv("MU2000_COSIM_PERIPH"); e && *e && *e != '0') {
		c.pc = std::make_unique<periph_check>();
		c.pc->init();
		if (const char *e2 = std::getenv("MU2000_COSIM_SCHED"); e2 && *e2 && *e2 != '0') c.pc->sched = true;
		if (const char *e3 = std::getenv("MU2000_COSIM_HWINT"); e3 && *e3 && *e3 != '0') { c.pc->hwint = true; c.pc->m.hw_int = 1; }
		if (const char *l = std::getenv("MU2000_COSIM_PERIPH_LOG"); l && *l)
			c.pc->log = std::fopen(l, "w");
		g_y2_cmt_irq = cmt_irq_hook;
		g_y2_intc_raise = intc_raise_hook;
		g_y2_intc_line = intc_line_hook;
		g_y2_intc_taken = intc_taken_hook;
		g_y2_sci_tx = sci_tx_hook;
		g_y2_sci_rx = sci_rx_hook;
		g_cosim_cpu = this;
		g_y2_sci_dbg = sci_dbg_ref;
		g_y2_adc_in = adc_in_ref;
		g_y2_port_read = port_read_hook;
		g_y2_port_write = port_write_hook;
		if (const char *l = std::getenv("MU2000_SCI_LOOP"); l && *l && *l != '0') g_sci_loop = true;
	}
	c.reset();
	c.bt = bus_timing();
	c.bt.bsc = cosim_bsc();
}

void sh2_device::cosim_run()
{
	cosim &c = *static_cast<cosim *>(m_cosim);
	auto &t = c.top;
	struct run_flag { bool &b; run_flag(bool &x) : b(x) { b = true; } ~run_flag() { b = false; } } rf(c.in_run);
	while (m_sh2_state->icount > 0) {
		const u64 now = total_cycles();
		c.now = now;
		if (c.pc) {
			// MU2000_SCI_LOOP: last cycle's transmit edges reach the other SCI's receive line now
			auto &lp = c.pc->loop;
			while (!lp.empty()) {
				const auto [k, v] = lp.front();
				lp.pop_front();
				static_cast<sh7042_device *>(this)->sci(k)->do_rx_w(v);
			}
			// the HDL at this cycle's top too (its due events fire there, as the reference's run loop
			// fired them before this cycle), so the INTC request compares like for like
			if (c.pc->hwint) c.pc->advance(now);
			cosim_periph_compare("cycle start");
		}
		// interrupt request from S-MU2000's INTC, compared with the core's mask
		const int lvl = m_sh2_state->internal_irq_level;
		// the bus outputs and the mask come from the core's registers: valid since the last clock
		t.int_lvl = lvl > 0 ? lvl : 0;
		t.int_vec = u8(m_internal_irq_vector);
		t.int_req = lvl > 0 && unsigned(lvl) > t.int_mask;
		bool wait = false;
		if (t.bus_req) {
			const u32 a = t.bus_a;
			const bool wr = t.bus_wr, id = t.bus_id;
			const unsigned ba = t.bus_ba;
			u32 addr = 0; int size = 4, shift = 0;
			if (!lanes(a, ba, addr, size, shift)) { addr = a & ~3u; size = 4; shift = 0; }
			if (!c.in_access || a != c.key_a || wr != c.key_wr || id != c.key_id || ba != c.key_ba) {
				c.in_access = true;
				c.key_a = a; c.key_wr = wr; c.key_id = id; c.key_ba = ba;
				const unsigned cost = c.bt.cost(now, addr, size, wr);
				c.remaining = cost - 1;
				if (c.pc) {
					const unsigned h = c.pc->cost(now, addr, size, wr);
					if (h != cost) {
						char b[96];
						std::snprintf(b, sizeof b, "bus cost of %d bytes (%s): HDL %u, reference %u", size, wr ? "write" : "read", h, cost);
						c.pc->report(b, now, addr);
					}
				}
			}
			if (c.remaining) {
				c.remaining--;
				wait = true;
				c.n_wait++;
			} else {
				c.in_access = false;
				group *g = nullptr;
				if (c.check && t.bus_ma) {
					if (t.tag_ma_real) g = &c.real_groups[t.tag_ma_seq];
					else if (t.tag_ma_exc) {
						g = &c.exc_groups[t.tag_ma_seq];
						if (!wr) g->levels.push_back(t.int_lvl_latch);
					}
				}
				if (wr && c.pc && is_checked_periph(addr)) {
					// 16-bit registers: a word, or a byte with the mask of its half (the reference's map)
					const u32 d0 = t.bus_wdata;
					auto w16 = [&](u32 a2, u16 v, u16 msk) {
						if (reg8(a2) && msk == 0xffff) {   // a pair of 8-bit registers
							c.pc->op(1, false, a2, v >> 8, 0xff, now, 0, 0, false, true);
							c.pc->op(1, false, a2 + 1, v & 0xff, 0xff, now, 0, 0, false, true);
						} else if (reg8(a2 + (msk == 0x00ff ? 1 : 0)) && msk != 0xffff)
							c.pc->op(1, false, a2 + (msk == 0x00ff ? 1 : 0), msk == 0x00ff ? (v & 0xff) : (v >> 8), 0xff, now, 0, 0, false, true);
						else
							c.pc->op(1, false, a2, v, msk, now);
					};
					if (size == 2) w16(addr, u16(d0 >> shift), 0xffff);
					else if (size == 1) w16(addr & ~1u, (addr & 1) ? u16(u8(d0 >> shift)) : u16(u8(d0 >> shift) << 8), (addr & 1) ? 0x00ff : 0xff00);
					else { w16(addr, u16(d0 >> 16), 0xffff); w16(addr + 2, u16(d0), 0xffff); }
				}
				const bool latch = c.pc && size == 1 && (addr == 0xc80000 || addr == 0xe00000 || addr == 0xd80000);
				const bool sci4 = c.pc && size == 1 && addr >= 0xf00000 && addr < 0xf00040;
				if (wr && sci4)
					c.pc->s4(1, addr - 0xf00000, u8(t.bus_wdata >> shift), now);
				if (wr && latch)
					c.pc->brd(2, addr, u8(t.bus_wdata >> shift), now);
				if (wr) {
					const u32 d = t.bus_wdata;
					if (size == 4) write_long(addr, d);
					else if (size == 2) write_word(addr, u16(d >> shift));
					else write_byte(addr, u8(d >> shift));
					if (g)
						g->writes.push_back({addr, size, size == 4 ? d : size == 2 ? u32(u16(d >> shift)) : u32(u8(d >> shift))});
					// a refresh timer write restarts the refresh schedule
					if ((addr & ~3u) == 0xffff862c || (addr & ~3u) == 0xffff8630)
						c.bt.timer_reprogrammed(now + 1);
					if (c.trace && is_dev(addr))
						std::fprintf(c.trace, "W %llu %d %08x %x\n", (unsigned long long)now, size, addr,
						             size == 4 ? d : size == 2 ? u32(u16(d >> shift)) : u32(u8(d >> shift)));
				} else {
					u32 v;
					if (size == 4) v = read_long(addr);
					else if (size == 2) v = u32(read_word(addr)) << shift;
					else v = u32(read_byte(addr)) << shift;
					t.mem_rdata = v;
					if (sci4) {
						const u8 h = c.pc->s4(0, addr - 0xf00000, 0, now);
						if (h != u8(v >> shift)) {
							char b[96];
							std::snprintf(b, sizeof b, "SCI4 read: HDL %02x, reference %02x", h, unsigned(u8(v >> shift)));
							c.pc->report(b, now, addr);
						}
					}
					if (latch) {
						const u16 h = c.pc->brd(3, addr, 0, now) & 0xff;
						if (h != u8(v >> shift)) {
							char b[96];
							std::snprintf(b, sizeof b, "board latch read: HDL %02x, reference %02x", h, unsigned(u8(v >> shift)));
							c.pc->report(b, now, addr);
						}
					}
					if (c.pc && is_checked_periph(addr)) {
						auto r16 = [&](u32 a2) -> u16 {
							if (reg8(a2)) {   // a pair of 8-bit registers: high, then low
								const u16 hi = c.pc->op(0, false, a2, 0, 0, now, 0, 0, false, true) & 0xff;
								const u16 lo = c.pc->op(0, false, a2 + 1, 0, 0, now, 0, 0, false, true) & 0xff;
								return u16(hi << 8 | lo);
							}
							return c.pc->op(0, false, a2, 0, 0, now);
						};
						u32 h;
						if (size == 2) h = r16(addr);
						else if (size == 1 && reg8(addr)) h = c.pc->op(0, false, addr, 0, 0, now, 0, 0, false, true) & 0xff;
						else if (size == 1) {
							const u16 x = c.pc->op(0, false, addr & ~1u, 0, 0, now);
							h = (addr & 1) ? (x & 0xff) : (x >> 8);
						}
						else h = u32(r16(addr)) << 16 | r16(addr + 2);
						const u32 ref = size == 4 ? v : size == 2 ? u32(u16(v >> shift)) : u32(u8(v >> shift));
						c.pc->n_reads++;
						if (h != ref) {
							char b[96];
							std::snprintf(b, sizeof b, "read %d bytes: HDL %x, reference %x", size, h, ref);
							c.pc->report(b, now, addr);
						}
					}
					if (g)
						g->reads.push_back({addr, size, size == 4 ? v : size == 2 ? u32(u16(v >> shift)) : u32(u8(v >> shift))});
					if (c.trace && is_dev(addr))
						std::fprintf(c.trace, "R %llu %d %08x %x\n", (unsigned long long)now, size, addr,
						             size == 4 ? v : size == 2 ? u32(u16(v >> shift)) : u32(u8(v >> shift)));
				}
			}
		} else
			c.in_access = false;
		t.mem_wait = wait;
		t.eval();
		const bool ack = t.int_ack;
		const u8 vec = t.int_vec;
		c.clock();
		if (ack) {
			c.n_int++;
			cosim_interrupt_taken(vec);
		}
		c.n_cycles++;
		if (c.pc) {
			if (c.pc->sched) {
				c.pc->advance(now);
				c.pc->pump();
				const u64 he = c.pc->m.sched_event_time, re = static_cast<sh7042_device *>(this)->event_cycles();
				if (he != re) {
					char b[96];
					std::snprintf(b, sizeof b, "event time: HDL scheduler %llu, reference %llu", (unsigned long long)he, (unsigned long long)re);
					c.pc->report(b, now, 0);
				}
			}
			cosim_periph_compare("cycle end");
			{
				u32 o[10];
				static_cast<sh7042_device *>(this)->y2_port_state(o);
				auto &mm = c.pc->m;
				if (mm.port_a_dr != o[0] || mm.port_a_io != o[1] || mm.port_e_dr != (o[2] & 0xffff) || mm.port_e_io != (o[3] & 0xffff) ||
				    mm.port_pfc != (o[4] << 16 | o[5] >> 16)) {
					char b[160];
					std::snprintf(b, sizeof b, "ports: HDL A %08x/%08x E %04x/%04x PFC %08x, reference A %08x/%08x E %04x/%04x PFC %08x",
					              unsigned(mm.port_a_dr), unsigned(mm.port_a_io), unsigned(mm.port_e_dr), unsigned(mm.port_e_io), unsigned(mm.port_pfc),
					              o[0], o[1], o[2], o[3], o[4] << 16 | o[5] >> 16);
					c.pc->report(b, now, 0xffff8380);
				}
			}
			{
				c.pc->advance(now);   // the HDL's timers up to this cycle
				const unsigned si = c.pc->m.s4_irq;
				const int h0 = (si & 3) != 0, h1 = (si >> 3) & 1;
				if (h0 != c.pc->ref_line[0] || h1 != c.pc->ref_line[1]) {
					char b[96];
					std::snprintf(b, sizeof b, "SCI4 IRQ0/IRQ1: HDL %d/%d, reference %d/%d", h0, h1, c.pc->ref_line[0], c.pc->ref_line[1]);
					c.pc->report(b, now, 0xf00000);
				}
			}
			for (int k = 0; k < 2; k++)
				if (int((c.pc->m.sci_txd >> k) & 1) != c.pc->ref_tx[k]) {
					char b[96];
					std::snprintf(b, sizeof b, "SCI%d transmit line: HDL %d, reference %d", k, int((c.pc->m.sci_txd >> k) & 1), c.pc->ref_tx[k]);
					c.pc->report(b, now, 0xffff81a0 + 0x10 * k);
				}
		}
		if (c.pc)
			for (int v = 64; v < 160; v++)
				if (c.pc->hdl_vec[v] != c.pc->ref_vec[v]) {
					char b[96];
					std::snprintf(b, sizeof b, "vector %d raised %llu times by the HDL, %llu by the reference", v,
					              (unsigned long long)c.pc->hdl_vec[v], (unsigned long long)c.pc->ref_vec[v]);
					c.pc->report(b, now, 0);
					c.pc->hdl_vec[v] = c.pc->ref_vec[v];
				}
		while (c.check && !c.retires.empty()) {
			cosim_shadow_step(&c.retires.front());
			c.retires.pop_front();
		}
		m_sh2_state->icount--;
	}
}

static void mismatch(cosim &c, const retire_rec &r, const char *what)
{
	c.n_mismatch++;
	c.cur_bad = true;
	if (c.n_mismatch <= 20)
		std::fprintf(stderr, "cosim check: instruction %u at %08x (%04x), cycle %llu: %s\n", r.seq, r.pc, r.ir,
		             (unsigned long long)r.cycle, what);
}

// the interpreter's data accesses while it shadows the core (sh2.cpp read_*/write_* call these)
u32 sh2_device::cosim_shadow_read(offs_t a, int size)
{
	cosim &c = *static_cast<cosim *>(m_cosim);
	if (!c.cur || c.cur->reads.empty()) {
		if (!c.cur_bad && c.n_mismatch < 20)
			std::fprintf(stderr, "cosim check: instruction %u: the interpreter reads %d bytes at %08x, the core read nothing more\n",
			             c.cur_seq, size, u32(a));
		c.n_mismatch += !c.cur_bad; c.cur_bad = true;
		return 0;
	}
	const bus_access x = c.cur->reads.front();
	c.cur->reads.pop_front();
	if (x.addr != u32(a) || x.size != size) {
		if (!c.cur_bad && c.n_mismatch < 20)
			std::fprintf(stderr, "cosim check: instruction %u: the interpreter reads %d bytes at %08x, the core %d at %08x\n",
			             c.cur_seq, size, u32(a), x.size, x.addr);
		c.n_mismatch += !c.cur_bad; c.cur_bad = true;
	}
	return x.value;
}

void sh2_device::cosim_shadow_write(offs_t a, u32 v, int size)
{
	cosim &c = *static_cast<cosim *>(m_cosim);
	if (!c.cur || c.cur->writes.empty()) {
		if (!c.cur_bad && c.n_mismatch < 20)
			std::fprintf(stderr, "cosim check: instruction %u: the interpreter writes %0*x to %08x, the core wrote nothing more\n",
			             c.cur_seq, size * 2, v, u32(a));
		c.n_mismatch += !c.cur_bad; c.cur_bad = true;
		return;
	}
	const bus_access x = c.cur->writes.front();
	c.cur->writes.pop_front();
	if (x.addr != u32(a) || x.size != size || x.value != v) {
		if (!c.cur_bad && c.n_mismatch < 20)
			std::fprintf(stderr, "cosim check: instruction %u: the interpreter writes %0*x (%d) to %08x, the core %0*x (%d) to %08x\n",
			             c.cur_seq, size * 2, v, size, u32(a), x.size * 2, x.value, x.size, x.addr);
		c.n_mismatch += !c.cur_bad; c.cur_bad = true;
	}
}

void sh2_device::cosim_shadow_step(const void *rp)
{
	cosim &c = *static_cast<cosim *>(m_cosim);
	const retire_rec &r = *static_cast<const retire_rec *>(rp);
	auto &st = *m_sh2_state;
	c.cur_bad = false;
	c.cur_seq = r.seq;
	// exception steps tagged with the instruction before this one: reset (seq 0) or an interrupt
	if (r.seq >= 1) {
		const u32 k = r.seq - 1;
		auto ctl = [&](std::map<u32, std::vector<std::pair<int, u32>>> &m, u32 upto) {
			for (auto it = m.begin(); it != m.end() && it->first <= upto; it = m.erase(it))
				for (auto &[w, v] : it->second) (w == 0 ? c.sr : w == 1 ? c.gbr : c.vbr) = v;
		};
		ctl(c.ctrl, k);
		auto e = c.exc_groups.find(k);
		if (e != c.exc_groups.end()) {
			// one entry per interrupt: a second one accepted before the handler's first instruction
			// issues (a higher level) is tagged with the same instruction
			while (k > 0 && (!e->second.reads.empty() || !e->second.writes.empty())) {
				c.cur = &e->second;
				const unsigned level = e->second.levels.empty() ? 15 : e->second.levels.front();
				if (!e->second.levels.empty()) e->second.levels.pop_front();
				m_shadow = true;
				st.r[15] -= 4;
				write_long(st.r[15], st.sr);
				st.r[15] -= 4;
				write_long(st.r[15], st.pc);
				st.sr = (st.sr & ~SH_I) | (level << 4);
				const u32 vaddr = e->second.reads.empty() ? st.vbr : e->second.reads.front().addr;
				st.pc = read_long(vaddr) & m_am;
				m_shadow = false;
				c.n_replayed_ints++;
				if (c.cur_bad) break;
			}
			c.exc_groups.erase(e);
		}
		ctl(c.ctrl_exc, k);
	}
	// the instruction itself
	auto g = c.real_groups.find(r.seq);
	group empty;
	c.cur = g != c.real_groups.end() ? &g->second : &empty;
	if (st.pc != r.pc) {
		char b[96];
		std::snprintf(b, sizeof b, "the interpreter is at %08x", st.pc);
		mismatch(c, r, b);
		st.pc = r.pc;
	}
	const u16 opcode = m_decrypted_program->read_word(st.pc);
	if (opcode != r.ir)
		mismatch(c, r, "the interpreter fetches a different opcode");
	if (st.m_delay) { st.pc = st.m_delay; st.m_delay = 0; }
	else st.pc += 2;
	m_shadow = true;
	const int icount = st.icount;      // the interpreter's own cycle counts must not move time
	execute_one(opcode);
	st.icount = icount;
	m_shadow = false;
	if (!c.cur->reads.empty() || !c.cur->writes.empty())
		mismatch(c, r, "the core made more data accesses than the interpreter");
	if (g != c.real_groups.end()) c.real_groups.erase(g);
	// state after it: SR/GBR/VBR from the EX writes of instructions up to this one
	for (auto it = c.ctrl.begin(); it != c.ctrl.end() && it->first <= r.seq; it = c.ctrl.erase(it))
		for (auto &[w, v] : it->second) (w == 0 ? c.sr : w == 1 ? c.gbr : c.vbr) = v;
	for (int i = 0; i < 16; i++)
		if (st.r[i] != r.r[i]) {
			char b[96];
			std::snprintf(b, sizeof b, "R%d interpreter %08x, core %08x", i, st.r[i], r.r[i]);
			mismatch(c, r, b);
			st.r[i] = r.r[i];
			break;
		}
	if (st.pr != r.r[16]) { mismatch(c, r, "PR differs"); st.pr = r.r[16]; }
	if ((st.sr & 0x3f3) != c.sr) {
		char b[96];
		std::snprintf(b, sizeof b, "SR interpreter %03x, core %03x", st.sr & 0x3f3, c.sr);
		mismatch(c, r, b);
		st.sr = (st.sr & ~0x3f3u) | c.sr;
	}
	if (st.gbr != c.gbr) { mismatch(c, r, "GBR differs"); st.gbr = c.gbr; }
	if (st.vbr != c.vbr) { mismatch(c, r, "VBR differs"); st.vbr = c.vbr; }
	c.n_checked++;
	c.cur = nullptr;
}

void sh2_device::cosim_stats(u64 &cycles, u64 &waits, u64 &ints, u64 &refreshes)
{
	if (!m_cosim) { cycles = waits = ints = refreshes = 0; return; }
	cosim &c = *static_cast<cosim *>(m_cosim);
	cycles = c.n_cycles; waits = c.n_wait; ints = c.n_int; refreshes = c.bt.n_refresh;
}

// Verilator wants a time source when no main() of its own is linked
double sc_time_stamp() { return 0; }
