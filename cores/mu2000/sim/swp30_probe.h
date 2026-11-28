// SPDX-License-Identifier: GPL-2.0-or-later
// Read access to the reference SWP30 (ref/swp30, S-MU2000's model) for the benches: per-sample
// outputs, the voice blocks field by field (the HDL's voice_t, hdl/swp30/swp30_pkg.sv), the
// fixed tables, and stimulus files (tools/swp30_stimgen.py).
#pragma once
#include "swp30.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

// one access from a stimulus file
struct Acc { uint64_t n; char op; unsigned addr; uint32_t data; };

static inline std::vector<Acc> load_stim(const char *fn, uint64_t &total) {
    FILE *f = fopen(fn, "r");
    if (!f) { perror(fn); exit(1); }
    std::vector<Acc> v;
    char line[128];
    total = 0;
    while (fgets(line, sizeof line, f)) {
        unsigned long long n; char op[8]; unsigned a = 0, d = 0;
        int k = sscanf(line, "%llu %7s %x %x", &n, op, &a, &d);
        if (k < 2) continue;
        if (!strcmp(op, "end")) { total = n; continue; }
        if (op[0] == 'm') sscanf(line, "%llu %7s %u %x", &n, op, &a, &d);
        v.push_back({n, op[0], a, d});
    }
    fclose(f);
    return v;
}

// the fields of hdl/swp30/swp30_pkg.sv voice_t, in order (first = most significant)
struct VField { const char *name; int width; };
static const VField VFIELDS[] = {
    {"f1a", 16}, {"lvl1", 16}, {"f2a", 16}, {"lvl2", 16}, {"fb", 16},
    {"lfo_amp", 16}, {"attack", 16}, {"decay1", 16}, {"decay2", 16},
    {"rel_glo", 16}, {"lfo_tsp", 16}, {"peg_rate", 16},
    {"pitch_off", 16}, {"pitch", 16},
    {"start", 32}, {"loop", 32}, {"address", 32},
    {"ia00", 16}, {"ia01", 16}, {"ib0", 16}, {"ia10", 16}, {"ia11", 16}, {"ib1", 16},
    {"pos", 32}, {"pos_dec", 32},
    {"ds0", 16}, {"ds1", 16}, {"ds2", 16}, {"ds3", 16},
    {"dpcm_pos", 32}, {"dpcm_delta", 32},
    {"first", 1}, {"ft_active", 1}, {"done", 1}, {"last", 16},
    {"p1_1", 32}, {"p1_2", 32}, {"p2", 16},
    {"f1_x1", 32}, {"f1_x2", 32}, {"f1_y0", 32}, {"f1_y1", 32}, {"f1_h", 32}, {"f1_b", 32}, {"f1_l", 32}, {"f1_n", 32},
    {"f2_x1", 32}, {"f2_x2", 32}, {"f2_y0", 32}, {"f2_y1", 32}, {"f2_h", 32}, {"f2_b", 32}, {"f2_l", 32}, {"f2_n", 32},
    {"fcur", 32}, {"fcur2", 32},
    {"hx0", 32}, {"hy0", 32}, {"hx1", 32}, {"hy1", 32},
    {"env_level", 16}, {"env_mode", 2},
    {"lfo_counter", 18}, {"lfo_state", 12},
    {"peg_cur", 32}, {"peg_reached", 1},
};

