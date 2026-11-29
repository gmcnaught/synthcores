// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y4a replay bench: hdl/mu2000_cpu.sv (the CPU side: srg320's SH-2, the SH7043's
// peripherals, the SCI4 and the board I/O) runs the firmware from power-on on its own, against a
// trace of the co-simulation reference (S-MU2000 with srg320's core and its own peripherals,
// MU2000_COSIM_TRACE): every access to a device (on-chip registers FFFF8000-FFFF9FFF, and
// 800000-FFFFFF: the SWP30s, the SCI4, the latches) must come in the same order, at the same
// cycle, with the same size, address and value. The SWP30s are not here: their reads return the
// trace's values. MIDI-in line changes come from the trace (M records) at their cycles.
//
//   mu2000_cpu_bench <mu2000_flash.bin> <trace> [--cycles N] [--lat L] [--max-mismatch K]
//
// Profile (always printed): every clock by what it was spent on (a CPU cycle, a held cycle after
// an SWP30 write, or one of the stall causes below), and the clocks each 44.1 kHz sample's CPU
// cycles took (28,000,000 / 44,100 cycles a sample, as S-MU2000's run_sample) against the
// 1,133 clocks a sample has at 50 MHz, with the audio FIFO depth that would hide the overruns.
// --memlog FILE writes each memory request as 5 bytes (address, little-endian u32; kind: bit 0 a
// write, bits 1-3 the size, bits 4-5 the area: 0 ROM, 1 work RAM, 2 DRAM, 3 SWP30/other) for
// tools/mu2000_cache_sim.py.
//
// Memory: program ROM 000000-3FFFFF (the 4 MB flash image), work RAM 400000-43FFFF and DRAM
// 1000000-107FFFF, both zero at power-on as in the reference; a request is answered after L
// clocks (default 2).
#include "Vmu2000_cpu.h"
#include "Vmu2000_cpu___024root.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <algorithm>

namespace {
struct rec { char kind; uint64_t cycle; int size; uint32_t addr, value; int sci, state; };

struct trace_reader {
    std::FILE *f = nullptr;
    bool have = false;
    rec r{};
    bool next_line(rec &o)
    {
        char line[256];
        while (std::fgets(line, sizeof line, f)) {
            unsigned long long c;
            unsigned a, v;
            int s, k, st;
            if (line[0] == 'M' && std::sscanf(line + 1, "%llu %d %d", &c, &k, &st) == 3) {
                o = {'M', c, 0, 0, 0, k, st};
                return true;
            }
            if ((line[0] == 'R' || line[0] == 'W') && std::sscanf(line + 1, "%llu %d %x %x", &c, &s, &a, &v) == 4) {
                o = {line[0], c, s, a, v, 0, 0};
                return true;
            }
        }
        return false;
    }
};

bool is_dev(uint32_t a) { return (a >= 0x800000 && a < 0x1000000) || (a >= 0xffff8000u && a < 0xffffa000u); }
unsigned lane_shift(uint32_t a, int size) { return size == 4 ? 0 : size == 2 ? ((a & 2) ? 0 : 16) : (3 - (a & 3)) * 8; }
} // namespace

