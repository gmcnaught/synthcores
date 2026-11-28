// SPDX-License-Identifier: GPL-2.0-or-later
// Yamaha SWP30: AWM2 voices and the mixer, as S-MU2000's swp30_device runs them
// (ref/swp30/swp30.cpp; BSD-3-Clause, Olivier Galibert and tarboh; NOTICE). Sample-exact to the
// reference: the 64 voice outputs and the 32 mixer outputs of every sample, and every voice's
// state (sim/swp30_bench.cpp).
//
// MEG: not in this slice (milestone Y3, first slice; docs/plan.md). It is taken as a MEG with an
// empty program, which is what the reference runs until the CPU loads one: the MEG return
// registers m20-m2F (mixer inputs 40-4F) hold the mixer's sends of the previous sample, and
// the DAC outputs (m30-m33) stay zero. MEG register accesses are ignored and read 0.
//
// Commands (one at a time; cmd_ready pulses when done). A command acts once cmd_n samples exist:
// the engine first makes samples until it has cmd_n, as the reference's CPU runs before each sample.
//   0 GEN    nothing more
//   1 WRITE  write16(cmd_addr, cmd_data[15:0])
//   2 READ   read16(cmd_addr), on rd_data while cmd_ready
//   3 MELI   MELI input cmd_addr[3:0] = cmd_data (from the other chip's MELO)
// Wave memory: 32-bit words at word address wv_addr (the chip's 25-bit space, as the reference's
// unmasked sums; the memory wraps), request held until acknowledged, data with the acknowledge.
module swp30
    import swp30_pkg::*;
