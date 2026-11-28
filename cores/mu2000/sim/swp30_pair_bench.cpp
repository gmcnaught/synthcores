// SPDX-License-Identifier: GPL-2.0-or-later
// Two SWP30 HDL chips as the MU2000 wires them (milestone Y3), against a firmware log of
// S-MU2000 (MU2000_Y0_LOG, split by tools/y0log_to_stim.py).
//   swp30_pair_bench WAVE PREFIX [--sintab FILE] [--rlat N] [--samples N]
// PREFIX.master.txt / PREFIX.slave.txt give each chip's register accesses (their MELI lines are
// ignored); PREFIX.expect.txt the logged outputs of every sample. The MELI inputs come from the
// other HDL chip: the master's inputs 0-13 are the slave's MELO 0-13 of the previous sample, the
// slave's inputs 0-5, 8, 9 the master's MELO 0-5, 8, 9, each clamped to +-2^26 (swp30_device::melo),
// slave inputs 6 and 7 (the A/D input) stay 0: S-MU2000's mu2000::run_sample. Each sample checks
// both chips' DAC pairs and the MELO values against the log. Reverb RAM: one per chip, as
// swp30_bench (reads answered in order --rlat clocks later); sine table one clock.
#include "Vswp30.h"
#include "swp30_probe.h"
#include "verilated.h"

#include <algorithm>
#include <cmath>
#include <deque>
#include <string>

