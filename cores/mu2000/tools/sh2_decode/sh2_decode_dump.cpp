// SPDX-License-Identifier: GPL-2.0-or-later
// Writes the control table of srg320's SH-2 decoder (sh2_decode_dump.sv) for every opcode,
// T and delay-slot flag, and the reset sequence:
//
//   "SH2D" u32 version(1), u32 nsig
//   nsig signatures: u8 nstates, nstates x u64 control words (state 0..LST)
//   index: u32 [65536][T 0..1][DS 0..1] -> signature
//   reset: u8 nstates, nstates x u64
//
// The LST of state 0 decides the number of states (BT/BF decode LST from T at state 0).
#include "Vsh2_decode_dump.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <map>
#include <vector>

int main(int argc, char **argv)
{
    if (argc < 2) { std::fprintf(stderr, "usage: sh2_decode_dump <out.bin>\n"); return 2; }
    VerilatedContext ctx;
    Vsh2_decode_dump d(&ctx);
    auto eval = [&](unsigned ir, unsigned st, unsigned t, unsigned ds, unsigned res) {
        d.ir = ir; d.state = st; d.t = t; d.ds = ds; d.res = res; d.eval();
        return uint64_t(d.ctl);
    };
    auto seq = [&](unsigned ir, unsigned t, unsigned ds, unsigned res) {
        std::vector<uint64_t> v;
        const unsigned lst = eval(ir, 0, t, ds, res) & 7;
        for (unsigned s = 0; s <= lst; s++) v.push_back(eval(ir, s, t, ds, res));
        return v;
    };
    std::map<std::vector<uint64_t>, uint32_t> sig;
    std::vector<std::vector<uint64_t>> sigs;
    std::vector<uint32_t> index(65536 * 4);
    for (unsigned ir = 0; ir < 65536; ir++)
        for (unsigned t = 0; t < 2; t++)
            for (unsigned ds = 0; ds < 2; ds++) {
                auto v = seq(ir, t, ds, 0);
                auto [it, ins] = sig.emplace(v, uint32_t(sigs.size()));
                if (ins) sigs.push_back(v);
                index[ir * 4 + t * 2 + ds] = it->second;
            }
    auto reset = seq(0, 0, 0, 1);
    std::FILE *f = std::fopen(argv[1], "wb");
    if (!f) return 1;
    const uint32_t hdr[3] = {0x44324853u, 1, uint32_t(sigs.size())};
    std::fwrite(hdr, 4, 3, f);
    for (auto &v : sigs) {
        const uint8_t n = uint8_t(v.size());
        std::fwrite(&n, 1, 1, f);
        std::fwrite(v.data(), 8, n, f);
    }
    std::fwrite(index.data(), 4, index.size(), f);
    const uint8_t n = uint8_t(reset.size());
    std::fwrite(&n, 1, 1, f);
    std::fwrite(reset.data(), 8, n, f);
    std::fclose(f);
    std::printf("%zu signatures, reset %zu states\n", sigs.size(), reset.size());
    return 0;
}