struct swp30_probe {
    using S = swp30_device;
    static uint64_t field(const S &s, int ch, const char *name) {
        auto &st = s.m_streaming[ch]; auto &f = s.m_filter[ch]; auto &i = s.m_iir1[ch];
        auto &e = s.m_envelope[ch]; auto &l = s.m_lfo[ch];
        std::string k = name;
#define F(n, v) if (k == n) return uint64_t(v);
        F("f1a", f.m_filter_1_a) F("lvl1", f.m_level_1) F("f2a", f.m_filter_2_a) F("lvl2", f.m_level_2)
        F("fb", f.m_filter_b) F("lfo_amp", l.m_r_amplitude) F("attack", e.m_attack) F("decay1", e.m_decay1)
        F("decay2", e.m_decay2) F("rel_glo", e.m_release_glo) F("lfo_tsp", l.m_r_type_step_pitch)
        F("peg_rate", s.m_peg_rate[ch]) F("pitch_off", s.m_pitch_offset[ch]) F("pitch", st.m_pitch)
        F("start", uint32_t(st.m_start)) F("loop", uint32_t(st.m_loop)) F("address", st.m_address)
        F("ia00", uint16_t(i.m_a[0][0])) F("ia01", uint16_t(i.m_a[0][1])) F("ib0", uint16_t(i.m_b[0]))
        F("ia10", uint16_t(i.m_a[1][0])) F("ia11", uint16_t(i.m_a[1][1])) F("ib1", uint16_t(i.m_b[1]))
        F("pos", uint32_t(st.m_pos)) F("pos_dec", uint32_t(st.m_pos_dec))
        F("ds0", uint16_t(st.m_dpcm_s0)) F("ds1", uint16_t(st.m_dpcm_s1)) F("ds2", uint16_t(st.m_dpcm_s2))
        F("ds3", uint16_t(st.m_dpcm_s3)) F("dpcm_pos", st.m_dpcm_pos) F("dpcm_delta", uint32_t(st.m_dpcm_delta))
        F("first", st.m_first) F("ft_active", st.m_finetune_active) F("done", st.m_done) F("last", uint16_t(st.m_last))
        F("p1_1", uint32_t(f.m_filter_1_p1)) F("p1_2", uint32_t(f.m_filter_2_p1)) F("p2", uint16_t(f.m_filter_p2))
        F("f1_x1", uint32_t(f.m_filter_1_x1)) F("f1_x2", uint32_t(f.m_filter_1_x2)) F("f1_y0", uint32_t(f.m_filter_1_y0))
        F("f1_y1", uint32_t(f.m_filter_1_y1)) F("f1_h", uint32_t(f.m_filter_1_h)) F("f1_b", uint32_t(f.m_filter_1_b))
        F("f1_l", uint32_t(f.m_filter_1_l)) F("f1_n", uint32_t(f.m_filter_1_n))
        F("f2_x1", uint32_t(f.m_filter_2_x1)) F("f2_x2", uint32_t(f.m_filter_2_x2)) F("f2_y0", uint32_t(f.m_filter_2_y0))
        F("f2_y1", uint32_t(f.m_filter_2_y1)) F("f2_h", uint32_t(f.m_filter_2_h)) F("f2_b", uint32_t(f.m_filter_2_b))
        F("f2_l", uint32_t(f.m_filter_2_l)) F("f2_n", uint32_t(f.m_filter_2_n))
        F("fcur", s.m_filter_cur[ch]) F("fcur2", uint32_t(s.m_filter2_cur[ch]))
        F("hx0", uint32_t(i.m_hx[0])) F("hy0", uint32_t(i.m_hy[0])) F("hx1", uint32_t(i.m_hx[1])) F("hy1", uint32_t(i.m_hy[1]))
        F("env_level", uint16_t(e.m_envelope_level)) F("env_mode", e.m_envelope_mode)
        F("lfo_counter", l.m_counter) F("lfo_state", l.m_state)
        F("peg_cur", uint32_t(s.m_peg_cur[ch])) F("peg_reached", s.m_peg_reached[ch])
#undef F
        fprintf(stderr, "swp30_probe: no field %s\n", name);
        exit(2);
    }
    static uint16_t mixer(const S &s, int input, int k) {   // k 0-2 vol, 3-5 route
        return k < 3 ? s.m_mixer[input].vol[k] : s.m_mixer[input].route[k - 3];
    }
    static uint32_t rand_seed(const S &s) { return s.m_rand_seed; }
    static uint32_t sample_counter(const S &s) { return s.m_meg->m_sample_counter; }
    static int32_t meg_m(const S &s, int i) { return s.m_meg->m_m[i]; }
    static int32_t melo_raw(const S &s, int i) { return s.m_melo[i]; }
    static uint64_t keyon_mask(const S &s) { return s.m_keyon_mask; }
    // the MEG after a sample, with the reference's pending delayed writes (the last three steps)
    // applied, as its next sample_step's flush_writes will: what the HDL holds (it writes at once)
    struct Meg {
        int32_t m[64], r[128];
        int16_t t[8];
        int64_t p;
        bool fn, fz;
        int32_t idx, idx2;
        uint32_t ram_write;
        uint32_t lfo_cnt[24];
    };
    static Meg meg(const S &s) {
        Meg g;
        auto &e = *s.m_meg;
        for (int i = 0; i < 64; i++) g.m[i] = e.m_m[i];
        for (int i = 0; i < 128; i++) g.r[i] = e.m_r[i];
        g.idx = e.m_ram_index; g.idx2 = s.m_meg_ram_index2;
        for (int i = 0; i < 3; i++) {
            const int k = (e.m_delay_3 + i) % 3;
            if (e.m_mw_reg[k]) g.m[e.m_mw_reg[k]] = int32_t(e.m_mw_value[k]);
            if (e.m_rw_reg[k]) g.r[e.m_rw_reg[k]] = int32_t(e.m_rw_value[k]);
            if (e.m_index_active[k]) g.idx = e.m_index_value[k];
            if (s.m_meg_ix2_act[k]) g.idx2 = s.m_meg_ix2_value[k];
        }
        for (int i = 0; i < 8; i++) g.t[i] = e.m_t[i];
        g.p = e.m_p; g.fn = s.m_meg_flag_n; g.fz = s.m_meg_flag_z;
        g.ram_write = e.m_ram_write;
        for (int i = 0; i < 24; i++) g.lfo_cnt[i] = e.m_lfo_counter[i];
        return g;
    }
    static const std::vector<uint16_t> &reverb_ram(const S &s) { return s.m_reverb_ram; }
    // the reference's fixed tables
    static int pitch_base(int i) { return S::streaming_block::pitch_base[i]; }
    static int interp(int t, int i) { return S::streaming_block::interpolation_table[t][i]; }
    static int dpcm_expand(int i) { return S::streaming_block::dpcm_expand[i]; }
};