int main(int argc, char **argv)
{
    if (argc < 3) {
        std::fprintf(stderr, "usage: mu2000_cpu_bench <mu2000_flash.bin> <trace> [--cycles N] [--lat L] [--max-mismatch K]\n");
        return 2;
    }
    uint64_t max_cycles = ~0ull;
    int lat = 2, max_mm = 10, debug_clocks = 0;
    const char *memlog_path = nullptr;
    for (int i = 3; i < argc; i++) {
        if (!std::strcmp(argv[i], "--cycles") && i + 1 < argc) max_cycles = std::strtoull(argv[++i], nullptr, 0);
        else if (!std::strcmp(argv[i], "--lat") && i + 1 < argc) lat = std::atoi(argv[++i]);
        else if (!std::strcmp(argv[i], "--max-mismatch") && i + 1 < argc) max_mm = std::atoi(argv[++i]);
        else if (!std::strcmp(argv[i], "--debug") && i + 1 < argc) debug_clocks = std::atoi(argv[++i]);
        else if (!std::strcmp(argv[i], "--memlog") && i + 1 < argc) memlog_path = argv[++i];
    }
    std::vector<uint8_t> rom(0x400000), ram(0x40000, 0), dram(0x80000, 0);
    {
        std::FILE *f = std::fopen(argv[1], "rb");
        if (!f || std::fread(rom.data(), 1, rom.size(), f) != rom.size()) { std::fprintf(stderr, "cannot read %s\n", argv[1]); return 2; }
        std::fclose(f);
    }
    // the M records: one look-ahead in their own reader
    trace_reader tr, tm;
    tr.f = std::fopen(argv[2], "r");
    tm.f = std::fopen(argv[2], "r");
    if (!tr.f || !tm.f) { std::fprintf(stderr, "cannot read %s\n", argv[2]); return 2; }
    auto next_acc = [&](rec &o) { while (tr.next_line(o)) if (o.kind != 'M') return true; return false; };
    auto next_m = [&](rec &o) { while (tm.next_line(o)) if (o.kind == 'M') return true; return false; };
    rec pend_m{};
    bool have_m = next_m(pend_m);
    rec exp{};
    bool have_exp = next_acc(exp);

    VerilatedContext ctx;
    Vmu2000_cpu top(&ctx);
    auto *rp = top.rootp;
    top.clk = 0; top.rst_n = 1; top.run = 1; top.mem_ack = 0; top.mem_rdata = 0;
    top.midi_in = 3;
    top.keys = 0xffffffffffffull;
    top.port_a_pins = 0x0000ffff;
    // AN0/AN2 silence (0x39c), AN4 0 (MIDI), AN6 0x3ff (battery), others 0
    {
        const uint32_t an[8] = {0x39c, 0, 0x39c, 0, 0, 0, 0x3ff, 0};
        uint32_t w[3] = {0, 0, 0};
        for (int i = 0; i < 8; i++)
            for (int b = 0; b < 10; b++)
                if ((an[i] >> b) & 1) w[(10 * i + b) >> 5] |= 1u << ((10 * i + b) & 31);
        top.adc_in[0] = w[0]; top.adc_in[1] = w[1]; top.adc_in[2] = w[2];
    }
    top.eval();
    top.rst_n = 0; top.eval();
    top.rst_n = 1; top.eval();
    // as the co-simulation: R0-R15, PR, MACH and MACL 0 after reset (the reference's values; the
    // core's simulation start values differ, the chip's are undefined)
    for (int r = 0; r < 17; r++) rp->mu2000_cpu__DOT__core__DOT__regfile__DOT__GR[r] = 0;
    rp->mu2000_cpu__DOT__core__DOT__regfile__DOT__GR0 = 0;
    rp->mu2000_cpu__DOT__mult__DOT__MACH = 0;
    rp->mu2000_cpu__DOT__mult__DOT__MACL = 0;

    int mem_cnt = -1;
    uint64_t clocks = 0, n_acc = 0, n_mm = 0, n_mem = 0;
    int midi[2] = {1, 1};
    bool unknown_seen = false;
    // profile
    enum { P_CYCLE, P_HELD, P_TOP_S4, P_TOP_SCHED, P_TOP_MIDI, P_PUMP, P_DEV, P_POST, P_BUSY, P_INTC, P_REFRESH,
           P_COST, P_MEMDATA, P_MEMPORT, P_ONRAM, P_RUN, P_OTHER, P_N };
    static const char *const pname[P_N] = {"CPU cycle (CE)", "held cycle (SWP30 write)", "top: SCI4 timer",
        "top: scheduler step", "top: MIDI-in change", "scheduler catch-ups after an operation", "device operations",
        "interrupt taken", "a unit's later clocks (busy)", "INTC settling", "refresh hold", "waiting for the BSC cost",
        "waiting for memory data", "memory port busy (new read)", "on-chip RAM read", "pacer (run low)", "other"};
    uint64_t prof[P_N] = {};
    uint64_t n_trim = 0;              // operations a registers-only unit could not answer
    uint64_t cost_by[16][16] = {};
    uint64_t busy_by[9] = {};          // busy clocks by unit (several may be busy at once)
    uint64_t ops_by[8] = {};           // peripheral operations by kind
    static const char *bname[9] = {"input stage", "SCI0", "SCI1", "MTU", "CMT", "A/D 0", "A/D 1", "BSC", "SCI4"};   // BSC-cost waits by area (address bits 26-24, 11 on-chip peripherals) and lower bound
    std::vector<uint32_t> per_sample;            // clocks each sample's CPU cycles took
    uint64_t debt = 0, sample_end = 0, sample_clocks = 0;
    auto next_boundary = [&]() { debt += 28000000; const uint64_t c = debt / 44100; debt -= c * 44100; sample_end += c; };
    next_boundary();
    std::FILE *memlog = memlog_path ? std::fopen(memlog_path, "wb") : nullptr;
    uint64_t last_now = 0, last_progress = 0;
    auto mem_value = [&](uint32_t a, int size) -> uint32_t {
        auto rd8 = [&](uint32_t x) -> uint32_t {
            if (x < 0x400000) return rom[x];
            if (x >= 0x400000 && x < 0x440000) return ram[x - 0x400000];
            if (x >= 0x1000000 && x < 0x1080000) return dram[x - 0x1000000];
            return 0;
        };
        uint32_t v = 0;
        for (int i = 0; i < size; i++) v = v << 8 | rd8(a + i);
        return v;
    };
    auto mem_write = [&](uint32_t a, int size, uint32_t v) {
        for (int i = size - 1; i >= 0; i--, v >>= 8) {
            const uint32_t x = a + i;
            if (x >= 0x400000 && x < 0x440000) ram[x - 0x400000] = uint8_t(v);
            else if (x >= 0x1000000 && x < 0x1080000) dram[x - 0x1000000] = uint8_t(v);
        }
    };
    auto report = [&](const char *what, const rec &e, char k, uint64_t c, int s, uint32_t a, uint32_t v) {
        n_mm++;
        if (n_mm <= uint64_t(max_mm))
            std::fprintf(stderr, "mismatch (%s) at access %llu: HDL %c %llu %d %08x %x, reference %c %llu %d %08x %x\n", what,
                         (unsigned long long)n_acc, k, (unsigned long long)c, s, a, v, e.kind, (unsigned long long)e.cycle, e.size,
                         e.addr, e.value);
    };

    while (top.now < max_cycles) {
        // MIDI-in changes due at this cycle (the HDL applies them at the cycle's top)
        while (have_m && pend_m.cycle <= top.now) {
            midi[pend_m.sci] = pend_m.state;
            have_m = next_m(pend_m);
        }
        top.midi_in = (midi[1] << 1) | midi[0];
        // memory
        if (top.mem_req && mem_cnt < 0) {
            mem_cnt = lat;
            if (memlog) {
                const uint32_t a = top.mem_addr;
                const unsigned area = a < 0x400000 ? 0 : a < 0x440000 ? 1 : (a >= 0x1000000 && a < 0x1080000) ? 2 : 3;
                const uint8_t rec[5] = {uint8_t(a), uint8_t(a >> 8), uint8_t(a >> 16), uint8_t(a >> 24),
                                        uint8_t((top.mem_wr ? 1 : 0) | (unsigned(top.mem_size) << 1) | (area << 4))};
                std::fwrite(rec, 1, 5, memlog);
            }
        }
        if (top.mem_req && mem_cnt == 0) {
            const uint32_t a = top.mem_addr;
            const int size = top.mem_size;
            const bool swp = a >= 0x800000 && a < 0x804000;
            if (top.mem_wr) {
                const uint32_t v = size == 4 ? top.mem_wdata : size == 2 ? uint32_t(uint16_t(top.mem_wdata >> lane_shift(a, 2)))
                                                                         : uint32_t(uint8_t(top.mem_wdata >> lane_shift(a, 1)));
                if (!swp) mem_write(a, size, v);
            } else {
                uint32_t v;
                if (swp) v = (have_exp && exp.kind == 'R' && exp.addr == a) ? exp.value : 0;
                else v = mem_value(a, size);
                top.mem_rdata = v << lane_shift(a, size);
            }
            top.mem_ack = 1;
            n_mem++;
        } else
            top.mem_ack = 0;
        top.eval();
        // a device access completing on this clock (the CE clock of its last cycle)
        const bool done = rp->mu2000_cpu__DOT__res_cnt >= 8 && rp->mu2000_cpu__DOT__ce && !rp->mu2000_cpu__DOT__mem_wait_c &&
                          rp->mu2000_cpu__DOT__bus_req;
        if (done) {
            const uint32_t a = rp->mu2000_cpu__DOT__acc_addr;
            if (is_dev(a)) {
                const int size = rp->mu2000_cpu__DOT__acc_size;
                const bool wr = rp->mu2000_cpu__DOT__core_wr;
                const uint32_t sh = rp->mu2000_cpu__DOT__acc_shift;
                const uint32_t mask = size == 4 ? 0xffffffffu : size == 2 ? 0xffffu : 0xffu;
                const uint32_t v = wr ? (rp->mu2000_cpu__DOT__acc_wval & mask) : ((rp->mu2000_cpu__DOT__rd_val >> sh) & mask);
                const char k = wr ? 'W' : 'R';
                const uint64_t c = top.now;
                if (!have_exp) { std::fprintf(stderr, "the trace ended at access %llu\n", (unsigned long long)n_acc); break; }
                if (exp.kind != k || exp.cycle != c || exp.size != size || exp.addr != a || exp.value != v)
                    report(exp.kind != k || exp.addr != a || exp.size != size ? "access" : exp.cycle != c ? "cycle" : "value", exp, k, c, size, a, v);
                n_acc++;
                have_exp = next_acc(exp);
                if (n_mm >= uint64_t(max_mm)) break;
            }
        }
        {
            auto *r = rp;
            const int st = r->mu2000_cpu__DOT__st;
            int k;
            if (r->mu2000_cpu__DOT__ce && r->mu2000_cpu__DOT__tick) k = P_CYCLE;
            else if (r->mu2000_cpu__DOT__tick) k = P_HELD;
            else if (st == 1) k = r->mu2000_cpu__DOT__periph_busy ? P_BUSY : P_PUMP;
            else if (st == 3) k = r->mu2000_cpu__DOT__periph_busy ? P_BUSY : P_DEV;
            else if (st == 4) k = P_POST;
            else if (r->mu2000_cpu__DOT__periph_busy) k = P_BUSY;
            else if (st == 0 && r->mu2000_cpu__DOT__top_pending)
                k = r->mu2000_cpu__DOT__s4_valid ? P_TOP_S4 : r->mu2000_cpu__DOT__sched_step ? P_TOP_SCHED : P_TOP_MIDI;
            else if (!r->mu2000_cpu__DOT__intc_settled) k = P_INTC;
            else if (!top.run) k = P_RUN;
            else if (r->mu2000_cpu__DOT__rf_go || r->mu2000_cpu__DOT__bsc_hold) k = P_REFRESH;
            else if (r->mu2000_cpu__DOT__new_acc) k = P_MEMPORT;
            else if (r->mu2000_cpu__DOT__bus_req && !r->mu2000_cpu__DOT__c_known) {
                k = P_COST;
                const uint32_t ra = r->mu2000_cpu__DOT__r_addr;
                const int ar = ra >= 0xfffff000u ? 13 : ra >= 0xffff8000u ? 11 : int((ra >> 24) & 7);
                cost_by[ar][r->mu2000_cpu__DOT__r_lb & 15]++;
            }
            else if (r->mu2000_cpu__DOT__bus_req && r->mu2000_cpu__DOT__r_onram && !r->mu2000_cpu__DOT__rd_have) k = P_ONRAM;
            else if (r->mu2000_cpu__DOT__bus_req) k = P_MEMDATA;
            else k = P_OTHER;
            prof[k]++;
            sample_clocks++;
            if (k == P_BUSY) {
                const bool b[9] = {bool(r->mu2000_cpu__DOT__periph__DOT__xr_valid), bool(r->mu2000_cpu__DOT__periph__DOT__sci_busy0),
                                   bool(r->mu2000_cpu__DOT__periph__DOT__sci_busy1), bool(r->mu2000_cpu__DOT__periph__DOT__mtu_busy),
                                   bool(r->mu2000_cpu__DOT__periph__DOT__cmt_busy), bool(r->mu2000_cpu__DOT__periph__DOT__adc_busy0),
                                   bool(r->mu2000_cpu__DOT__periph__DOT__adc_busy1), bool(r->mu2000_cpu__DOT__periph__DOT__bsc_busy),
                                   bool(r->mu2000_cpu__DOT__s4_busy)};
                for (int u = 0; u < 9; u++) if (b[u]) busy_by[u]++;
            }
            if (r->mu2000_cpu__DOT__x_valid) ops_by[r->mu2000_cpu__DOT__x_kind & 7]++;
        }
        if (clocks < uint64_t(debug_clocks))
            std::fprintf(stderr, "clk %llu now %llu st %d ce %d tick %d bus_req %d a %08x ba %x wr %d rem %u in_acc %d dev %d rdh %d mreq %d mack %d wait %d hold %d q %u creq %d mbusy %d sleep %d pc %08x\n",
                         (unsigned long long)clocks, (unsigned long long)top.now, int(rp->mu2000_cpu__DOT__st), int(rp->mu2000_cpu__DOT__ce),
                         int(rp->mu2000_cpu__DOT__tick), int(rp->mu2000_cpu__DOT__bus_req), unsigned(rp->mu2000_cpu__DOT__bus_a),
                         unsigned(rp->mu2000_cpu__DOT__bus_ba), int(rp->mu2000_cpu__DOT__core_wr), unsigned(rp->mu2000_cpu__DOT__remaining),
                         int(rp->mu2000_cpu__DOT__in_acc), int(rp->mu2000_cpu__DOT__dev_done), int(rp->mu2000_cpu__DOT__rd_have),
                         int(top.mem_req), int(top.mem_ack), int(rp->mu2000_cpu__DOT__mem_wait_c), int(rp->mu2000_cpu__DOT__bsc_hold),
                         unsigned(rp->mu2000_cpu__DOT__bsc_cost), int(rp->mu2000_cpu__DOT__core_req), int(rp->mu2000_cpu__DOT__mult_busy),
                         int(rp->mu2000_cpu__DOT__sleep), unsigned(rp->mu2000_cpu__DOT__core__DOT__PC));
        top.clk = 1; top.eval();
        top.clk = 0; top.eval();
        clocks++;
        if (top.now >= sample_end) {
            per_sample.push_back(uint32_t(sample_clocks));
            sample_clocks = 0;
            next_boundary();
        }
        if (top.now != last_now) { last_now = top.now; last_progress = clocks; }
        else if (clocks - last_progress > 100000) {
            std::fprintf(stderr, "no progress for 100000 clocks at cycle %llu (state %d)\n", (unsigned long long)top.now,
                         int(rp->mu2000_cpu__DOT__st));
            n_mm++;
            break;
        }
        if (top.mem_ack) { top.mem_ack = 0; mem_cnt = -1; }
        else if (mem_cnt > 0) mem_cnt--;
        if (top.unknown_access && !unknown_seen) {
            std::fprintf(stderr, "unknown access near cycle %llu: %08x\n", (unsigned long long)top.now, unsigned(rp->mu2000_cpu__DOT__key_a));
            unknown_seen = true;
        }
        if (rp->mu2000_cpu__DOT__p_trim) {
            if (!n_trim) std::fprintf(stderr, "trimmed unit's operation near cycle %llu: %08x\n", (unsigned long long)top.now, unsigned(rp->mu2000_cpu__DOT__key_a));
            n_trim++;
        }
    }
    std::fprintf(stderr, "trimmed units' operations: %llu\n", (unsigned long long)n_trim);
    std::fprintf(stderr, "mu2000_cpu_bench: %llu cycles in %llu clocks (%.3f a cycle), %llu device accesses compared, "
                 "%llu memory requests, %llu mismatches\n", (unsigned long long)top.now, (unsigned long long)clocks,
                 top.now ? double(clocks) / double(top.now) : 0.0, (unsigned long long)n_acc, (unsigned long long)n_mem,
                 (unsigned long long)n_mm);
    if (memlog) std::fclose(memlog);
    std::fprintf(stderr, "profile (clocks, share):\n");
    for (int k = 0; k < P_N; k++)
        if (prof[k]) std::fprintf(stderr, "  %-40s %12llu  %6.2f%%\n", pname[k], (unsigned long long)prof[k], 100.0 * double(prof[k]) / double(clocks));
    for (int ar = 0; ar < 16; ar++)
        for (int lb = 0; lb < 16; lb++)
            if (cost_by[ar][lb]) std::fprintf(stderr, "  BSC-cost wait: area %2d, lower bound %2d: %llu\n", ar, lb, (unsigned long long)cost_by[ar][lb]);
    for (int u = 0; u < 9; u++)
        if (busy_by[u]) std::fprintf(stderr, "  busy clocks, %-12s %llu\n", bname[u], (unsigned long long)busy_by[u]);
    for (int u = 0; u < 8; u++)
        if (ops_by[u]) std::fprintf(stderr, "  peripheral operations, kind %d: %llu\n", u, (unsigned long long)ops_by[u]);
    if (!per_sample.empty()) {
        std::vector<uint32_t> v = per_sample;
        std::sort(v.begin(), v.end());
        double sum = 0;
        for (uint32_t x : v) sum += x;
        uint64_t over = 0;
        int64_t deficit = 0, worst = 0;
        size_t run = 0, worst_run = 0;
        for (uint32_t x : per_sample) {
            if (x > 1133) { over++; run++; worst_run = std::max(worst_run, run); } else run = 0;
            deficit = std::max<int64_t>(0, deficit + int64_t(x) - 1133);
            worst = std::max(worst, deficit);
        }
        auto pct = [&](double p) { return v[std::min(v.size() - 1, size_t(p * double(v.size())))]; };
        std::fprintf(stderr, "per sample (%zu samples, budget 1133 clocks at 50 MHz): mean %.1f, median %u, p99 %u, p99.9 %u, "
                     "max %u; %llu over budget (%.3f%%), longest run %zu; the deepest backlog %lld clocks = an audio FIFO of %lld samples\n",
                     v.size(), sum / double(v.size()), pct(0.5), pct(0.99), pct(0.999), v.back(), (unsigned long long)over,
                     100.0 * double(over) / double(v.size()), worst_run, (long long)worst, (long long)((worst + 1132) / 1133));
    }
    return n_mm ? 1 : 0;
}
