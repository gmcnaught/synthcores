// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y1: the timing of srg320's SH-2 pipeline (modules/srg320-sh/core/SH_core.sv, VER = 1,
// with SH7604/MULT.sv) as a C++ model, for the reference. It is a port of the core's control
// logic only (stage registers, stalls, PC and fetch, the multiplier's busy counter), clocked
// once per CPU cycle (one CE). The decoder's control fields come from a table generated from
// srg320's own Decode() (cores/mu2000/tools/sh2_decode, layout below). Values come from the
// reference: the program-order stream of executed instructions with their T flag and PC, and
// a fetch callback for instruction words.
//
// Control word (sh2_decode_dump.sv): [2:0] LST, 3 SLP, 4 IID, 5 IBI, 6 VECR, 7 PCW, 8 BR.BI,
// [10:9] BR.BT, 11 BR.BD, 12 BR.BCV, 13 MEM.R, 14 MEM.W, [16:15] MEM.SZ, [18:17] MAC.S,
// 19 MAC.R, 20 MAC.W, [24:21] MAC.OP, [29:25] RA.N, 30 RA.R, 31 RA.W, [36:32] RB.N, 37 RB.R,
// 38 RB.W, 39 R0R, 40 ILI, 41 MEM.DF, 42 TAS, 43 CTRL.W, [45:44] CTRL.S.
//
// Zero wait states (memory answers in the cycle of the request), as the Y1 bench's default.
#pragma once

#include <cstdint>
#include <cstdio>
#include <deque>
#include <functional>
#include <string>
#include <vector>

namespace sh2pipe {

struct decode_table {
    std::vector<std::vector<uint64_t>> sigs;
    std::vector<uint32_t> index;    // [op][T][DS]
    std::vector<uint64_t> reset;

    bool load(const std::string &path, std::string &err)
    {
        std::FILE *f = std::fopen(path.c_str(), "rb");
        if (!f) { err = "cannot open " + path; return false; }
        uint32_t hdr[3];
        bool ok = std::fread(hdr, 4, 3, f) == 3 && hdr[0] == 0x44324853u && hdr[1] == 1;
        sigs.resize(ok ? hdr[2] : 0);
        for (auto &s : sigs) {
            uint8_t n = 0;
            ok = ok && std::fread(&n, 1, 1, f) == 1;
            s.resize(n);
            ok = ok && std::fread(s.data(), 8, n, f) == n;
        }
        index.resize(65536 * 4);
        ok = ok && std::fread(index.data(), 4, index.size(), f) == index.size();
        uint8_t n = 0;
        ok = ok && std::fread(&n, 1, 1, f) == 1;
        reset.resize(n);
        ok = ok && std::fread(reset.data(), 8, n, f) == n;
        std::fclose(f);
        if (!ok) err = "bad decode table " + path;
        return ok;
    }
    uint64_t get(uint16_t ir, unsigned state, bool t, bool ds, bool res) const
    {
        if (res) return state < reset.size() ? reset[state] : 0;
        const auto &s = sigs[index[ir * 4u + t * 2u + ds]];
        return state < s.size() ? s[state] : s.back();
    }
};

// Control word fields
inline unsigned LST(uint64_t c) { return c & 7; }
inline bool SLP(uint64_t c) { return c >> 3 & 1; }
inline bool IID(uint64_t c) { return c >> 4 & 1; }
inline bool PCW(uint64_t c) { return c >> 7 & 1; }
inline bool BI(uint64_t c) { return c >> 8 & 1; }
inline unsigned BT(uint64_t c) { return c >> 9 & 3; }      // 0 NOB, 1 CB, 2 UCB
inline bool BD(uint64_t c) { return c >> 11 & 1; }
inline bool BCV(uint64_t c) { return c >> 12 & 1; }
inline bool MEMR(uint64_t c) { return c >> 13 & 1; }
inline bool MEMW(uint64_t c) { return c >> 14 & 1; }
inline unsigned MACS(uint64_t c) { return c >> 17 & 3; }
inline bool MACR(uint64_t c) { return c >> 19 & 1; }
inline bool MACW(uint64_t c) { return c >> 20 & 1; }
inline unsigned MACOP(uint64_t c) { return c >> 21 & 15; }
inline unsigned RAN(uint64_t c) { return c >> 25 & 31; }
inline bool RAR(uint64_t c) { return c >> 30 & 1; }
inline bool RAW(uint64_t c) { return c >> 31 & 1; }
inline unsigned RBN(uint64_t c) { return c >> 32 & 31; }
inline bool RBR(uint64_t c) { return c >> 37 & 1; }
inline bool R0R(uint64_t c) { return c >> 39 & 1; }
inline bool ILI(uint64_t c) { return c >> 40 & 1; }
inline bool MEMANY(uint64_t c) { return MEMR(c) || MEMW(c) || MACR(c) || MACW(c); }

// One executed instruction, in program order, from the reference
struct record {
    uint32_t pc;
    uint16_t op;
    bool t_before;                  // SR.T before it (what the decoder sees for BT/BF)
};

struct tag { bool real = false, last = false; uint64_t seq = 0; };

class model {
public:
    // fetch(addr): the 32-bit word at addr & ~3 (instruction fetch), big-endian
    std::function<uint32_t(uint32_t)> fetch;
    // the record of sequence number seq (1-based), or nullptr if the reference has not run it yet
    std::function<const record *(uint64_t)> rec;
    // called when instruction seq retires (cycle = the CE count at its WB) and on each write
    std::function<void(uint64_t, uint64_t)> on_retire;
    std::function<void(uint64_t, uint64_t, uint32_t)> on_write;    // seq, cycle, address
    std::string error;
    bool bus_di_from_ma = false;    // the core latched a fetch word while MA held the bus

