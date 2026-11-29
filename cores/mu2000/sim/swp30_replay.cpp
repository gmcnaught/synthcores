// SPDX-License-Identifier: GPL-2.0-or-later
// The reference SWP30 (ref/swp30) alone on a stimulus (tools/swp30_stimgen.py).
//   swp30_replay WAVE STIM OUT.raw [--stats] [--coverage] [--sintab FILE] [--meg-skip]
// OUT.raw: per sample 98 int32: the 64 voice outputs, the 32 mixer outputs (MELO 0-15, MEG sends
// 16-31), the DAC pair. Reads print as "read <n> <addr> <value>" on stdout. --stats prints the
// wave-memory reads and reverb-RAM accesses per sample (mean, max) on stderr; --coverage counts the
// voice-samples per AWM2 path (format, backwards, ended, filter modes, LFO type, pitch EG moving).
#include "swp30_probe.h"

#include <algorithm>
#include <cmath>
#include <map>

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: %s WAVE STIM OUT.raw [--stats]\n", argv[0]); return 2; }
    bool stats = false, cov = false, megskip = false;
    const char *stfile = nullptr;
    for (int i = 4; i < argc; i++) {
        if (!strcmp(argv[i], "--stats")) stats = true;
        if (!strcmp(argv[i], "--coverage")) cov = true;
        if (!strcmp(argv[i], "--meg-skip")) megskip = true;
        if (!strcmp(argv[i], "--sintab") && i + 1 < argc) stfile = argv[++i];
    }
    // the sine table: the 64 KB table, or S-MU2000's stand-in (as sim/swp30_bench.cpp)
    std::vector<uint16_t> sintab(0x8000);
    if (stfile) {
        FILE *sf = fopen(stfile, "rb");
        if (!sf || fread(sintab.data(), 2, 0x8000, sf) != 0x8000) { fprintf(stderr, "%s: not a 64 KB table\n", stfile); return 1; }
        fclose(sf);
    } else
        for (int i = 0; i < 0x8000; i++)
            sintab[i] = uint16_t(std::min(65535.0, std::round(0x8000 + std::sin((i + 0.5) / 0x8000 * 3.14159265358979323846 / 2) * 0x7fff)));
    if (!megskip) setenv("SMU2000_MEG_SKIP", "0", 1);
    std::map<std::string, uint64_t> cv;
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 1; }
    std::vector<uint8_t> wave;
    uint8_t buf[1 << 16];
    size_t k;
    while ((k = fread(buf, 1, sizeof buf, f)) > 0) wave.insert(wave.end(), buf, buf + k);
    fclose(f);
    uint64_t total;
    auto acc = load_stim(argv[2], total);
    FILE *o = fopen(argv[3], "wb");
    if (!o) { perror(argv[3]); return 1; }
    auto *chip = new RefChip(wave.data(), wave.size());
    chip->dev.set_sintab(sintab.data(), sintab.size());
    using WS = flat_space<25, 2, -2>;
    using RS = flat_space<18, 1, -1>;
    uint64_t maxw = 0, maxr = 0, sumw = 0, sumr = 0;
    size_t ai = 0;
    for (uint64_t n = 0; n < total; n++) {
        while (ai < acc.size() && acc[ai].n <= n) {
            uint16_t v = chip->access(acc[ai]);
            if (acc[ai].op == 'r') printf("read %llu %03x %04x\n", (unsigned long long)n, acc[ai].addr, v);
            ai++;
        }
        uint64_t w0 = WS::s_dword_reads, r0 = RS::s_word_reads + RS::s_word_writes;
        chip->sample();
        uint64_t dw = WS::s_dword_reads - w0, dr = RS::s_word_reads + RS::s_word_writes - r0;
        maxw = std::max(maxw, dw); maxr = std::max(maxr, dr); sumw += dw; sumr += dr;
        if (cov)
            for (int c = 0; c < 64; c++) {
                auto F = [&](const char *n) { return swp30_probe::field(chip->dev, c, n); };
                if (F("env_level") == 0x3fff && F("env_mode") == 3) continue;
                char k[64];
                uint32_t adr = uint32_t(F("address"));
                snprintf(k, sizeof k, "format %u scale %u mode %u", adr >> 30, (adr >> 27) & 7, (adr >> 25) & 3); cv[k]++;
                if (F("loop") >> 31) cv["backwards"]++;
                if (F("done")) cv["ended (one-shot)"]++;
                if (F("ft_active") && ((F("loop") >> 24) & 0x7f)) cv["finetune"]++;
                uint32_t f1 = uint32_t(F("f1a")), f2 = uint32_t(F("f2a"));
                if (f1 & 0x7fff) { snprintf(k, sizeof k, "filter1 mode %x", f1 >> 12); cv[k]++; }
                if ((f1 & 0x7fff) && ((f2 & 0x7800) || (int32_t(F("fcur2")) > 0))) { snprintf(k, sizeof k, "filter2 mode %x", f2 >> 12); cv[k]++; }
                if (F("fcur") != ((f1 & 0x7ff) << 16)) cv["filter1 gliding"]++;
                snprintf(k, sizeof k, "lfo type %u", unsigned(F("lfo_tsp") >> 14)); cv[k]++;
                if (!F("peg_reached")) cv["pitch EG moving"]++;
                snprintf(k, sizeof k, "envelope stage %u", unsigned(F("env_mode"))); cv[k]++;
            }
        fwrite(chip->voice, 4, 64, o);
        fwrite(chip->mix, 4, 32, o);
        fwrite(chip->dac, 4, 2, o);
    }
    fclose(o);
    if (stats)
        fprintf(stderr, "%llu samples: wave reads a sample mean %.1f max %llu; reverb RAM accesses (CPU port) mean %.1f max %llu\n",
                (unsigned long long)total, total ? double(sumw) / double(total) : 0.0, (unsigned long long)maxw,
                total ? double(sumr) / double(total) : 0.0, (unsigned long long)maxr);
    for (auto &[k, v] : cv) fprintf(stderr, "  %-28s %llu\n", k.c_str(), (unsigned long long)v);
    return 0;
}