namespace {
struct Chip {
    Vswp30 *h;
    std::vector<Acc> acc;
    size_t ci = 0;
    std::vector<uint16_t> rv = std::vector<uint16_t>(1 << 18, 0);
    std::deque<std::pair<uint64_t, uint16_t>> rq;
    std::deque<std::pair<uint64_t, uint32_t>> wq;
    std::deque<uint16_t> sq;
    std::deque<Acc> pending;     // commands to present, in order
    int32_t melo[16] = {}, dac[2] = {};
    bool smp = false;
};
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s WAVE PREFIX [--sintab FILE] [--rlat N] [--samples N]\n", argv[0]); return 2; }
    int rlat = 2;
    uint64_t limit_smp = ~0ull;
    const char *stfile = nullptr;
    for (int i = 3; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--sintab" && i + 1 < argc) stfile = argv[++i];
        else if (a == "--rlat" && i + 1 < argc) rlat = atoi(argv[++i]);
        else if (a == "--samples" && i + 1 < argc) limit_smp = strtoull(argv[++i], nullptr, 0);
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
    Chip c[2];
    uint64_t total = 0;
    for (int k = 0; k < 2; k++) {
        uint64_t t;
        auto all = load_stim((pre + (k ? ".slave.txt" : ".master.txt")).c_str(), t);
        for (auto &a : all) if (a.op != 'm') c[k].acc.push_back(a);
        total = std::max(total, t);
    }
    total = std::min(total, limit_smp);
    FILE *ef = fopen((pre + ".expect.txt").c_str(), "r");
    if (!ef) { perror("expect"); return 1; }

    Verilated::commandArgs(argc, argv);
    for (auto &x : c) {
        x.h = new Vswp30;
        x.h->rst = 1; x.h->cmd_valid = 0; x.h->wv_ack = 0; x.h->rv_ack = 0; x.h->rv_ready = 1; x.h->st_ack = 0;
        for (int i = 0; i < 4; i++) { x.h->clk = 0; x.h->eval(); x.h->clk = 1; x.h->eval(); }
        x.h->rst = 0;
    }
    uint64_t clk = 0;
    // one clock of a chip
    auto tick = [&](Chip &x) {
        auto *h = x.h;
        h->clk = 0;
        h->eval();
        h->cmd_valid = !x.pending.empty();
        if (!x.pending.empty()) {
            const Acc &a = x.pending.front();
            h->cmd_kind = a.op == 'w' ? 1 : a.op == 'r' ? 2 : a.op == 'm' ? 3 : 0;
            h->cmd_n = uint32_t(a.n); h->cmd_addr = a.addr; h->cmd_data = a.data;
        }
        h->wv_ack = 0;
        if (h->wv_req) x.wq.emplace_back(clk + 2, h->wv_addr);
        if (!x.wq.empty() && x.wq.front().first <= clk) {
            uint32_t d;
            memcpy(&d, &wave[(size_t(x.wq.front().second) << 2) & wmask & ~size_t(3)], 4);
            h->wv_data = d; h->wv_ack = 1; x.wq.pop_front();
        }
        h->rv_ack = 0;
        if (!x.rq.empty() && x.rq.front().first <= clk) { h->rv_rdata = x.rq.front().second; h->rv_ack = 1; x.rq.pop_front(); }
        h->st_ack = 0;
        if (!x.sq.empty()) { h->st_data = x.sq.front(); h->st_ack = 1; x.sq.pop_front(); }
        h->eval();
        if (h->rv_req && h->rv_ready) {
            const uint32_t ad = h->rv_addr & 0x3ffff;
            if (h->rv_we) x.rv[ad] = h->rv_wdata;
            else x.rq.emplace_back(clk + uint64_t(std::max(rlat, 1)), x.rv[ad]);
        }
        if (h->st_req) x.sq.push_back(sintab[h->st_addr & 0x7fff]);
        h->clk = 1;
        h->eval();
        if (h->cmd_ready) x.pending.pop_front();
        if (h->smp_valid) {
            for (int i = 0; i < 16; i++) x.melo[i] = std::clamp(int32_t(h->mix_out[i]), -(1 << 26), 1 << 26);
            x.dac[0] = int32_t(h->dac_out[0]); x.dac[1] = int32_t(h->dac_out[1]);
            x.smp = true;
        }
    };

    static const int TO_SLAVE[] = {0, 1, 2, 3, 4, 5, 8, 9};
    int32_t meli[2][16] = {};
    int fails = 0;
    uint64_t n;
    char line[4096];
    for (n = 0; n < total && fails < 10; n++) {
        // this sample's MELI (from the other chip's previous MELO), the accesses, then the sample
        for (int k = 0; k < 2; k++) {
            int32_t want[16];
            memcpy(want, meli[k], sizeof want);
            if (n > 0) {
                if (k == 0) for (int i = 0; i < 14; i++) want[i] = c[1].melo[i];
                else for (int i : TO_SLAVE) want[i] = c[0].melo[i];
            }
            for (int i = 0; i < 16; i++)
                if (want[i] != meli[k][i]) { meli[k][i] = want[i]; c[k].pending.push_back({n, 'm', unsigned(i), uint32_t(want[i])}); }
            while (c[k].ci < c[k].acc.size() && c[k].acc[c[k].ci].n <= n) c[k].pending.push_back(c[k].acc[c[k].ci++]);
            c[k].pending.push_back({n + 1, 'g', 0, 0});
            c[k].smp = false;
        }
        while (!(c[0].smp && c[1].smp && c[0].pending.empty() && c[1].pending.empty())) {
            tick(c[0]); tick(c[1]); clk++;
        }
        if (!fgets(line, sizeof line, ef)) { fprintf(stderr, "expect file ends at %llu\n", (unsigned long long)n); fails++; break; }
        long long smp; int lm, rm, ls, rs;
        char *p = line;
        sscanf(p, "O %lld %d %d %d %d", &smp, &lm, &rm, &ls, &rs);
        p = strchr(p, '|') + 1;
        int sm[14], mm[8];
        for (int i = 0; i < 14; i++) sm[i] = int(strtol(p, &p, 10));
        p = strchr(p, '|') + 1;
        for (int i = 0; i < 8; i++) mm[i] = int(strtol(p, &p, 10));
        if (c[0].dac[0] != lm || c[0].dac[1] != rm || c[1].dac[0] != ls || c[1].dac[1] != rs) {
            fprintf(stderr, "sample %llu: DAC HDL %d %d / %d %d, log %d %d / %d %d\n", (unsigned long long)n,
                    c[0].dac[0], c[0].dac[1], c[1].dac[0], c[1].dac[1], lm, rm, ls, rs);
            fails++;
        }
        for (int i = 0; i < 14; i++)
            if (c[1].melo[i] != sm[i]) { fprintf(stderr, "sample %llu: slave MELO %d HDL %d, log %d\n", (unsigned long long)n, i, c[1].melo[i], sm[i]); fails++; }
        for (int i = 0; i < 8; i++)
            if (c[0].melo[TO_SLAVE[i]] != mm[i]) { fprintf(stderr, "sample %llu: master MELO %d HDL %d, log %d\n", (unsigned long long)n, TO_SLAVE[i], c[0].melo[TO_SLAVE[i]], mm[i]); fails++; }
    }
    printf("%s %llu samples (two chips, MELI from each other); %.1f clocks a sample\n", fails ? "DIFFERENT" : "identical",
           (unsigned long long)n, n ? double(clk) / double(n) : 0.0);
    return fails ? 1 : 0;
}
