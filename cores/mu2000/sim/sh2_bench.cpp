// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y1 bench driver: runs a program image on srg320's SH-2 (sh2_bench.sv) and prints the
// same records as the reference's y0trace:
//
//   I <pc> <opcode> R0..R15 SR GBR VBR PR MACH MACL <cycle>     after each instruction
//   W <cycle> <size 1|2|4> <address> <data>                      each write, before its I line
//
// <cycle> here is the HDL's clock count at the retire point (W: at the write), counted from the
// release of reset. The memory map is the MU2000's as the test programs use it: the image as
// ROM from 000000, work RAM 400000-43FFFF (zero at start, as in the reference).
//
//   sh2_bench <image> <max instructions> [--stop-pc <hex>] [--waits ROM,RAM] [--issue]
//
// --waits gives wait states per access for ROM and RAM (default 0,0). --issue also prints
// "X <seq> <pc> <op> <cycle>" when an instruction enters EX.

#include "Vsh2_bench.h"
#include "verilated.h"
#include "svdpi.h"
#include "Vsh2_bench___024root.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace {

std::vector<uint8_t> rom(0x400000, 0), ram(0x40000, 0);
int rom_waits = 0, ram_waits = 0;
bool print_issue = false;
uint32_t debug_from = ~0u;
uint32_t cur_cycle = 0;

struct wr { uint32_t cycle; int size; uint32_t addr, data; };
struct inst {
    uint32_t pc = 0, op = 0, cycle = 0;
    bool retired = false;
    uint32_t r[17] = {};            // R0-R15, PR after it
    std::vector<wr> writes;
};
std::map<uint32_t, inst> insts;          // by sequence number
uint32_t gpr[17];                       // shadow register file, in program order
std::map<uint32_t, std::vector<std::pair<int, uint32_t>>> ctrl;   // seq -> (SR=0/GBR=1/VBR=2, value)
std::map<uint32_t, std::pair<uint32_t, uint32_t>> mac;            // seq -> last MACH, MACL
uint32_t last_retired = 0;
bool bad_access = false;

uint32_t rd32(uint32_t a)
{
    a &= ~3u;
    const uint8_t *p = nullptr;
    if (a < rom.size()) p = &rom[a];
    else if (a >= 0x400000 && a < 0x400000 + ram.size()) p = &ram[a - 0x400000];
    if (!p) {
        if (!bad_access) std::fprintf(stderr, "read outside the map: %08x (cycle %u)\n", a, cur_cycle);
        bad_access = true;
        return 0;
    }
    return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
}

} // namespace

extern "C" unsigned mem_read(unsigned addr, svBit) { return rd32(addr); }

extern "C" int mem_waits(unsigned addr, svBit, svBit)
{
    return addr < 0x400000 ? rom_waits : ram_waits;
}

extern "C" void mem_write(unsigned seq, unsigned addr, unsigned data, unsigned ba)
{
    int size = 0;
    uint32_t a = addr, d = 0;
    switch (ba) {
    case 0xf: size = 4; a = addr & ~3u; d = data; break;
    case 0xc: size = 2; a = (addr & ~3u) | 0; d = data >> 16; break;
    case 0x3: size = 2; a = (addr & ~3u) | 2; d = data & 0xffff; break;
    case 0x8: size = 1; a = (addr & ~3u) | 0; d = data >> 24; break;
    case 0x4: size = 1; a = (addr & ~3u) | 1; d = (data >> 16) & 0xff; break;
    case 0x2: size = 1; a = (addr & ~3u) | 2; d = (data >> 8) & 0xff; break;
    case 0x1: size = 1; a = (addr & ~3u) | 3; d = data & 0xff; break;
    default:
        std::fprintf(stderr, "write with byte enables %x at %08x\n", ba, addr);
        return;
    }
    if (a >= 0x400000 && a < 0x400000 + ram.size()) {
        for (int i = 0; i < size; i++)
            ram[a - 0x400000 + i] = uint8_t(d >> (8 * (size - 1 - i)));
    } else {
        if (!bad_access) std::fprintf(stderr, "write outside RAM: %08x (cycle %u)\n", a, cur_cycle);
        bad_access = true;
    }
    insts[seq].writes.push_back({cur_cycle, size, a, d});
}

extern "C" void ev_issue(unsigned seq, unsigned pc, unsigned ir, unsigned, unsigned cycle)
{
    inst &i = insts[seq];
    i.pc = pc;
    i.op = ir;
    if (print_issue) std::printf("X %u %08x %04x %u\n", seq, pc, ir, cycle);
}

extern "C" void ev_reg(unsigned, unsigned n, unsigned v)
{
    if (n < 17) gpr[n] = v;
}

extern "C" void ev_ctrl(unsigned seq, unsigned which, unsigned v) { ctrl[seq].push_back({int(which), v}); }

extern "C" void ev_mac(unsigned seq, unsigned mach, unsigned macl) { mac[seq] = {mach, macl}; }

