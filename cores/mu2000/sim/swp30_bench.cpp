// SPDX-License-Identifier: GPL-2.0-or-later
// SWP30 HDL bench (milestone Y3): hdl/swp30 against the reference (ref/swp30, S-MU2000's model),
// sample by sample, on a stimulus (tools/swp30_stimgen.py).
//   swp30_bench WAVE STIM [--wlat N] [--rlat N] [--rgap N] [--rbusy] [--sintab FILE] [--meg-skip] [--vcheck]
//               [--quiet] [--profile]
// Checks every sample's 64 voice outputs and 32 mixer outputs, every read, the number of wave
// words read, and with --vcheck every voice record (hdl/swp30/swp30_pkg.sv voice_t) after every
// sample. --profile prints the clocks the voice stage (C) spends per state. Wave memory: a request
// may come every clock; each is answered, in order, --wlat clocks after it is seen (default 2).
// Reverb RAM (the MEG): reads take the data at the request and answer in order --rlat clocks
// later (default 2); --rbusy refuses requests on some clocks; --rgap N takes a request only every
// N clocks (synthframe_mem_ddr3 takes one command every two). A word whose bit is set in the HDL's
// cleared-word bitmap (LAZY_CLEAR) counts as 0 when the reverb RAM is compared. No sample for
// 200,000 clocks prints the MEG's state and fails; PF_STATS=1 prints how many reads S4 took from
// the prefetch queue and how many it requested itself. Sine table: S-MU2000's stand-in
// unless --sintab names the 64 KB table; answered the clock after. The reference runs with its
// quiet-region skipping off (SMU2000_MEG_SKIP=0) unless --meg-skip. --vcheck also checks the MEG:
// m, r, t, p, the flags, the index registers, the memory write value and the LFO counters after
// every sample, and the reverb RAM every 4096 samples and at the end. Every sample's DAC pair is
// checked.
// Prints "identical N samples" or the first differences, with clocks a sample and the wave reads
// a sample.
#include "Vswp30.h"
#include "Vswp30___024root.h"
#include "swp30_probe.h"
#include "verilated.h"

#include <algorithm>
#include <cmath>
#include <deque>