// One reference chip stepped sample by sample with the per-sample outputs captured:
// the 64 voice outputs, the 32 mixer outputs (MELO 0-15 = mix 00-0F, then the 16 MEG sends
// m20-m2F = mix 10-1F, before the MEG runs) and the DAC pair.
struct RefChip {
    swp30_device dev;
    int32_t voice[64];
    int32_t mix[32];
    int32_t dac[2];
    static void voice_tap(void *ctx, const int32_t *v) { memcpy(static_cast<RefChip *>(ctx)->voice, v, sizeof(int32_t) * 64); }
    static void meg_tap(void *ctx, const int32_t *in, const int32_t *) { memcpy(static_cast<RefChip *>(ctx)->mix + 16, in, sizeof(int32_t) * 16); }
    RefChip(const void *wave, size_t bytes) {
        dev.set_wave_rom(wave, bytes);
        dev.m_voice_tap = voice_tap; dev.m_voice_tap_ctx = this;
        dev.m_meg_tap = meg_tap; dev.m_meg_tap_ctx = this;
    }
    void sample() {
        s32 l, r;
        dev.run_sample(l, r);
        for (int i = 0; i < 16; i++) mix[i] = swp30_probe::melo_raw(dev, i);
        dac[0] = l; dac[1] = r;
    }
    uint32_t count() const { return swp30_probe::sample_counter(dev); }
    // apply one access; returns the read value for reads
    uint16_t access(const Acc &a) {
        if (a.op == 'w') dev.write16(a.addr, uint16_t(a.data));
        else if (a.op == 'r') return dev.read16(a.addr);
        else if (a.op == 'm') dev.set_meli(int(a.addr), int32_t(a.data));
        return 0;
    }
};