#(
    parameter logic [31:0] RAND_SEED = 32'h9d14abd7     // swp30_device's default seed
)(
    input  logic        clk,
    input  logic        rst,

    input  logic        cmd_valid,
    input  logic [1:0]  cmd_kind,
    input  logic [31:0] cmd_n,
    input  logic [11:0] cmd_addr,
    input  logic [31:0] cmd_data,
    output logic        cmd_ready,
    output logic [15:0] rd_data,

    output logic        smp_valid,          // one clock after each sample; mix_out holds it
    output logic [31:0] sample_count,
    output logic [31:0] mix_out [32],       // MELO 0-15 (mix 00-0F), MEG sends m20-m2F (10-1F)
    output logic        vo_valid,           // each voice's output as it is made (bench)
    output logic [5:0]  vo_chan,
    output logic [31:0] vo_data,

    output logic        wv_req,
    output logic [31:0] wv_addr,
    input  logic        wv_ack,
    input  logic [31:0] wv_data
);
`include "swp30_tables.svh"

    localparam logic [1:0] CMD_GEN = 2'd0, CMD_WRITE = 2'd1, CMD_READ = 2'd2, CMD_MELI = 2'd3;

    // ---------------------------------------------------------------- storage
    voice_t vram [64];
    logic [5:0]  vra;               // read address (registered read)
    voice_t      vrd;
    logic        vwe;
    logic [5:0]  vwa;
    voice_t      vwd;
    always_ff @(posedge clk) begin
        if (vwe) vram[vwa] <= vwd;
        vrd <= vram[vra];
    end

    // mixer: entry 00-3F input = voice, 40-7F slots 38-3D of channels 00-3F; per entry vol 0-2, route 0-2
    logic [15:0] mixram [128][6];
    logic [6:0]  mra;
    logic [15:0] mrd [6];
    logic        mwe, mclr;
    logic [6:0]  icnt;
    logic [6:0]  mwa;
    logic [2:0]  mwk;
    logic [15:0] mwd;
    always_ff @(posedge clk) begin
        if (mclr) for (int k = 0; k < 6; k++) mixram[mwa][k] <= 0;
        else if (mwe) mixram[mwa][mwk] <= mwd;
        for (int k = 0; k < 6; k++) mrd[k] <= mixram[mra][k];
    end

    logic [31:0] sample_counter;
    logic [31:0] seed;
    logic [63:0] keyon_mask;
    logic [15:0] internal_adr;
    logic [31:0] meli [16];
    logic [31:0] megm [16];          // m20-m2F
    logic [31:0] acc [32];
    assign sample_count = sample_counter;

    // ---------------------------------------------------------------- the shared multiplier
    logic signed [32:0] ma, mb;
    logic signed [65:0] mp;
    assign mp = ma * mb;

    // ---------------------------------------------------------------- engine
    typedef enum logic [5:0] {
        E_INIT, E_IDLE, E_CMD,
        E_WR0, E_WR1, E_WR2, E_RD0, E_RD1, E_RD2,
        E_KON0, E_KON1, E_KON2, E_KON3,
        E_VL0, E_VL1, E_VL2, E_PEG, E_ACT,
        E_SFETCH, E_SWAIT, E_SEXT, E_DPCM, E_DWAIT, E_INTERP, E_PITCH,
        E_F0, E_FST, E_FMUL1, E_FMUL2, E_FMUL3, E_FRES,
        E_IIR, E_ENV, E_VOL, E_LFO, E_WB,
        E_MIX0, E_MIX1, E_MIXG, E_MEND
    } estate_t;
    estate_t st;

    voice_t V;
    logic [5:0]  ch;                 // voice / keyon channel
    logic [6:0]  minp;               // mixer input being added (00-5F)
    logic [31:0] min_val;
    logic [1:0]  mgrp;
    logic signed [31:0] lfo_p;       // pitch LFO this sample
    logic [31:0] lfo_a;              // amplitude LFO this sample
    // streaming
    logic [31:0] L [5];              // wave words adr+0..4
    logic [2:0]  fk, fhi;            // next / last word to fetch
    logic [31:0] fadr;               // word address of L[0]
    logic signed [15:0] sv [4];
    logic signed [31:0] dspos;
    logic [31:0] dba, dcv;
    logic [1:0]  ik;
    logic signed [31:0] racc;
    logic signed [15:0] s1;          // streaming output
    logic        trig;
    // filter
    logic        stg;                // 0 = filter 1, 1 = filter 2
    logic signed [31:0] in6, fy0, y0_1, fP, fQ, fH, fB;
    logic        f2on;
    logic [31:0] p2a, p2b;
    logic signed [31:0] s2, s3, s4;
    logic [2:0]  iq;
    logic signed [63:0] iacc;
    logic signed [31:0] ya;
    logic [15:0] eres;

    // read-back decode
    function automatic logic [15:0] reg_read(input voice_t v, input logic [5:0] slot, input logic [15:0] mx [6]);
        case (slot)
            6'h00: return v.f1a;   6'h01: return v.lvl1;   6'h02: return v.f2a;   6'h03: return v.lvl2;
            6'h04: return v.fb;    6'h05: return v.lfo_amp; 6'h06: return v.attack; 6'h07: return v.decay1;
            6'h08: return v.decay2; 6'h09: return v.rel_glo; 6'h0a: return v.lfo_tsp; 6'h0b: return v.peg_rate;
            6'h10: return v.pitch_off; 6'h11: return v.pitch;
            6'h12: return v.start[31:16]; 6'h13: return v.start[15:0];
            6'h14: return v.loop[31:16];  6'h15: return v.loop[15:0];
            6'h16: return v.address[31:16]; 6'h17: return v.address[15:0];
            6'h20: return v.ia01;  6'h22: return v.ib0;  6'h24: return v.ia00;
            6'h26: return v.ib1;   6'h28: return v.ia11; 6'h2a: return v.ia10;
            6'h32, 6'h33, 6'h34, 6'h35, 6'h36, 6'h37: return mx[3'(slot - 6'h32)];
            6'h38, 6'h39, 6'h3a, 6'h3b, 6'h3c, 6'h3d: return mx[3'(slot - 6'h38)];
            default: return 16'd0;
        endcase
    endfunction

    function automatic logic is_chan_slot(input logic [5:0] slot);
        return slot <= 6'h0b || (slot >= 6'h10 && slot <= 6'h17) || (slot >= 6'h20 && slot <= 6'h2b) || slot >= 6'h30;
    endfunction

    // one mixer output pair: what input x adds to the left and right sums
    function automatic logic [31:0] att_term(input logic [31:0] x, input logic [8:0] a);
        logic [31:0] t;
        t = x - 32'($signed(x * {28'd0, a[3:0]}) >>> 5);
        return 32'($signed(t) >>> a[7:4]);
    endfunction

    // the clamp of the 16-bit sample formats (scale_and_clamp_one)
    function automatic logic signed [15:0] scl(input logic signed [15:0] v, input logic [2:0] s);
        logic signed [31:0] x, lim;
        if (s == 0) return v;
        x = 32'(v) <<< s;
        lim = 32'sh8000 - (32'sd1 <<< s);
        if (x < -32'sh8000) return -16'sh8000;
        if (x > lim) return 16'(lim);
        return 16'(x);
    endfunction

    // the second-order part of a filter stage (Q term) is used by the odd IIR modes
    logic [3:0] fmode;
    logic [31:0] fx1, fx2, fyy0, fyy1, fh, fb_, fl, fn, fp1, fp2;

    // select the stage's state
    always_comb begin
        if (!stg) begin
            fmode = V.f1a[15:12];
            fx1 = V.f1_x1; fx2 = V.f1_x2; fyy0 = V.f1_y0; fyy1 = V.f1_y1;
            fh = V.f1_h; fb_ = V.f1_b; fl = V.f1_l; fn = V.f1_n; fp1 = V.p1_1; fp2 = p2a;
        end else begin
            fmode = V.f2a[15:12];
            fx1 = V.f2_x1; fx2 = V.f2_x2; fyy0 = V.f2_y0; fyy1 = V.f2_y1;
            fh = V.f2_h; fb_ = V.f2_b; fl = V.f2_l; fn = V.f2_n; fp1 = V.p1_2; fp2 = p2b;
        end
    end
    // the stage's input u (raw sample for filter 1, filter 1's output for filter 2) and its scale
    logic signed [31:0] fu, fus;
    assign fu = stg ? y0_1 : 32'(s1);
    assign fus = stg ? fu : (fu <<< 6);

    // wave fetch helpers
    logic [1:0] fmt;
    logic       rev;
    logic [2:0] wscale;
    logic signed [31:0] spos;
    logic [31:0] wbase;
    assign fmt = V.address[31:30];
    assign rev = V.loop[31];
    assign wscale = V.address[29:27];
    assign spos = rev ? -$signed(V.pos) - 32'sd1 : $signed(V.pos);
    assign wbase = {7'd0, V.address[24:0]};

    logic [31:0] loop_size;
    always_comb begin
        loop_size = {8'd0, V.loop[23:0]};
        if (loop_size == 0 && !(V.loop[31] || V.start[30])) loop_size = 32'h400;
    end

    // pitch
    logic signed [31:0] sp0, sp;
    logic [3:0]  pe;
    logic [31:0] pstep;
    always_comb begin
        sp0 = sext14(16'(V.pitch + {2'd0, V.peg_cur[13:0]})) + lfo_p;
        sp = sp0;
        if (V.ft_active) begin
            sp = sp0 + {{25{V.loop[30]}}, V.loop[30:24]};
            if (sp < -32'sh2000) sp = -32'sh2000;
            else if (sp > 32'sh1fff) sp = 32'sh1fff;
        end
        pe = sp[13:10] + 4'd8;
        pstep = ({19'd0, PITCH_BASE[sp[9:0]]} << 10) >> (4'd15 - pe);
    end

    // envelope step (combinational on V and the sample counter)
    logic [15:0] env_res, env_lvl_n;
    logic [1:0]  env_mode_n;
    always_comb begin
        logic signed [31:0] lv, lim;
        logic [15:0] reg_;
        env_res = V.env_level + {2'd0, V.rel_glo[7:0], 6'd0};
        env_lvl_n = V.env_level;
        env_mode_n = V.env_mode;
        lv = 32'(V.env_level);
        lim = 0; reg_ = 0;
        case (V.env_mode)
            ATTACK: begin
                lv = lv - 32'(level_step(32'(V.attack[15:8]) + ((32'(V.env_level) >> 9) << 2), sample_counter));
                if (lv <= 0) begin lv = 0; env_mode_n = DECAY1; end
                env_lvl_n = 16'(lv);
                if (V.attack[7:0] == 0) env_res = {2'd0, V.rel_glo[7:0], 6'd0};
            end
            DECAY1, DECAY2: begin
                reg_ = V.env_mode == DECAY1 ? V.decay1 : V.decay2;
                lim = 32'({reg_[7:0], 6'd0});
                if (lv < lim) begin
                    lv = lv + 32'(level_step(32'(reg_[15:8]), sample_counter));
                    if (lv > lim) lv = lim;
                end else if (lv > lim) begin
                    lv = lv - 32'(level_step(32'(reg_[15:8]), sample_counter));
                    if (lv < lim) lv = lim;
                end
                env_lvl_n = 16'(lv);
                if (lv == lim) begin
                    if (V.env_mode == DECAY1) env_mode_n = DECAY2;
                    else if (V.rel_glo[15]) env_mode_n = RELEASE;
                end
            end
            default: begin
                lv = lv + 32'(level_step(32'(V.rel_glo[15:8] ^ 8'h80), sample_counter));
                if (lv > 32'sh3fff) lv = 32'sh3fff;
                env_lvl_n = 16'(lv);
            end
        endcase
    end

    // keyon of one voice (the reference's keyon_w, per block); also draws the LFO's randoms
    function automatic voice_t keyon_voice(input voice_t v, input logic [31:0] sd_in, output logic [31:0] sd_out);
        voice_t k;
        logic signed [31:0] c2;
        logic [31:0] sd;
        k = v;
        k.pos = 32'(-$signed({8'd0, v.start[23:0]}) - 32'sd1);
        k.pos_dec = 0;
        k.ds0 = 0; k.ds1 = 0; k.ds2 = 0; k.ds3 = 0;
        k.dpcm_pos = k.pos + 1;
        k.dpcm_delta = 0;
        k.first = 1; k.ft_active = 0; k.done = 0;
        k.f1_x1 = 0; k.f1_x2 = 0; k.f1_y0 = 0; k.f1_y1 = 0; k.f1_h = 0; k.f1_b = 0; k.f1_l = 0; k.f1_n = 0;
        k.f2_x1 = 0; k.f2_x2 = 0; k.f2_y0 = 0; k.f2_y1 = 0; k.f2_h = 0; k.f2_b = 0; k.f2_l = 0; k.f2_n = 0;
        k.fcur = {5'd0, v.f1a[10:0], 16'd0};
        k.p1_1 = filter_p1({16'd0, v.f1a});
        c2 = filter_2_target(v.f2a);
        k.fcur2 = c2;
        k.p1_2 = filter_p1(c2 < 0 ? 32'd0 : 32'(c2 >>> 16));
        k.hx0 = 0; k.hy0 = 0; k.hx1 = 0; k.hy1 = 0;
        k.env_level = v.attack[7:0] != 0 ? {2'd0, v.attack[7:0], 6'd0} : 16'h2000;
        k.env_mode = ATTACK;
        sd = rand_next(sd_in);                  // swp.rand(), discarded
        k.lfo_counter = 0;
        case (v.lfo_tsp[15:14])
            2'd0: k.lfo_state = 0;
            2'd1: k.lfo_state = tri_state(18'd0);
            2'd2: k.lfo_state = 0;
            default: begin sd = rand_next(sd); k.lfo_state = rand_val(sd)[11:0]; end
        endcase
        k.peg_cur = sext14(v.pitch_off);
        k.peg_reached = 1;
        sd_out = sd;
        return k;
    endfunction

    always_ff @(posedge clk) begin
        cmd_ready <= 0;
        smp_valid <= 0;
        vo_valid <= 0;
        vwe <= 0;
        mwe <= 0;
        mclr <= 0;
        if (rst) begin
            st <= E_INIT;
            icnt <= 0;
            sample_counter <= 0;
            seed <= RAND_SEED;
            keyon_mask <= 0;
            internal_adr <= 0;
            wv_req <= 0;
            for (int i = 0; i < 16; i++) begin meli[i] <= 0; megm[i] <= 0; end
            for (int i = 0; i < 32; i++) begin acc[i] <= 0; mix_out[i] <= 0; end
        end else case (st)
            // power-on: every voice and mixer entry as the reference's reset()
            E_INIT: begin
                voice_t z;
                z = '0;
                z.env_level = 16'h3fff;
                z.env_mode = RELEASE;
                vwa <= icnt[5:0]; vwd <= z; vwe <= 1;
                mwa <= icnt; mclr <= 1;
                icnt <= icnt + 1;
                if (icnt == 7'd127) st <= E_IDLE;
            end
            E_IDLE: if (cmd_valid) begin
                if (cmd_n > sample_counter) begin
                    ch <= 0;
                    vra <= 0;
                    st <= E_VL0;
                end else st <= E_CMD;
            end

            // ------------------------------------------------ commands
            E_CMD: begin
                case (cmd_kind)
                    CMD_GEN: begin cmd_ready <= 1; st <= E_IDLE; end
                    CMD_MELI: begin meli[cmd_addr[3:0]] <= cmd_data; cmd_ready <= 1; st <= E_IDLE; end
                    CMD_WRITE: begin
                        if (is_chan_slot(cmd_addr[5:0])) begin
                            vra <= cmd_addr[11:6];
                            mra <= {cmd_addr[5:0] >= 6'h38, cmd_addr[11:6]};
                            st <= E_WR0;
                        end else begin
                            case (cmd_addr)
                                12'h04e: internal_adr <= cmd_data[15:0];
                                12'h18e: keyon_mask[63:48] <= cmd_data[15:0];
                                12'h18f: keyon_mask[47:32] <= cmd_data[15:0];
                                12'h1ce: keyon_mask[31:16] <= cmd_data[15:0];
                                12'h1cf: keyon_mask[15:0] <= cmd_data[15:0];
                                default: ;
                            endcase
                            if (cmd_addr == 12'h20e) begin ch <= 0; st <= E_KON0; end
                            else begin cmd_ready <= 1; st <= E_IDLE; end
                        end
                    end
                    default: begin   // CMD_READ
                        if (is_chan_slot(cmd_addr[5:0])) begin
                            vra <= cmd_addr[11:6];
                            mra <= {cmd_addr[5:0] >= 6'h38, cmd_addr[11:6]};
                            st <= E_RD0;
                        end else if (cmd_addr == 12'h04f) begin
                            vra <= internal_adr[5:0];
                            st <= E_RD0;
                        end else begin
                            case (cmd_addr)
                                12'h04e: rd_data <= internal_adr;
                                12'h18e: rd_data <= keyon_mask[63:48];
                                12'h18f: rd_data <= keyon_mask[47:32];
                                12'h1ce: rd_data <= keyon_mask[31:16];
                                12'h1cf: rd_data <= keyon_mask[15:0];
                                default: rd_data <= 0;
                            endcase
                            cmd_ready <= 1;
                            st <= E_IDLE;
                        end
                    end
                endcase
            end
            E_WR0: st <= E_WR1;               // vrd, mrd valid next clock
            E_WR1: begin
                voice_t w;
                logic [5:0] slot;
                logic [15:0] d;
                logic [31:0] pp;
                w = vrd;
                slot = cmd_addr[5:0];
                d = cmd_data[15:0];
                case (slot)
                    6'h00: w.f1a = d;
                    6'h01: w.lvl1 = d;
                    6'h02: w.f2a = d;
                    6'h03: w.lvl2 = d;
                    6'h04: begin
                        w.fb = d;
                        pp = 32'(d[15:11]) + 4;
                        w.p2 = 16'((32'h10 - {29'd0, pp[2:0]}) << (3'd4 - pp[5:3]));
                    end
                    6'h05: w.lfo_amp = d;
                    6'h06: w.attack = d;
                    6'h07: w.decay1 = d;
                    6'h08: w.decay2 = d;
                    6'h09: begin w.rel_glo = d; if (d[15]) w.env_mode = RELEASE; end
                    6'h0a: w.lfo_tsp = d;
                    6'h0b: w.peg_rate = d;
                    6'h10: begin w.pitch_off = d; if ($signed(w.peg_cur) != sext14(d)) w.peg_reached = 0; end
                    6'h11: w.pitch = d;
                    6'h12: w.start[31:16] = d;
                    6'h13: w.start[15:0] = d;
                    6'h14: w.loop[31:16] = d;
                    6'h15: w.loop[15:0] = d;
                    6'h16: w.address[31:16] = d;
                    6'h17: w.address[15:0] = d;
                    6'h20: w.ia01 = d;
                    6'h22: w.ib0 = d;
                    6'h24: w.ia00 = d;
                    6'h26: w.ib1 = d;
                    6'h28: w.ia11 = d;
                    6'h2a: w.ia10 = d;
                    default: ;
                endcase
                vwa <= cmd_addr[11:6]; vwd <= w; vwe <= 1;
                if (slot >= 6'h32 && slot <= 6'h3d) begin
                    mwa <= {slot >= 6'h38, cmd_addr[11:6]};
                    mwk <= slot >= 6'h38 ? 3'(slot - 6'h38) : 3'(slot - 6'h32);
                    mwd <= d; mwe <= 1;
                end
                st <= E_WR2;
            end
            E_WR2: begin cmd_ready <= 1; st <= E_IDLE; end
            E_RD0: st <= E_RD1;
            E_RD1: begin
                if (cmd_addr == 12'h04f) begin
                    case (internal_adr[15:8])
                        8'd0: rd_data <= {vrd.env_mode, vrd.env_level[13:0]};
                        8'd4: rd_data <= {1'b0, vrd.peg_reached, vrd.peg_cur[13:0]};
                        8'd6: rd_data <= 16'h8000;
                        default: rd_data <= 0;
                    endcase
                end else rd_data <= reg_read(vrd, cmd_addr[5:0], mrd);
                st <= E_RD2;
            end
            E_RD2: begin cmd_ready <= 1; st <= E_IDLE; end

            // ------------------------------------------------ keyon: every channel of the mask, in order
            E_KON0: begin
                if (keyon_mask[ch]) begin vra <= ch; st <= E_KON1; end
                else if (ch == 6'd63) begin keyon_mask <= 0; cmd_ready <= 1; st <= E_IDLE; end
                else ch <= ch + 1;
            end
            E_KON1: st <= E_KON2;
            E_KON2: begin
                logic [31:0] sd;
                vwd <= keyon_voice(vrd, seed, sd);
                seed <= sd;
                vwa <= ch; vwe <= 1;
                st <= E_KON3;
            end
            E_KON3: begin
                if (ch == 6'd63) begin keyon_mask <= 0; cmd_ready <= 1; st <= E_IDLE; end
                else begin ch <= ch + 1; st <= E_KON0; end
            end

            // ------------------------------------------------ one voice
            E_VL0: begin mra <= {1'b0, ch}; st <= E_VL1; end
            E_VL1: st <= E_VL2;
            E_VL2: begin V <= vrd; st <= E_PEG; end
            E_PEG: begin
                logic signed [31:0] tgt, cur, stp;
                tgt = sext14(V.pitch_off);
                cur = $signed(V.peg_cur);
                if (cur == tgt) V.peg_reached <= 1;
                else begin
                    stp = 32'(level_step(32'(V.peg_rate[14:8]) - 32'sd16, sample_counter));
                    if (cur < tgt) begin cur = cur + stp; if (cur > tgt) cur = tgt; end
                    else begin cur = cur - stp; if (cur < tgt) cur = tgt; end
                    V.peg_cur <= cur;
                    V.peg_reached <= cur == tgt;
                end
                st <= E_ACT;
            end
            E_ACT: begin
                logic signed [31:0] lp;
                logic [11:0] stt;
                if (V.env_level == 16'h3fff && V.env_mode == RELEASE) begin
                    s4 <= 0;
                    st <= E_WB;
                end else begin
                    lp = (32'(V.lfo_state) - 32'h800) * 32'(V.lfo_tsp[6:0]);
                    lfo_p <= V.lfo_tsp[7] ? lp >>> 9 : lp >>> 12;
                    stt = V.lfo_tsp[15:14] == 2'd1 ? (V.lfo_counter[17] ? (~V.lfo_counter[16:5]) & 12'hffe
                                                                         : V.lfo_counter[16:5] & 12'hffe)
                                                   : V.lfo_state;
                    lfo_a <= (32'(stt) * 32'(V.lfo_amp[6:0])) >> 5;
                    trig <= 0;
                    if (V.done) begin
                        s1 <= $signed(V.last);
                        st <= E_F0;
                    end else if (fmt == 2'd3) begin
                        if (rev) begin
                            sv[0] <= V.ds0; sv[1] <= V.ds1; sv[2] <= V.ds2; sv[3] <= V.ds3;
                            st <= E_INTERP; ik <= 0; racc <= 0;
                        end else begin
                            dspos <= $signed(V.dpcm_pos);
                            dba <= wbase + 32'($signed(V.dpcm_pos) >>> 2);
                            wv_addr <= wbase + 32'($signed(V.dpcm_pos) >>> 2);
                            wv_req <= 1;
                            st <= E_DWAIT;
                        end
                    end else begin
                        case (fmt)
                            2'd0: begin fadr <= wbase + 32'(spos >>> 1); fk <= 0; fhi <= spos[0] ? 3'd2 : 3'd1; end
                            2'd1: begin
                                fadr <= wbase + 32'(spos >>> 3) * 3;
                                case (spos[2:0])
                                    3'd0, 3'd1: begin fk <= 0; fhi <= 1; end
                                    3'd2:       begin fk <= 0; fhi <= 2; end
                                    3'd3, 3'd4: begin fk <= 1; fhi <= 2; end
                                    3'd5:       begin fk <= 1; fhi <= 3; end
                                    3'd6:       begin fk <= 2; fhi <= 3; end
                                    default:    begin fk <= 2; fhi <= 4; end
                                endcase
                            end
                            default: begin fadr <= wbase + 32'(spos >>> 2); fk <= 0; fhi <= spos[1:0] == 0 ? 3'd0 : 3'd1; end
                        endcase
                        st <= E_SFETCH;
                    end
                end
            end
            E_SFETCH: begin wv_addr <= fadr + 32'(fk); wv_req <= 1; st <= E_SWAIT; end
            E_SWAIT: if (wv_ack) begin
                wv_req <= 0;
                L[fk] <= wv_data;
                if (fk == fhi) st <= E_SEXT;
                else begin fk <= fk + 1; st <= E_SFETCH; end
            end
            E_SEXT: begin
                logic [15:0] v [4];
                logic [7:0] by [8];
                for (int i = 0; i < 4; i++) begin by[i] = L[0][8*i +: 8]; by[4 + i] = L[1][8*i +: 8]; end
                case (fmt)
                    2'd0: if (!spos[0]) begin v[0] = L[0][15:0]; v[1] = L[0][31:16]; v[2] = L[1][15:0]; v[3] = L[1][31:16]; end
                          else begin v[0] = L[0][31:16]; v[1] = L[1][15:0]; v[2] = L[1][31:16]; v[3] = L[2][15:0]; end
                    2'd1: case (spos[2:0])
                        3'd0: begin v[0] = {L[0][11:0], 4'd0}; v[1] = {L[0][23:12], 4'd0}; v[2] = {L[1][3:0], L[0][31:24], 4'd0}; v[3] = {L[1][15:4], 4'd0}; end
                        3'd1: begin v[0] = {L[0][23:12], 4'd0}; v[1] = {L[1][3:0], L[0][31:24], 4'd0}; v[2] = {L[1][15:4], 4'd0}; v[3] = {L[1][27:16], 4'd0}; end
                        3'd2: begin v[0] = {L[1][3:0], L[0][31:24], 4'd0}; v[1] = {L[1][15:4], 4'd0}; v[2] = {L[1][27:16], 4'd0}; v[3] = {L[2][7:0], L[1][31:28], 4'd0}; end
                        3'd3: begin v[0] = {L[1][15:4], 4'd0}; v[1] = {L[1][27:16], 4'd0}; v[2] = {L[2][7:0], L[1][31:28], 4'd0}; v[3] = {L[2][19:8], 4'd0}; end
                        3'd4: begin v[0] = {L[1][27:16], 4'd0}; v[1] = {L[2][7:0], L[1][31:28], 4'd0}; v[2] = {L[2][19:8], 4'd0}; v[3] = {L[2][31:20], 4'd0}; end
                        3'd5: begin v[0] = {L[2][7:0], L[1][31:28], 4'd0}; v[1] = {L[2][19:8], 4'd0}; v[2] = {L[2][31:20], 4'd0}; v[3] = {L[3][11:0], 4'd0}; end
                        3'd6: begin v[0] = {L[2][19:8], 4'd0}; v[1] = {L[2][31:20], 4'd0}; v[2] = {L[3][11:0], 4'd0}; v[3] = {L[3][23:12], 4'd0}; end
                        default: begin v[0] = {L[2][31:20], 4'd0}; v[1] = {L[3][11:0], 4'd0}; v[2] = {L[3][23:12], 4'd0}; v[3] = {L[4][3:0], L[3][31:24], 4'd0}; end
                    endcase
                    default: for (int i = 0; i < 4; i++) v[i] = {by[spos[1:0] + 3'(i)], 8'd0};
                endcase
                for (int i = 0; i < 4; i++) sv[i] <= scl($signed(v[i]), wscale);
                ik <= 0; racc <= 0;
                st <= E_INTERP;
            end
            // compressed: decode bytes up to pos+4, one a clock
            E_DWAIT: if (wv_ack) begin wv_req <= 0; dcv <= wv_data; st <= E_DPCM; end
            E_DPCM: begin
                if (dspos == $signed(V.pos) + 32'sd4) begin
                    V.dpcm_pos <= dspos;
                    sv[0] <= V.ds0; sv[1] <= V.ds1; sv[2] <= V.ds2; sv[3] <= V.ds3;
                    ik <= 0; racc <= 0;
                    st <= E_INTERP;
                end else begin
                    logic [1:0] mode;
                    logic [2:0] sc;
                    logic signed [31:0] accv, rem, d, smp, lim, y, dl;
                    logic [7:0] inp;
                    mode = V.address[26:25];
                    sc = V.address[29:27];
                    lim = 32'sh8000 - (32'sd1 <<< sc);
                    inp = dcv[8*dspos[1:0] +: 8];
                    accv = 32'($signed(V.ds3)) >>> sc;
                    rem = -$signed({29'd0, V.dpcm_delta[2:0]});
                    d = ($signed(V.dpcm_delta) >>> 8) + 32'(DPCM_EXPAND[inp]);
                    smp = (accv + d) <<< sc;
                    if (smp < -32'sh8000) smp = -32'sh8000;
                    else if (smp > lim) smp = lim;
                    d = (smp >>> sc) - accv;
                    case (mode)
                        2'd0: begin y = d * 7 + rem; dl = ((y >>> 3) <<< 8) + ((y[2:0] != 0) ? 32'(4'd8 - {1'b0, y[2:0]}) : 0); end
                        2'd1: begin y = d * 3 + rem; dl = ((y >>> 2) <<< 8) + ((y[1:0] != 0) ? 32'(3'd4 - {1'b0, y[1:0]}) : 0); end
                        2'd2: begin y = d + rem;     dl = ((y >>> 1) <<< 8) + (y[0] ? 32'd1 : 0); end
                        default: begin y = 0; dl = 0; end
                    endcase
                    V.ds0 <= V.ds1; V.ds1 <= V.ds2; V.ds2 <= V.ds3; V.ds3 <= 16'(smp);
                    V.dpcm_delta <= dl;
                    dspos <= dspos + 1;
                    if (dspos[1:0] == 2'd3) begin
                        dba <= dba + 1;
                        wv_addr <= dba + 1;
                        wv_req <= 1;
                        st <= E_DWAIT;
                    end
                end
            end
            // interpolation: four products, then the pitch step
            E_INTERP: begin
                logic [10:0] idx;
                logic signed [15:0] a0;
                idx = V.pos_dec[14:4];
                // order: -T0[~i]*v0, +T1[~i]*v1, +T1[i]*v2, -T0[i]*v3 (v0 = 0 on the first sample;
                // backwards non-compressed samples reversed)
                case (ik)
                    2'd0: begin
                        a0 = (rev && fmt != 2'd3) ? sv[3] : sv[0];
                        if (V.first) a0 = 0;
                        racc <= racc - 32'($signed({1'b0, INTERP_T0[~idx]})) * 32'(a0);
                    end
                    2'd1: racc <= racc + 32'($signed({1'b0, INTERP_T1[~idx]})) * 32'((rev && fmt != 2'd3) ? sv[2] : sv[1]);
                    2'd2: racc <= racc + 32'($signed({1'b0, INTERP_T1[idx]})) * 32'((rev && fmt != 2'd3) ? sv[1] : sv[2]);
                    default: racc <= racc - 32'($signed({1'b0, INTERP_T0[idx]})) * 32'((rev && fmt != 2'd3) ? sv[0] : sv[3]);
                endcase
                ik <= ik + 1;
                if (ik == 2'd3) st <= E_PITCH;
            end
            E_PITCH: begin
                logic signed [31:0] r, pd, ps;
                logic signed [15:0] res;
                r = racc >>> 10;
                res = r < -32'sh8000 ? -16'sh8000 : r > 32'sh7fff ? 16'sh7fff : 16'(r);
                s1 <= res;
                pd = $signed(V.pos_dec) + $signed(pstep);
                ps = $signed(V.pos);
                if (pd >= 32'sh8000) begin
                    V.first <= 0;
                    ps = ps + (pd >>> 15);
                    if (!V.ft_active && ps >= 0) V.ft_active <= 1;
                    pd = pd & 32'h7fff;
                    if (ps >= $signed(loop_size)) begin
                        if (!(V.loop[31] || V.start[30])) begin
                            ps = ps - $signed(loop_size);
                            pd = pd + ((V.start >>> 15) & 32'h7e00);
                            if (pd >= 32'sh8000) ps = ps + 1;
                            pd = pd & 32'h7fff;
                            V.dpcm_pos <= V.dpcm_pos - loop_size;
                        end else begin
                            V.done <= 1;
                            V.last <= res;
                            trig <= 1;
                            V.rel_glo <= V.rel_glo | 16'hff00;
                            V.env_mode <= RELEASE;
                        end
                    end
                end
                V.pos <= ps;
                V.pos_dec <= pd;
                st <= E_F0;
            end

            // ------------------------------------------------ filter block
            E_F0: begin
                logic [31:0] tgt, cur, r;
                logic signed [31:0] t2, c2, r2;
                logic [6:0] code;
                logic signed [31:0] p2v;
                in6 <= 32'(s1) <<< 6;
                // filter 1 glide
                tgt = {5'd0, V.f1a[10:0], 16'd0};
                cur = V.fcur;
                if (cur != tgt) begin
                    code = V.lvl1[14:8];
                    r = (32'd8 + {29'd0, code[2:0]}) << (5'(code[6:3]) + 5'd2);
                    if (cur < tgt) cur = (tgt - cur <= r) ? tgt : cur + r;
                    else cur = (cur - tgt <= r) ? tgt : cur - r;
                    V.fcur <= cur;
                    V.p1_1 <= filter_p1(cur >> 16);
                end
                // filter 2 glide
                t2 = filter_2_target(V.f2a);
                c2 = $signed(V.fcur2);
                if (c2 != t2) begin
                    code = V.lvl2[14:8];
                    r2 = $signed((32'd8 + {29'd0, code[2:0]}) << (5'(code[6:3]) + 5'd2)) * 3 / 2;
                    if (c2 < t2) c2 = (t2 - c2 <= r2) ? t2 : c2 + r2;
                    else c2 = (c2 - t2 <= r2) ? t2 : c2 - r2;
                    V.fcur2 <= c2;
                    V.p1_2 <= filter_p1(c2 < 0 ? 32'd0 : 32'(c2 >>> 16));
                end
                f2on <= ({1'b0, V.f2a[14:11], 11'd0} | (c2 < 0 ? 16'd0 : 16'(c2 >>> 16))) != 0;
                p2v = 32'(V.p2);
                p2a <= V.f1a[12] ? p2v : 32'h80;
                p2b <= V.f2a[12] ? p2v : 32'h80;
                stg <= 0;
                fy0 <= 0;
                if ((V.f1a & 16'h7fff) != 0) st <= E_FST;
                else st <= E_FRES;
            end
            // one stage: Chamberlin (3 products) or the IIR forms (1 or 2 products)
            E_FST: begin
                if (!(stg ? V.f2a[13] : V.f1a[13])) begin
                    ma <= $signed({1'b0, fp2}); mb <= $signed({fb_[31], fb_});   // p2 * B
                    st <= E_FMUL1;
                end else begin
                    logic signed [31:0] x;
                    case (fmode)
                        4'h2, 4'h3: x = fus - $signed(fyy0);
                        4'he, 4'hf: x = ($signed(fx1) <<< 6) - $signed(fyy0);
                        default:    x = 0 - $signed(fyy0);
                    endcase
                    ma <= $signed({1'b0, fp1}); mb <= $signed({x[31], x});
                    st <= E_FMUL1;
                end
            end
            E_FMUL1: begin
                if (!(stg ? V.f2a[13] : V.f1a[13])) begin
                    logic signed [31:0] h;
                    h = fus - $signed(fl) - 32'(mp >>> 7);
                    fH <= h;
                    ma <= $signed({1'b0, fp1}); mb <= 33'(h);
                    st <= E_FMUL2;
                end else begin
                    logic signed [31:0] d;
                    fP <= 32'(mp >>> 16);
                    d = $signed(fyy1) - $signed(fyy0);
                    ma <= $signed({1'b0, fp2}); mb <= 33'(d);
                    fQ <= 0;
                    st <= fmode[0] ? E_FMUL2 : E_FMUL3;
                end
            end
            E_FMUL2: begin
                if (!(stg ? V.f2a[13] : V.f1a[13])) begin
                    fB <= $signed(fb_) + 32'(mp >>> 16);
                    ma <= $signed({1'b0, fp1}); mb <= 33'($signed($signed(fb_) + 32'(mp >>> 16)));
                    st <= E_FMUL3;
                end else begin
                    fQ <= 32'(mp >>> 7);
                    st <= E_FMUL3;
                end
            end
            E_FMUL3: begin
                logic signed [31:0] y, nl, nn, base;
                if (!(stg ? V.f2a[13] : V.f1a[13])) begin
                    nn = fH + $signed(fl);
                    nl = $signed(fl) + 32'(mp >>> 16);
                    case (stg ? V.f2a[15:14] : V.f1a[15:14])
                        2'd0: y = nl;
                        2'd1: y = fB;
                        2'd2: y = fH;
                        default: y = nn;
                    endcase
                    if (!stg) begin V.f1_h <= fH; V.f1_b <= fB; V.f1_n <= nn; V.f1_l <= nl; end
                    else begin V.f2_h <= fH; V.f2_b <= fB; V.f2_n <= nn; V.f2_l <= nl; end
                end else begin
                    case (fmode)
                        4'h2:  base = $signed(fyy0);
                        4'h3:  base = 2 * $signed(fyy0) - $signed(fyy1);
                        4'h6:  base = ((fu - $signed(fx1)) <<< (stg ? 0 : 6)) + $signed(fyy0);
                        4'h7:  base = ((fu - $signed(fx1)) <<< (stg ? 0 : 6)) + 2 * $signed(fyy0) - $signed(fyy1);
                        4'ha, 4'he: base = ((fu - 2 * $signed(fx1) + $signed(fx2)) <<< (stg ? 0 : 6)) + $signed(fyy0);
                        default: base = ((fu - 2 * $signed(fx1) + $signed(fx2)) <<< (stg ? 0 : 6)) + 2 * $signed(fyy0) - $signed(fyy1);
                    endcase
                    y = base + fP + fQ;
                    if (!stg) begin V.f1_x2 <= fx1; V.f1_x1 <= fu; V.f1_y1 <= fyy0; V.f1_y0 <= y; end
                    else begin V.f2_x2 <= fx1; V.f2_x1 <= fu; V.f2_y1 <= fyy0; V.f2_y0 <= y; end
                end
                fy0 <= y;
                if (!stg && f2on) begin
                    y0_1 <= y;
                    stg <= 1;
                    st <= E_FST;
                end else st <= E_FRES;
            end
            E_FRES: begin
                logic signed [31:0] r;
                r = $signed(fvol(V.lvl1[7:0], in6)) + $signed(fvol(V.lvl2[7:0], fy0));
                if (r < -32'sh400000) r = -32'sh400000;
                else if (r > 32'sh3fffff) r = 32'sh3fffff;
                s2 <= r;
                iq <= 0; iacc <= 0;
                st <= E_IIR;
            end

            // ------------------------------------------------ IIR pair: six products
            E_IIR: begin
                logic signed [63:0] a;
                logic signed [31:0] c;
                case (iq)
                    3'd0: a = 64'($signed(V.ia00)) * 64'(s2);
                    3'd1: a = iacc + 64'($signed(V.ia01)) * 64'($signed(V.hx0));
                    3'd2: a = iacc + 64'($signed(V.ib0)) * 64'($signed(V.hy0));
                    3'd3: a = 64'($signed(V.ia10)) * 64'(ya);
                    3'd4: a = iacc + 64'($signed(V.ia11)) * 64'($signed(V.hx1));
                    default: a = iacc + 64'($signed(V.ib1)) * 64'($signed(V.hy1));
                endcase
                iacc <= a;
                if (iq == 3'd2 || iq == 3'd5) begin
                    a = a >>> 13;
                    c = a < -64'sh800000 ? -32'sh800000 : a > 64'sh7fffff ? 32'sh7fffff : 32'(a);
                    if (iq == 3'd2) ya <= c;
                    else begin
                        s3 <= c;
                        V.hx0 <= s2; V.hy0 <= ya; V.hx1 <= ya; V.hy1 <= c;
                    end
                end
                iq <= iq + 1;
                if (iq == 3'd5) st <= E_ENV;
            end

            // ------------------------------------------------ envelope and volume
            E_ENV: begin
                eres <= env_res;
                V.env_level <= env_lvl_n;
                V.env_mode <= env_mode_n;
                st <= E_VOL;
            end
            E_VOL: begin
                logic [31:0] lv, mul;
                logic signed [63:0] p;
                lv = 32'(eres) + lfo_a;
                if (lv >= 32'h3fff) s4 <= 0;
                else begin
                    mul = (32'h4000000 - ({22'd0, lv[9:0]} << 15)) >> lv[13:10];
                    p = 64'(s3) * 64'($signed({1'b0, mul}));
                    s4 <= 32'(p >>> 26);
                end
                st <= E_LFO;
            end
            E_LFO: begin
                logic [17:0] pc, nc;
                pc = V.lfo_counter;
                nc = pc + {12'd0, V.lfo_tsp[13:8]};
                if ((nc & 18'h3fc0) == 18'h2000) nc = nc + 18'h40;
                V.lfo_counter <= nc;
                case (V.lfo_tsp[15:14])
                    2'd0: V.lfo_state <= nc[17:6];
                    2'd1: V.lfo_state <= tri_state(nc);
                    2'd2: V.lfo_state <= nc[17] ? 12'hfff : 12'h000;
                    default: if (((pc ^ nc) & 18'h3fe00) != 0) begin
                        V.lfo_state <= rand_val(rand_next(seed))[11:0];
                        seed <= rand_next(seed);
                    end
                endcase
                st <= E_WB;
            end
            E_WB: begin
                vwa <= ch; vwd <= V; vwe <= 1;
                vo_valid <= 1; vo_chan <= ch; vo_data <= s4;
                min_val <= s4;
                minp <= {1'b0, ch};
                mgrp <= 0;
                st <= E_MIXG;               // mrd holds this voice's mixer entry (read at E_VL0)
            end

            // ------------------------------------------------ mixer: 4 outputs (8 sums) a clock
            E_MIXG: begin
                for (int j = 0; j < 4; j++) begin
                    logic [3:0] o;
                    logic [2:0] mode;
                    logic [7:0] sl;
                    logic [8:0] aL, aR;
                    o = {mgrp, 2'(j)};
                    mode = {mrd[3][o], mrd[4][o], mrd[5][o]};
                    case (mode[1:0])
                        2'd0: sl = mrd[1][15:8];
                        2'd1: sl = mrd[1][7:0];
                        2'd2: sl = mrd[2][15:8];
                        default: sl = mrd[2][7:0];
                    endcase
                    aL = {1'b0, mrd[0][15:8]} + {1'b0, sl};
                    aR = {1'b0, mrd[0][7:0]} + {1'b0, sl};
                    case (mode)
                        3'd1: begin acc[2*o] <= acc[2*o] + min_val; acc[2*o+1] <= acc[2*o+1] + min_val; end
                        3'd2: acc[2*o] <= acc[2*o] + min_val;
                        3'd3: acc[2*o+1] <= acc[2*o+1] + min_val;
                        3'd4, 3'd5, 3'd6, 3'd7: begin
                            if (aL < 9'hff) acc[2*o] <= acc[2*o] + att_term(min_val, aL);
                            if (aR < 9'hff) acc[2*o+1] <= acc[2*o+1] + att_term(min_val, aR);
                        end
                        default: ;
                    endcase
                end
                mgrp <= mgrp + 1;
                if (mgrp == 2'd3) begin
                    if (minp < 7'h3f) begin
                        ch <= ch + 1;
                        vra <= ch + 1;
                        st <= E_VL0;
                    end else if (minp == 7'h5f) st <= E_MEND;
                    else begin
                        minp <= minp == 7'h3f ? 7'h40 : minp + 1;
                        mra <= minp == 7'h3f ? 7'h40 : minp + 1;
                        st <= E_MIX0;
                    end
                end
            end
            E_MIX0: st <= E_MIX1;
            E_MIX1: begin
                min_val <= minp < 7'h50 ? megm[minp[3:0]] : meli[minp[3:0]];
                mgrp <= 0;
                st <= E_MIXG;
            end
            E_MEND: begin
                for (int i = 0; i < 32; i++) begin mix_out[i] <= acc[i]; acc[i] <= 0; end
                for (int i = 0; i < 16; i++) megm[i] <= acc[16 + i];
                sample_counter <= sample_counter + 1;
                smp_valid <= 1;
                st <= E_IDLE;
            end
            default: st <= E_IDLE;
        endcase
    end
endmodule
