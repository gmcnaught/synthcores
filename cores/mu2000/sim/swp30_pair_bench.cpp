// SPDX-License-Identifier: GPL-2.0-or-later
// The MU2000's two SWP30 chips on one HDL datapath (hdl/swp30/swp30.sv, NCHIP = 2; milestone Y3)
// against a firmware log of S-MU2000 (MU2000_Y0_LOG, split by tools/y0log_to_stim.py).
//   swp30_pair_bench WAVE PREFIX [--sintab FILE] [--rlat N] [--rgap N] [--wlat N] [--samples N]
// PREFIX.master.txt / PREFIX.slave.txt give each chip's register accesses (their MELI lines are
// ignored: the HDL wires the MELI inputs itself); PREFIX.expect.txt the logged outputs of every
// sample. The accesses go in as one stream, in sample order, master before slave at each sample;
// the HDL makes the samples they need. Every sample checks both chips' DAC pairs and the MELO
// values the other chip takes against the log. Wave memory: one port, answered in order --wlat
// clocks later. Reverb RAM: one per chip, reads answered in order --rlat clocks later; sine
// table one clock, one per MEG; --rgap N: each reverb RAM port takes a request only every N clocks
// (synthframe_mem_ddr3 takes one command every two clocks). Prints the clocks a sample (both
// chips), their distribution, the worst sample, and the audio FIFO depth (in samples) that pacing
// to real time at 1,133 clocks a sample needs: the smallest F for which a producer that may run at
// most F samples ahead of a consumer taking one sample every 1,133 clocks never underruns.
// --clocks-only: no PREFIX.expect.txt; only the clocks (for synthetic stimuli such as two
// tools/swp30_stimgen.py --dense ones, whose single-chip exactness swp30_bench checks).
#include "Vswp30_pair.h"
#include "swp30_probe.h"
#include "verilated.h"

#include <algorithm>
#include <cmath>
#include <deque>
#include <string>

namespace {
struct Acc2 { uint64_t n; int chip; char op; unsigned addr; uint32_t data; };
struct Out { int32_t melo[16], dac[2]; uint64_t clk; };
struct Rv {
    std::vector<uint16_t> ram = std::vector<uint16_t>(1 << 18, 0);
    std::deque<std::pair<uint64_t, uint16_t>> q;
    std::deque<uint16_t> sq;
    uint64_t acc = 0;
};
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s WAVE PREFIX [--sintab FILE] [--rlat N] [--wlat N] [--samples N]\n", argv[0]); return 2; }
    int rlat = 2, wlat = 2, rgap = 1;
    uint64_t limit_smp = ~0ull;
    const char *stfile = nullptr;
    bool clocks_only = false;
    for (int i = 3; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--sintab" && i + 1 < argc) stfile = argv[++i];
        else if (a == "--rlat" && i + 1 < argc) rlat = atoi(argv[++i]);
        else if (a == "--wlat" && i + 1 < argc) wlat = atoi(argv[++i]);
        else if (a == "--rgap" && i + 1 < argc) rgap = std::max(1, atoi(argv[++i]));
        else if (a == "--samples" && i + 1 < argc) limit_smp = strtoull(argv[++i], nullptr, 0);
        else if (a == "--clocks-only") clocks_only = true;
    }
    std::vector<uint8_t> wave;
    {
        FILE *f = fopen(argv[1], "rb");
        if (!f) { perror(argv[1]); return 1; }
        uint8_t b[1 << 16]; size_t k;
        while ((k = fread(b, 1, sizeof b, f)) > 0) wave.insert(wave.end(), b, b + k);
        fclose(f);
    }
    const size_t wmask = wave.size() - 1;
    std::vector<uint16_t> sintab(0x8000);
    if (stfile) {
        FILE *sf = fopen(stfile, "rb");
        if (!sf || fread(sintab.data(), 2, 0x8000, sf) != 0x8000) { fprintf(stderr, "%s: not a 64 KB table\n", stfile); return 1; }
        fclose(sf);
    } else
        for (int i = 0; i < 0x8000; i++)
            sintab[i] = uint16_t(std::min(65535.0, std::round(0x8000 + std::sin((i + 0.5) / 0x8000 * 3.14159265358979323846 / 2) * 0x7fff)));