extern "C" void ev_retire(unsigned seq, unsigned pc, unsigned ir, unsigned cycle)
{
    inst &i = insts[seq];
    if (i.pc != pc || i.op != ir)
        std::fprintf(stderr, "retire of %u: pc/op %08x %04x, issued as %08x %04x\n", seq, pc, ir, i.pc, i.op);
    i.retired = true;
    i.cycle = cycle;
    std::memcpy(i.r, gpr, sizeof gpr);
    last_retired = seq;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        std::fprintf(stderr, "usage: sh2_bench <image> <max instructions> [--stop-pc <hex>] [--waits ROM,RAM] [--issue]\n");
        return 2;
    }
    const uint64_t max = std::strtoull(argv[2], nullptr, 0);
    uint32_t stop_pc = ~0u;
    for (int i = 3; i < argc; i++) {
        if (!std::strcmp(argv[i], "--stop-pc") && i + 1 < argc) stop_pc = uint32_t(std::strtoul(argv[++i], nullptr, 16));
        else if (!std::strcmp(argv[i], "--waits") && i + 1 < argc) std::sscanf(argv[++i], "%d,%d", &rom_waits, &ram_waits);
        else if (!std::strcmp(argv[i], "--issue")) print_issue = true;
        else if (!std::strcmp(argv[i], "--debug") && i + 1 < argc) debug_from = uint32_t(std::strtoul(argv[++i], nullptr, 0));
        else { std::fprintf(stderr, "unknown argument: %s\n", argv[i]); return 2; }
    }
    std::FILE *f = std::fopen(argv[1], "rb");
    if (!f) { std::fprintf(stderr, "cannot open %s\n", argv[1]); return 1; }
    const size_t n = std::fread(rom.data(), 1, rom.size(), f);
    std::fclose(f);
    if (!n) { std::fprintf(stderr, "empty image\n"); return 1; }

    VerilatedContext ctx;
    Vsh2_bench top(&ctx);
    // rst_n 1 -> 0 -> 1: the core's asynchronous resets need a falling edge
    top.clk = 0; top.rst_n = 1; top.res_n = 0; top.cycle = 0;
    top.eval();
    top.rst_n = 0;
    top.eval();
    top.rst_n = 1;
    top.eval();
    // Initial state as the reference has it after reset: R0-R14, PR, MACH and MACL 0 (the core's
    // simulation copies start at other values; on the chip they are undefined after a reset)
    std::memset(gpr, 0, sizeof gpr);
    for (int r = 0; r < 17; r++) top.rootp->sh2_bench__DOT__core__DOT__regfile__DOT__GR[r] = 0;
    top.rootp->sh2_bench__DOT__core__DOT__regfile__DOT__GR0 = 0;
    top.rootp->sh2_bench__DOT__mult__DOT__MACH = 0;
    top.rootp->sh2_bench__DOT__mult__DOT__MACL = 0;
    top.ce = 1;
    for (int c = 0; c < 8; c++) { top.ce = c & 1; top.clk = 1; top.eval(); top.clk = 0; top.eval(); }
    top.res_n = 1;
    top.eval();

    const char *ce1_env = std::getenv("SH2_BENCH_CE1");
    const bool ce1 = ce1_env && *ce1_env == '1';
    uint32_t cycle = 0;
    const uint64_t limit_cycles = max * 64 + 1000;
    bool stopped = false;
    while (cycle < limit_cycles) {
        cur_cycle = cycle;
        top.cycle = cycle;
        top.dbg = cycle >= debug_from && cycle < debug_from + 40;
        // two clocks per CPU cycle, CE on the first, as the Saturn drives the core; with
        // SH2_BENCH_CE1=1 one clock per cycle, CE on every clock (hdl/sh2/sh2_regfile_1ce.sv)
        top.ce = 1;
        top.clk = 1; top.eval();
        top.clk = 0; top.eval();
        if (!ce1) {
            top.ce = 0;
            top.clk = 1; top.eval();
            top.clk = 0; top.eval();
        }
        cycle++;
        if (last_retired && insts[last_retired].pc == stop_pc) { stopped = true; break; }
        if (last_retired >= max) break;
    }
    if (!stopped && stop_pc != ~0u)
        std::fprintf(stderr, "did not reach the stop PC (%u instructions in %u cycles)\n", last_retired, cycle);

    // Program-order state: SR/GBR/VBR and MACH/MACL after every instruction
    uint32_t sr = 0xf0, gbr = 0, vbr = 0, mach = 0, macl = 0;
    // seq 0: changes before the first instruction (the reset sequence's VBR and SR)
    auto ci = ctrl.begin();
    auto mi = mac.begin();
    for (auto &[seq, i] : insts) {
        if (!i.retired) break;
        for (; ci != ctrl.end() && ci->first <= seq; ci++)
            for (auto &[w, v] : ci->second) (w == 0 ? sr : w == 1 ? gbr : vbr) = v;
        for (; mi != mac.end() && mi->first <= seq; mi++) { mach = mi->second.first; macl = mi->second.second; }
        for (const wr &w : i.writes)
            std::printf("W %u %d %08x %0*x\n", w.cycle, w.size, w.addr, w.size * 2, w.data);
        std::printf("I %08x %04x", i.pc, i.op);
        for (int r = 0; r < 16; r++) std::printf(" %08x", i.r[r]);
        std::printf(" %08x %08x %08x %08x %08x %08x %u\n", sr, gbr, vbr, i.r[16], mach, macl, i.cycle);
    }
    return bad_access ? 1 : 0;
}