    explicit model(const decode_table &t) : dt(t) {}
    uint64_t cycle() const { return cyc; }

    // One CE cycle. Returns false if the model needs a record the reference has not produced
    // yet (call again once it has); nothing changes in that case.
    bool step()
    {
        const state &o = s;
        // ---- combinational
        const bool mult_busy = mult_cbus_busy(o);
        const bool bus_wait = mult_busy;
        const bool bus_stall = (o.MA_ACTIVE && bus_wait) || (o.IF_ACTIVE && bus_wait);
        const bool pc_stall = bus_stall || o.INST_SPLIT || o.IFID_STALL;
        const bool if_stall = pc_stall;
        const bool id_stall = bus_stall || o.INST_SPLIT;
        const bool ex_stall = id_stall;
        const bool ma_stall = bus_stall || o.MAWB_STALL;
        const bool wb_stall = ma_stall;
        const bool id_delay_slot = !BI(o.EX.di) && (BT(o.EX.di) == 1 || BT(o.EX.di) == 2);
        const bool squash = id_delay_slot && !BD(o.EX.di);
        uint16_t dec_ir;
        if (o.RES_EXP) dec_ir = 0;
        else if (squash) dec_ir = 0x0009;
        else if (o.IFID_STALL) dec_ir = o.EX.ir;
        else dec_ir = o.ID.ir;
        // T for the decoder: the T before the instruction being decoded (what the core's SR and
        // SR_NEW forwarding give a program instruction)
        const bool is_real = !o.RES_EXP && !squash;
        bool t = false;
        if (is_real) {
            const uint64_t want = o.STATE == 0 ? o.seq_ctr + 1 : o.seq_cur;
            const record *r = rec(want);
            if (!r) return false;
            t = r->t_before;
            if (o.STATE == 0 && (r->pc != o.ID.pc || r->op != dec_ir) && error.empty()) {
                char b[160];
                std::snprintf(b, sizeof b, "issue of %llu at cycle %llu: model has %08x %04x, reference %08x %04x",
                              (unsigned long long)want, (unsigned long long)cyc, o.ID.pc, dec_ir, r->pc, r->op);
                error = b;
            }
        }
        const uint64_t id_deci = dt.get(dec_ir, o.STATE, t, id_delay_slot, o.RES_EXP);
        if (ILI(id_deci) && !o.RES_EXP && error.empty()) error = "illegal instruction in the model";
        const uint64_t ex = o.EX.di;
        const bool ex_load = MEMR(ex) || (MACR(ex) && !MEMW(ex));
        const bool load_issue = ex_load && RAW(ex) &&
            ((RAN(ex) == RAN(id_deci) && RAR(id_deci)) || (RAN(ex) == RBN(id_deci) && RBR(id_deci)) ||
             (RAN(ex) == 0 && R0R(id_deci)));
        const bool inst_issue = ((o.IFID_STALL && !(o.PC & 2)) || !(o.ID.pc & 2)) && MEMANY(ex) && !IID(id_deci);
        const unsigned next_state = o.STATE == LST(id_deci) ? 0 : o.STATE + 1;
        const bool br_cond = BI(id_deci) && ((t == BCV(id_deci)) || BT(id_deci) == 2);

        // PCW target: the instruction after this one (after its delay slot when delayed)
        uint32_t target = 0;
        if (PCW(ex) && !ex_stall) {
            const uint64_t k = o.EX.t.real ? o.EX.t.seq + (BD(ex) ? 2 : 1) : 1;
            const record *r = rec(k);
            if (!r) return false;
            target = r->pc;
        }

        // ---- the multiplier (SH7604_MULT): MAC_SEL/OP/WE from MA
        const bool ma_go = o.MA_ACTIVE && !o.MAWB_STALL;
        const unsigned mac_sel = ma_go ? MACS(o.MA.di) : 0;
        const unsigned mac_op = ma_go ? MACOP(o.MA.di) : 0;
        const bool mac_we = MACS(o.MA.di) && MACW(o.MA.di) && o.MA_ACTIVE && !ma_stall;

        // ---- events of this cycle
        if (o.MA_ACTIVE && !o.MAWB_STALL && MEMW(o.MA.di) && !bus_wait && o.MA.t.real && on_write)
            on_write(o.MA.t.seq, cyc, o.MA.addr);
        if (o.WB.t.real && o.WB.t.last && !wb_stall && o.WB.t.seq != retired) {
            retired = o.WB.t.seq;
            if (on_retire) on_retire(o.WB.t.seq, cyc);
        }

        // ---- next state (non-blocking: reads only o)
        state n = o;
        if (mac_sel && mac_we) {
            n.MM_DONE = true;
            switch (mac_op) {
            case 1: case 2: case 3: case 9: if (mac_sel & 1) { n.MM_CYC = 4; n.MM_DONE = false; } break;
            case 6: case 7: n.MM_CYC = 1; n.MM_DONE = false; break;
            case 11: if (mac_sel & 1) { n.MM_CYC = 2; n.MM_DONE = false; } break;
            default: break;
            }
        }
        if (!o.MM_DONE) {
            if (o.MM_CYC != 0) n.MM_CYC = o.MM_CYC - 1;
            if (o.MM_CYC == 1) n.MM_DONE = true;
        }
        if (PCW(ex) && !ex_stall) n.PC = target;
        else if (!pc_stall && !SLP(id_deci)) n.PC = o.PC + 2;
        if (MEMANY(ex) && !o.INST_SPLIT && (!o.IF_ACTIVE || !bus_wait)) n.MA_ACTIVE = true;
        else if (!bus_wait && o.MA_ACTIVE) n.MA_ACTIVE = false;
        if (((o.PC & 2) && (!o.MA_ACTIVE || !bus_wait) && !o.IFID_STALL && !ex_stall) ||
            (o.EX.bc && (!o.MA_ACTIVE || !bus_wait)))
            n.IF_ACTIVE = true;
        else if (!bus_wait && o.IF_ACTIVE && !pc_stall) n.IF_ACTIVE = false;
        if ((inst_issue && !o.INST_SPLIT && (!o.MA_ACTIVE || !bus_wait) && (!o.IFID_STALL || o.STATE == LST(id_deci))) ||
            (load_issue && !o.INST_SPLIT && (!o.MA_ACTIVE || !bus_wait) && o.STATE == 0 && !ex_stall))
            n.INST_SPLIT = true;
        else if (o.INST_SPLIT && (!o.MA_ACTIVE || !bus_wait)) n.INST_SPLIT = false;
        if (o.INST_SPLIT && (!o.MA_ACTIVE || !bus_wait)) n.MAWB_STALL = true;
        else if (o.MAWB_STALL && (!o.IF_ACTIVE || !bus_wait)) n.MAWB_STALL = false;
        // IF
        {
            const bool from_bus = !(o.PC & 2) || o.MA.bc;
            uint32_t bus_di = 0;
            uint16_t new_ir;
            if (from_bus) {
                bus_di = fetch(o.PC & ~3u);
                new_ir = (o.PC & 2) ? uint16_t(bus_di) : uint16_t(bus_di >> 16);
            } else new_ir = o.SAVE_IR;
            if (SLP(id_deci)) new_ir = 0x0009;
            if (!if_stall) {
                if (from_bus) {
                    if (o.MA_ACTIVE) bus_di_from_ma = true;
                    n.SAVE_IR = uint16_t(bus_di);
                }
                if (LST(id_deci) == 0) { n.ID.ir = new_ir; n.ID.pc = o.PC; }
                else { n.SAVE_ID.ir = new_ir; n.SAVE_ID.pc = o.PC; }
            }
            if (!id_stall && LST(id_deci) != 0 && o.STATE == LST(id_deci)) n.ID = o.SAVE_ID;
        }
        if (!id_stall && o.STATE == 5 && o.RES_EXP) n.RES_EXP = false;
        // ID -> EX
        if (!id_stall) {
            tag tg;
            tg.real = is_real;
            tg.last = o.STATE == LST(id_deci);
            tg.seq = o.seq_cur;
            if (is_real && o.STATE == 0) { tg.seq = o.seq_ctr + 1; n.seq_ctr = o.seq_ctr + 1; n.seq_cur = o.seq_ctr + 1; }
            n.EX.ir = dec_ir; n.EX.pc = o.ID.pc; n.EX.di = id_deci; n.EX.bc = br_cond; n.EX.t = tg;
            n.STATE = next_state;
            n.IFID_STALL = next_state != 0;
        }
        if (!ex_stall) n.MA = o.EX;
        if (!ma_stall && !o.INST_SPLIT) n.WB = o.MA;
        else if (!(o.IF_ACTIVE && bus_wait) && o.MAWB_STALL) n.WB = o.MA;
        s = n;
        cyc++;
        return true;
    }

private:
    struct stage { uint16_t ir = 0; uint32_t pc = 0; uint64_t di = 0; bool bc = false; uint32_t addr = 0; tag t; };
    struct idreg { uint16_t ir = 0; uint32_t pc = 0; };
    struct state {
        uint32_t PC = 0;
        bool IF_ACTIVE = false, MA_ACTIVE = false, INST_SPLIT = false, MAWB_STALL = false;
        bool IFID_STALL = false, RES_EXP = true;
        unsigned STATE = 0;
        uint16_t SAVE_IR = 0;
        idreg ID, SAVE_ID;
        stage EX, MA, WB;
        bool MM_DONE = true;
        unsigned MM_CYC = 0;
        uint64_t seq_ctr = 0, seq_cur = 0;
    };

    static bool mult_cbus_busy(const state &o)
    {
        const bool ma_go = o.MA_ACTIVE && !o.MAWB_STALL;
        const unsigned sel = ma_go ? MACS(o.MA.di) : 0;
        const unsigned op = ma_go ? MACOP(o.MA.di) : 0;
        return !o.MM_DONE && (!(op & 4) ? (sel & 1) != 0 : sel != 0);
    }

    const decode_table &dt;
    state s;
    uint64_t cyc = 0, retired = 0;
};

} // namespace sh2pipe
