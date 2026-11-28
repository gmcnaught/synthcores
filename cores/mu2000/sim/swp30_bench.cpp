// SPDX-License-Identifier: GPL-2.0-or-later
// SWP30 HDL bench (milestone Y3): hdl/swp30 against the reference (ref/swp30, S-MU2000's model),
// sample by sample, on a stimulus (tools/swp30_stimgen.py).
//   swp30_bench WAVE STIM [--wlat N] [--vcheck] [--quiet] [--profile]
// Checks every sample's 64 voice outputs and 32 mixer outputs, every read, the number of wave
// words read, and with --vcheck every voice record (hdl/swp30/swp30_pkg.sv voice_t) after every
// sample. --profile prints the clocks the voice stage (C) spends per state. Wave memory: a request
// may come every clock; each is answered, in order, --wlat clocks after it is seen (default 2).
// Prints "identical N samples" or the first differences, with clocks a sample and the wave reads
// a sample.
#include "Vswp30.h"
#include "Vswp30___024root.h"
#include "swp30_probe.h"
#include "verilated.h"

#include <algorithm>
#include <deque>

template<typename W> static uint64_t bits(const W &w, int lsb, int width) {
    uint64_t v = 0;
    for (int i = 0; i < width; i++) v |= uint64_t((w[(lsb + i) / 32] >> ((lsb + i) % 32)) & 1) << i;
    return v;
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s WAVE STIM [--wlat N] [--vcheck] [--quiet]\n", argv[0]); return 2; }
    int wlat = 2;
    bool vchk = false, quiet = false, prof = false;
    uint64_t eng = 0, eng_sum = 0, eng_max = 0;
    uint64_t hist[64] = {}, nactive = 0, f2dec = 0, f2dec_s = 0, f2dec_at_max = 0, f2dec_max = 0;
    for (int i = 3; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--wlat" && i + 1 < argc) wlat = atoi(argv[++i]);
        else if (a == "--vcheck") vchk = true;
        else if (a == "--quiet") quiet = true;
        else if (a == "--profile") prof = true;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 1; }
    std::vector<uint8_t> wave;
    { uint8_t b[1 << 16]; size_t k; while ((k = fread(b, 1, sizeof b, f)) > 0) wave.insert(wave.end(), b, b + k); }
    fclose(f);
    if (wave.empty() || (wave.size() & (wave.size() - 1))) { fprintf(stderr, "wave size must be a power of two\n"); return 1; }
    const size_t wmask = wave.size() - 1;
    uint64_t total;
    auto acc = load_stim(argv[2], total);

    // the HDL's tables (tools/swp30_tables.py) are checked through the outputs; the reference's
    // tables must equal the generator's formulas, which the first differing sample would show

    auto *ref = new RefChip(wave.data(), wave.size());
    using WS = flat_space<25, 2, -2>;
    size_t rai = 0;
    std::vector<uint16_t> ref_reads;          // in access order
    auto ref_upto = [&](uint64_t n) {         // accesses that act once n samples exist
        while (rai < acc.size() && acc[rai].n <= n) {
            uint16_t v = ref->access(acc[rai]);
            if (acc[rai].op == 'r') ref_reads.push_back(v);
            rai++;
        }
    };

    int total_bits = 0;
    for (auto &fd : VFIELDS) total_bits += fd.width;

    Verilated::commandArgs(argc, argv);
    auto *h = new Vswp30;
    h->rst = 1; h->cmd_valid = 0; h->wv_ack = 0;
    for (int i = 0; i < 4; i++) { h->clk = 0; h->eval(); h->clk = 1; h->eval(); }
    h->rst = 0;

    size_t ci = 0, nread = 0;
    uint64_t nsmp = 0, clk = 0, last_clk = 0, sum_clk = 0, max_clk = 0;
    uint64_t wreads = 0, wsum = 0, wmax = 0, wbad = 0;
    std::deque<std::pair<uint64_t, uint32_t>> wq;   // (due clock, word address)
    uint64_t wq_max = 0;
    int32_t hvo[64] = {};
    int fails = 0;
    auto fail = [&](const char *fmt, auto... a) {
        if (fails++ < 20 && !quiet) { fprintf(stderr, fmt, a...); fputc('\n', stderr); }
    };
    const uint64_t limit = total * 200000ull + 1000000ull;
    while ((ci <= acc.size() || nsmp < total) && clk < limit && fails == 0) {
        h->clk = 0;
        h->eval();
        // command: the accesses, then GEN up to the total
        h->cmd_valid = ci <= acc.size();
        if (ci < acc.size()) {
            const Acc &a = acc[ci];
            h->cmd_kind = a.op == 'w' ? 1 : a.op == 'r' ? 2 : 3;
            h->cmd_n = uint32_t(a.n); h->cmd_addr = a.addr; h->cmd_data = a.data;
        } else if (ci == acc.size()) {
            h->cmd_kind = 0; h->cmd_n = uint32_t(total); h->cmd_addr = 0; h->cmd_data = 0;
        }
        // wave memory: requests answered in order, wlat clocks after they are seen
        h->wv_ack = 0;
        if (h->wv_req) wq.emplace_back(clk + uint64_t(wlat), h->wv_addr);
        wq_max = std::max<uint64_t>(wq_max, wq.size());
        if (!wq.empty() && wq.front().first <= clk) {
            size_t a = (size_t(wq.front().second) << 2) & wmask & ~size_t(3);
            uint32_t d;
            memcpy(&d, &wave[a], 4);
            h->wv_data = d; h->wv_ack = 1; wreads++;
            wq.pop_front();
        }
        h->eval();
        h->clk = 1;
        h->eval();
        clk++;
        {
            unsigned e = h->rootp->swp30__DOT__st & 31;
            if (e == 13 || e == 14) eng++;                 // E_RUN, E_MEND: the sample itself
        }
        if (prof) {
            unsigned stv = h->rootp->swp30__DOT__cst & 15;
            hist[stv]++;
            if ((h->rootp->swp30__DOT__f2st & 7) == 4) { f2dec++; f2dec_s++; }
        }
        if (h->vo_valid) hvo[h->vo_chan] = int32_t(h->vo_data);
        if (h->cmd_ready) {
            if (ci < acc.size() && acc[ci].op == 'r') {
                ref_upto(acc[ci].n);
                // the read is the (nread)-th read in access order
                uint16_t want = ref_reads[nread++];
                if (h->rd_data != want)
                    fail("read %03x after %llu samples: HDL %04x, reference %04x", acc[ci].addr,
                         (unsigned long long)acc[ci].n, h->rd_data, want);
            }
            ci++;
        }
        if (h->smp_valid) {
            ref_upto(nsmp);
            uint64_t w0 = WS::s_dword_reads;
            ref->sample();
            uint64_t rw = WS::s_dword_reads - w0;
            if (rw != wreads) { wbad++; fail("sample %llu: wave reads HDL %llu, reference %llu", (unsigned long long)nsmp, (unsigned long long)wreads, (unsigned long long)rw); }
            wsum += wreads; wmax = std::max(wmax, wreads); wreads = 0;
            for (int i = 0; i < 64; i++)
                if (hvo[i] != ref->voice[i]) fail("sample %llu: voice %d HDL %d, reference %d", (unsigned long long)nsmp, i, hvo[i], ref->voice[i]);
            for (int i = 0; i < 32; i++)
                if (int32_t(h->mix_out[i]) != ref->mix[i]) fail("sample %llu: mix %02x HDL %d, reference %d", (unsigned long long)nsmp, i, int32_t(h->mix_out[i]), ref->mix[i]);
            if (vchk) {
                for (int c = 0; c < 64; c++) {
                    auto &w = h->rootp->swp30__DOT__vram[c];
                    int top = total_bits;
                    for (auto &fd : VFIELDS) {
                        top -= fd.width;
                        uint64_t hv = bits(w, top, fd.width);
                        uint64_t rv = swp30_probe::field(ref->dev, c, fd.name) & ((fd.width == 64) ? ~0ull : ((1ull << fd.width) - 1));
                        if (hv != rv) fail("after sample %llu: voice %d %s HDL %llx, reference %llx", (unsigned long long)nsmp, c, fd.name, (unsigned long long)hv, (unsigned long long)rv);
                    }
                }
                if (h->rootp->swp30__DOT__seed != swp30_probe::rand_seed(ref->dev))
                    fail("after sample %llu: random seed HDL %08x, reference %08x", (unsigned long long)nsmp, h->rootp->swp30__DOT__seed, swp30_probe::rand_seed(ref->dev));
            }
            uint64_t d = clk - last_clk;
            if (nsmp > 0) { sum_clk += d; if (d > max_clk) f2dec_at_max = f2dec_s; max_clk = std::max(max_clk, d); }
            f2dec_max = std::max(f2dec_max, f2dec_s); f2dec_s = 0;
            eng_sum += eng; eng_max = std::max(eng_max, eng); eng = 0;
            last_clk = clk;
            for (int i = 0; i < 64; i++) hvo[i] = 0;
            nsmp++;
        }
    }
    if (prof) {
        // swp30.sv cstate_t order
        struct G { const char *name; int lo, hi; } groups[] = {
            {"C idle (between samples, commands)", 0, 0}, {"C load (incl. waiting for F2)", 1, 1},
            {"C interpolation, pitch, glides", 2, 2}, {"C filter stages", 3, 5},
            {"C filter result, envelope", 6, 6}, {"C IIR pair", 7, 8}, {"C volume, write back", 9, 9},
            {"C filter 1 off: its volume term", 10, 10}};
        uint64_t all = 0;
        for (int i = 0; i < 64; i++) all += hist[i];
        for (auto &g : groups) {
            uint64_t n = 0;
            for (int i = g.lo; i <= g.hi; i++) n += hist[i];
            fprintf(stderr, "  %-36s %6.1f clocks a sample (%4.1f%%)\n", g.name, double(n) / double(nsmp ? nsmp : 1), 100.0 * double(n) / double(all ? all : 1));
        }
        nactive = hist[2];
        fprintf(stderr, "  compressed decode (F2, a byte a clock): %.1f clocks a sample, %llu in the slowest sample, at most %llu\n",
                double(f2dec) / double(nsmp ? nsmp : 1), (unsigned long long)f2dec_at_max, (unsigned long long)f2dec_max);
        fprintf(stderr, "  sounding voice-samples %.2f a sample; wave requests waiting at most %llu\n",
                double(nactive) / double(nsmp ? nsmp : 1), (unsigned long long)wq_max);
    }
    bool ok = fails == 0 && nsmp == total && ci > acc.size();
    printf("%s %llu samples, %zu reads; clocks a sample: mean %.1f max %llu (engine alone: mean %.1f max %llu); wave reads a sample: mean %.2f max %llu\n",
           ok ? "identical" : "DIFFERENT", (unsigned long long)nsmp, nread,
           nsmp > 1 ? double(sum_clk) / double(nsmp - 1) : 0.0, (unsigned long long)max_clk,
           nsmp ? double(eng_sum) / double(nsmp) : 0.0, (unsigned long long)eng_max,
           nsmp ? double(wsum) / double(nsmp) : 0.0, (unsigned long long)wmax);
    delete h;
    return ok ? 0 : 1;
}