template<typename W> static uint64_t bits(const W &w, int lsb, int width) {
    uint64_t v = 0;
    for (int i = 0; i < width; i++) v |= uint64_t((w[(lsb + i) / 32] >> ((lsb + i) % 32)) & 1) << i;
    return v;
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s WAVE STIM [--wlat N] [--vcheck] [--quiet]\n", argv[0]); return 2; }
    int wlat = 2, rlat = 2, rgap = 1;
    bool rbusy = false, megskip = false;
    int megtrace = -1;    // with the MEG_TRACE build: steps of samples N, N+1 (counter after the mixer) on both sides
    const char *stfile = nullptr;
    bool vchk = false, quiet = false, prof = false;
    uint64_t eng = 0, eng_sum = 0, eng_max = 0, megc = 0, meg_sum = 0, meg_max = 0, megst = 0;
    uint64_t hist[64] = {}, nactive = 0, f2dec = 0, f2dec_s = 0, f2dec_at_max = 0, f2dec_max = 0;
    for (int i = 3; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--wlat" && i + 1 < argc) wlat = atoi(argv[++i]);
        else if (a == "--vcheck") vchk = true;
        else if (a == "--quiet") quiet = true;
        else if (a == "--profile") prof = true;
        else if (a == "--rlat" && i + 1 < argc) rlat = atoi(argv[++i]);
        else if (a == "--rgap" && i + 1 < argc) rgap = atoi(argv[++i]);
        else if (a == "--rbusy") rbusy = true;
        else if (a == "--sintab" && i + 1 < argc) stfile = argv[++i];
        else if (a == "--meg-skip") megskip = true;
        else if (a == "--megtrace" && i + 1 < argc) megtrace = atoi(argv[++i]);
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

    std::vector<uint16_t> sintab(0x8000);
    if (stfile) {
        FILE *sf = fopen(stfile, "rb");
        if (!sf || fread(sintab.data(), 2, 0x8000, sf) != 0x8000) { fprintf(stderr, "%s: not a 64 KB table\n", stfile); return 1; }
        fclose(sf);
    } else
        for (int i = 0; i < 0x8000; i++)
            sintab[i] = uint16_t(std::min(65535.0, std::round(0x8000 + std::sin((i + 0.5) / 0x8000 * 3.14159265358979323846 / 2) * 0x7fff)));
    if (!megskip) setenv("SMU2000_MEG_SKIP", "0", 1);
    auto *ref = new RefChip(wave.data(), wave.size());
    ref->dev.set_sintab(sintab.data(), sintab.size());
    if (megtrace >= 0) {
        ref->dev.m_dbg_meg = fopen("ref_meg_trace.txt", "w");
        ref->dev.m_dbg_meg_from = uint32_t(megtrace); ref->dev.m_dbg_meg_count = 2;
    }
    std::vector<uint16_t> rvram(1 << 18, 0);
    std::deque<std::pair<uint64_t, uint16_t>> rq;   // (due clock, data)
    std::deque<uint16_t> sq;
    uint64_t rv_acc = 0, rv_sum = 0, rv_max = 0, rv_stall = 0, lcg = 12345;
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

    // the HDL's cleared-word bitmap (swp30_meg.sv, LAZY_CLEAR): a word whose bit is set reads 0
#define BMC(i) &h->rootp->swp30__DOT__meg__DOT__g_bm__DOT__g_col__BRA__##i##__KET____DOT__ram
    int total_bits = 0;
    for (auto &fd : VFIELDS) total_bits += fd.width;

    Verilated::commandArgs(argc, argv);
    auto *h = new Vswp30;
    h->rst = 1; h->cmd_valid = 0; h->wv_ack = 0; h->rv_ack = 0; h->rv_ready = 1; h->st_ack = 0;
    for (int i = 0; i < 4; i++) { h->clk = 0; h->eval(); h->clk = 1; h->eval(); }
    h->rst = 0;
    const std::remove_reference_t<decltype(*BMC(0))> *bmcol[32] = {
        BMC(0), BMC(1), BMC(2), BMC(3), BMC(4), BMC(5), BMC(6), BMC(7), BMC(8), BMC(9), BMC(10), BMC(11), BMC(12), BMC(13), BMC(14), BMC(15),
        BMC(16), BMC(17), BMC(18), BMC(19), BMC(20), BMC(21), BMC(22), BMC(23), BMC(24), BMC(25), BMC(26), BMC(27), BMC(28), BMC(29), BMC(30), BMC(31)};
    auto hdl_rv = [&](size_t a) -> uint16_t { return (*bmcol[a & 31])[a >> 5] ? 0 : rvram[a]; };

    size_t ci = 0, nread = 0;
    uint64_t nsmp = 0, clk = 0, last_clk = 0, sum_clk = 0, max_clk = 0, last_smp_clk = 0, pf_hit = 0, pf_direct = 0, pf_stall = 0;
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
        // reverb RAM: in order, the data taken at the request
        h->rv_ack = 0;
        if (!rq.empty() && rq.front().first <= clk) { h->rv_rdata = rq.front().second; h->rv_ack = 1; rq.pop_front(); }
        lcg = lcg * 6364136223846793005ull + 1442695040888963407ull;
        h->rv_ready = !(rbusy && ((lcg >> 33) % 5 == 0)) && clk % uint64_t(std::max(rgap, 1)) == 0;
        h->eval();
        if (h->rv_req && h->rv_ready) {
            rv_acc++;
            const uint32_t a = h->rv_addr & 0x3ffff;
            if (h->rv_we) rvram[a] = h->rv_wdata;
            else rq.emplace_back(clk + uint64_t(std::max(rlat, 1)), rvram[a]);
        } else if (h->rv_req) rv_stall++;
        // sine table: one clock
        h->st_ack = 0;
        if (!sq.empty()) { h->st_data = sq.front(); h->st_ack = 1; sq.pop_front(); }
        h->eval();
        if (h->st_req) sq.push_back(sintab[h->st_addr & 0x7fff]);
        h->clk = 1;
        h->eval();
        clk++;
        {
            unsigned e = h->rootp->swp30__DOT__st & 31;
            if (e >= 13 && e <= 16) eng++;              // E_RUN, E_MEND, E_MEG0, E_MEG1: the sample itself
            if (e == 15 || e == 16) megc++;             // E_MEG0, E_MEG1: the MEG
            if (e == 16 && !h->rootp->swp30__DOT__meg__DOT__adv) megst++;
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
        if (getenv("PF_STATS")) {   // prefetch counters (debug)
            auto *R = h->rootp;
            if (R->swp30__DOT__meg__DOT__rs == 3 && R->swp30__DOT__meg__DOT__adv && R->swp30__DOT__meg__DOT__v4) {
                if (R->swp30__DOT__meg__DOT__s4_hit) pf_hit++;
                else if (R->swp30__DOT__meg__DOT__s4_rv_req && !R->swp30__DOT__meg__DOT__s4_rv_we) pf_direct++;
            }
            if (R->swp30__DOT__meg__DOT__rs == 3 && !R->swp30__DOT__meg__DOT__adv) {
                if (R->swp30__DOT__meg__DOT__memr[0] || 1) pf_stall++;
            }
        }
        if (h->smp_valid) last_smp_clk = clk;
        if (clk - last_smp_clk == 200000) {   // no sample for 200,000 clocks: dump the MEG's state
            auto *R = h->rootp;
            fprintf(stderr, "stall at clock %llu after %llu samples: st %u meg rs %u as %u bm_init %u lact %u v4 %u pc4 %u adv %u "
                    "rd_issued %u rd_back %u pq_n %u l2v %u sbn %u lexp %u ncom %u run_pend %u\n",
                    (unsigned long long)clk, (unsigned long long)nsmp, R->swp30__DOT__st, R->swp30__DOT__meg__DOT__rs,
                    R->swp30__DOT__meg__DOT__as_, R->swp30__DOT__meg__DOT__bm_init, R->swp30__DOT__meg__DOT__lact,
                    R->swp30__DOT__meg__DOT__v4, R->swp30__DOT__meg__DOT__pc4, R->swp30__DOT__meg__DOT__adv,
                    R->swp30__DOT__meg__DOT__rd_issued, R->swp30__DOT__meg__DOT__rd_back, R->swp30__DOT__meg__DOT__pq_n,
                    R->swp30__DOT__meg__DOT__l2v, R->swp30__DOT__meg__DOT__sbn, R->swp30__DOT__meg__DOT__lexp,
                    R->swp30__DOT__meg__DOT__ncom, R->swp30__DOT__meg__DOT__run_pend);
            fail("stalled");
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
            for (int i = 0; i < 2; i++)
                if (int32_t(h->dac_out[i]) != ref->dac[i]) fail("sample %llu: DAC %d HDL %d, reference %d", (unsigned long long)nsmp, i, int32_t(h->dac_out[i]), ref->dac[i]);
            rv_sum += rv_acc; rv_max = std::max(rv_max, rv_acc); rv_acc = 0;
            if (vchk) {
                auto g = swp30_probe::meg(ref->dev);
                auto *R = h->rootp;
                for (int i = 1; i < 64; i++)
                    if (int32_t(R->swp30__DOT__meg__DOT__mram[i]) != g.m[i]) fail("after sample %llu: MEG m%02x HDL %08x, reference %08x", (unsigned long long)nsmp, i, R->swp30__DOT__meg__DOT__mram[i], uint32_t(g.m[i]));
                for (int i = 1; i < 128; i++)
                    if (int32_t(R->swp30__DOT__meg__DOT__rram[i]) != g.r[i]) fail("after sample %llu: MEG r%02x HDL %08x, reference %08x", (unsigned long long)nsmp, i, R->swp30__DOT__meg__DOT__rram[i], uint32_t(g.r[i]));
                for (int i = 0; i < 8; i++)
                    if (int16_t(R->swp30__DOT__meg__DOT__tr[i]) != g.t[i]) fail("after sample %llu: MEG t%d HDL %04x, reference %04x", (unsigned long long)nsmp, i, R->swp30__DOT__meg__DOT__tr[i], uint16_t(g.t[i]));
                int64_t hp = int64_t(uint64_t(R->swp30__DOT__meg__DOT__p) << 16) >> 16;
                if (hp != g.p) fail("after sample %llu: MEG p HDL %llx, reference %llx", (unsigned long long)nsmp, (long long)hp, (long long)g.p);
                if (bool(R->swp30__DOT__meg__DOT__flag_n) != g.fn || bool(R->swp30__DOT__meg__DOT__flag_z) != g.fz) fail("after sample %llu: MEG flags differ", (unsigned long long)nsmp);
                if (int32_t(R->swp30__DOT__meg__DOT__ram_index) != g.idx || int32_t(R->swp30__DOT__meg__DOT__ram_index2) != g.idx2)
                    fail("after sample %llu: MEG index HDL %08x %08x, reference %08x %08x", (unsigned long long)nsmp, R->swp30__DOT__meg__DOT__ram_index, R->swp30__DOT__meg__DOT__ram_index2, uint32_t(g.idx), uint32_t(g.idx2));
                if (R->swp30__DOT__meg__DOT__ram_write != g.ram_write) fail("after sample %llu: MEG memory write value HDL %08x, reference %08x", (unsigned long long)nsmp, R->swp30__DOT__meg__DOT__ram_write, g.ram_write);
                for (int i = 0; i < 24; i++)
                    if (R->swp30__DOT__meg__DOT__lfo_cnt[i] != g.lfo_cnt[i]) fail("after sample %llu: MEG LFO %d counter HDL %x, reference %x", (unsigned long long)nsmp, i, R->swp30__DOT__meg__DOT__lfo_cnt[i], g.lfo_cnt[i]);
            }
            if ((vchk && (nsmp & 4095) == 4095) || nsmp + 1 == total) {
                auto &rr = swp30_probe::reverb_ram(ref->dev);
                for (size_t i = 0; i < rvram.size(); i++)
                    if (hdl_rv(i) != rr[i]) { fail("after sample %llu: reverb RAM %05zx HDL %04x, reference %04x", (unsigned long long)nsmp, i, hdl_rv(i), rr[i]); break; }
            }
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
            meg_sum += megc; meg_max = std::max(meg_max, megc); megc = 0;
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
    printf("%s %llu samples, %zu reads; clocks a sample: mean %.1f max %llu (engine alone: mean %.1f max %llu; MEG mean %.1f max %llu, waiting for the reverb RAM %.1f); wave reads a sample: mean %.2f max %llu; reverb RAM a sample: mean %.1f max %llu (refused %llu)\n",
           ok ? "identical" : "DIFFERENT", (unsigned long long)nsmp, nread,
           nsmp > 1 ? double(sum_clk) / double(nsmp - 1) : 0.0, (unsigned long long)max_clk,
           nsmp ? double(eng_sum) / double(nsmp) : 0.0, (unsigned long long)eng_max,
           nsmp ? double(meg_sum) / double(nsmp) : 0.0, (unsigned long long)meg_max, nsmp ? double(megst) / double(nsmp) : 0.0,
           nsmp ? double(wsum) / double(nsmp) : 0.0, (unsigned long long)wmax,
           nsmp ? double(rv_sum) / double(nsmp) : 0.0, (unsigned long long)rv_max, (unsigned long long)rv_stall);
    if (getenv("PF_STATS")) printf("prefetch: S4 took %llu reads from the queue, requested %llu itself; MEG stalled %llu clocks\n",
                                   (unsigned long long)pf_hit, (unsigned long long)pf_direct, (unsigned long long)pf_stall);
    delete h;
    return ok ? 0 : 1;
}