    std::string pre = argv[2];
    uint64_t total = 0;
    std::vector<Acc> all[2];
    for (int k = 0; k < 2; k++) {
        uint64_t t;
        for (auto &a : load_stim((pre + (k ? ".slave.txt" : ".master.txt")).c_str(), t))
            if (a.op != 'm') all[k].push_back(a);
        total = std::max(total, t);
    }
    total = std::min(total, limit_smp);
    // one stream: at each sample count, the master's accesses, then the slave's
    std::deque<Acc2> cmds;
    {
        size_t i[2] = {0, 0};
        for (uint64_t n = 0; n < total; n++)
            for (int k = 0; k < 2; k++)
                while (i[k] < all[k].size() && all[k][i[k]].n <= n) {
                    const Acc &a = all[k][i[k]++];
                    cmds.push_back({a.n, k, a.op, a.addr, a.data});
                }
        cmds.push_back({total, 1, 'g', 0, 0});
    }
    FILE *ef = clocks_only ? nullptr : fopen((pre + ".expect.txt").c_str(), "r");
    if (!ef && !clocks_only) { perror("expect"); return 1; }

    Verilated::commandArgs(argc, argv);
    auto *h = new Vswp30_pair;
    h->rst = 1; h->cmd_valid = 0; h->wv_ack = 0; h->rv_ack = 0; h->rv_ready = 1; h->st_ack = 0;
    h->rv1_ack = 0; h->rv1_ready = 1; h->st1_ack = 0;
    for (int i = 0; i < 4; i++) { h->clk = 0; h->eval(); h->clk = 1; h->eval(); }
    h->rst = 0;
    uint64_t clk = 0;
    std::deque<std::pair<uint64_t, uint32_t>> wq;
    Rv rv[2];
    std::vector<Out> outs[2];
    static const int TO_SLAVE[] = {0, 1, 2, 3, 4, 5, 8, 9};
    int fails = 0;
    uint64_t n = 0, last_clk = 0, max_clk = 0, max_at = 0;
    // the 50 MHz budget (1,133 clocks a sample): samples over it, and the worst sample apart from
    // the reverb RAM region clears (a firmware effect change: up to 128 K words, here > 20,000 clocks)
    uint64_t over = 0, clears = 0, max_nc = 0, max_nc_at = 0;
    // distribution of the clocks a sample, and the FIFO depth: the most (done_n - done_0) - n * 1133
    uint64_t hist[6] = {};   // <= 1133, <= 1500, <= 2000, <= 4000, <= 20000, more
    std::vector<uint32_t> dur;   // each sample's clocks (both chips)
    char line[4096];
    const uint64_t guard = 200000ull * (total + 10);
    while (n < total && fails < 10 && clk < guard) {
        h->clk = 0;
        h->eval();
        h->cmd_valid = !cmds.empty();
        if (!cmds.empty()) {
            const Acc2 &a = cmds.front();
            h->cmd_chip = a.chip;
            h->cmd_kind = a.op == 'w' ? 1 : a.op == 'r' ? 2 : 0;
            h->cmd_n = uint32_t(a.n); h->cmd_addr = a.addr; h->cmd_data = a.data;
        }
        h->wv_ack = 0;
        if (!wq.empty() && wq.front().first <= clk) {
            uint32_t d;
            memcpy(&d, &wave[(size_t(wq.front().second) << 2) & wmask & ~size_t(3)], 4);
            h->wv_data = d; h->wv_ack = 1; wq.pop_front();
        }
        h->rv_ack = 0; h->rv1_ack = 0;
        if (!rv[0].q.empty() && rv[0].q.front().first <= clk) { h->rv_rdata = rv[0].q.front().second; h->rv_ack = 1; rv[0].q.pop_front(); }
        if (!rv[1].q.empty() && rv[1].q.front().first <= clk) { h->rv1_rdata = rv[1].q.front().second; h->rv1_ack = 1; rv[1].q.pop_front(); }
        h->rv_ready = h->rv1_ready = clk % uint64_t(rgap) == 0;
        h->st_ack = 0; h->st1_ack = 0;
        if (!rv[0].sq.empty()) { h->st_data = rv[0].sq.front(); h->st_ack = 1; rv[0].sq.pop_front(); }
        if (!rv[1].sq.empty()) { h->st1_data = rv[1].sq.front(); h->st1_ack = 1; rv[1].sq.pop_front(); }
        h->eval();
        if (h->wv_req) wq.emplace_back(clk + uint64_t(std::max(wlat, 1)), h->wv_addr);
        if (h->rv_req && h->rv_ready) {
            const uint32_t ad = h->rv_addr & 0x3ffff;
            rv[0].acc++;
            if (h->rv_we) rv[0].ram[ad] = h->rv_wdata;
            else rv[0].q.emplace_back(clk + uint64_t(std::max(rlat, 1)), rv[0].ram[ad]);
        }
        if (h->rv1_req && h->rv1_ready) {
            const uint32_t ad = h->rv1_addr & 0x3ffff;
            rv[1].acc++;
            if (h->rv1_we) rv[1].ram[ad] = h->rv1_wdata;
            else rv[1].q.emplace_back(clk + uint64_t(std::max(rlat, 1)), rv[1].ram[ad]);
        }
        if (h->st_req) rv[0].sq.push_back(sintab[h->st_addr & 0x7fff]);
        if (h->st1_req) rv[1].sq.push_back(sintab[h->st1_addr & 0x7fff]);
        h->clk = 1;
        h->eval();
        clk++;
        if (h->cmd_ready) cmds.pop_front();
        if (h->smp_valid) {
            Out o;
            const int k = h->smp_chip;
            for (int i = 0; i < 16; i++) {
                const int32_t v = int32_t(k ? h->mix_out1[i] : h->mix_out[i]);
                o.melo[i] = std::clamp(v, -(1 << 26), 1 << 26);
            }
            o.dac[0] = int32_t(k ? h->dac_out1[0] : h->dac_out[0]);
            o.dac[1] = int32_t(k ? h->dac_out1[1] : h->dac_out[1]);
            o.clk = clk;
            outs[k].push_back(o);
        }
        while (n < total && outs[0].size() > n && outs[1].size() > n) {
            const Out &m = outs[0][n], &s = outs[1][n];
            const uint64_t done = std::max(m.clk, s.clk);
            if (n > 0) {
                dur.push_back(uint32_t(std::min<uint64_t>(done - last_clk, 0xffffffffu)));
                const uint64_t d = done - last_clk;
                hist[d <= 1133 ? 0 : d <= 1500 ? 1 : d <= 2000 ? 2 : d <= 4000 ? 3 : d <= 20000 ? 4 : 5]++;
                if (d > max_clk) { max_clk = d; max_at = n; }
                if (d > 1133) over++;
                if (d > 20000) clears++;
                else if (d > max_nc) { max_nc = d; max_nc_at = n; }
            }
            last_clk = done;
            if (clocks_only) { n++; continue; }
            if (!fgets(line, sizeof line, ef)) { fprintf(stderr, "expect file ends at %llu\n", (unsigned long long)n); fails++; break; }
            long long smp; int lm, rm, ls, rs;
            char *p = line;
            sscanf(p, "O %lld %d %d %d %d", &smp, &lm, &rm, &ls, &rs);
            p = strchr(p, '|') + 1;
            int sm[14], mm[8];
            for (int i = 0; i < 14; i++) sm[i] = int(strtol(p, &p, 10));
            p = strchr(p, '|') + 1;
            for (int i = 0; i < 8; i++) mm[i] = int(strtol(p, &p, 10));
            if (m.dac[0] != lm || m.dac[1] != rm || s.dac[0] != ls || s.dac[1] != rs) {
                fprintf(stderr, "sample %llu: DAC HDL %d %d / %d %d, log %d %d / %d %d\n", (unsigned long long)n,
                        m.dac[0], m.dac[1], s.dac[0], s.dac[1], lm, rm, ls, rs);
                fails++;
            }
            for (int i = 0; i < 14; i++)
                if (s.melo[i] != sm[i]) { fprintf(stderr, "sample %llu: slave MELO %d HDL %d, log %d\n", (unsigned long long)n, i, s.melo[i], sm[i]); fails++; }
            for (int i = 0; i < 8; i++)
                if (m.melo[TO_SLAVE[i]] != mm[i]) { fprintf(stderr, "sample %llu: master MELO %d HDL %d, log %d\n", (unsigned long long)n, TO_SLAVE[i], m.melo[TO_SLAVE[i]], mm[i]); fails++; }
            n++;
        }
    }
    if (clk >= guard) { fprintf(stderr, "stopped: no progress (sample %llu)\n", (unsigned long long)n); fails++; }
    printf("%s %llu samples (two chips on one datapath); clocks a sample: mean %.1f max %llu (sample %llu); "
           "reverb RAM a sample: master %.1f slave %.1f; over 1,133 clocks: %llu samples (%llu reverb clears); "
           "worst apart from clears %llu (sample %llu)\n", fails ? "DIFFERENT" : clocks_only ? "clocks only:" : "identical",
           (unsigned long long)n, n > 1 ? double(last_clk - (outs[0].empty() ? 0 : std::max(outs[0][0].clk, outs[1][0].clk))) / double(n - 1) : 0.0,
           (unsigned long long)max_clk, (unsigned long long)max_at,
           n ? double(rv[0].acc) / double(n) : 0.0, n ? double(rv[1].acc) / double(n) : 0.0,
           (unsigned long long)over, (unsigned long long)clears, (unsigned long long)max_nc, (unsigned long long)max_nc_at);
    // the audio FIFO: the producer (these durations) may run at most F samples ahead of a consumer
    // that takes one every 1,133 clocks once F are buffered; the smallest F with no underrun
    auto fifo_ok = [&](size_t F) {
        if (dur.size() <= F) return true;
        std::vector<uint64_t> end(dur.size());
        uint64_t t = 0, t0 = 0;
        for (size_t i = 0; i < dur.size(); i++) {
            if (i == F) t0 = end[F - 1];                     // the consumer starts
            uint64_t start = t;
            if (i >= F) start = std::max(start, t0 + uint64_t(i - F) * 1133);   // a free slot
            t = end[i] = start + dur[i];
            if (i >= F && end[i] > t0 + uint64_t(i) * 1133) return false;      // underrun
        }
        return true;
    };
    size_t lo = 1, hi = 1;
    while (!fifo_ok(hi) && hi < (1u << 20)) hi <<= 1;
    while (lo < hi) { size_t m = (lo + hi) / 2; if (fifo_ok(m)) hi = m; else lo = m + 1; }
    printf("  clocks a sample: <=1133 %llu, 1134-1500 %llu, 1501-2000 %llu, 2001-4000 %llu, 4001-20000 %llu, more %llu; "
           "audio FIFO for real-time pacing: %zu samples\n",
           (unsigned long long)hist[0], (unsigned long long)hist[1], (unsigned long long)hist[2], (unsigned long long)hist[3],
           (unsigned long long)hist[4], (unsigned long long)hist[5], lo);
    return fails ? 1 : 0;
}
