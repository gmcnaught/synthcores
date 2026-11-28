// SPDX-License-Identifier: GPL-2.0-or-later
// Yamaha SWP30: AWM2 voices and the mixer, as S-MU2000's swp30_device runs them
// (ref/swp30/swp30.cpp; BSD-3-Clause, Olivier Galibert and tarboh; NOTICE). Sample-exact to the
// reference: the 64 voice outputs and the 32 mixer outputs of every sample, and every voice's
// state (sim/swp30_bench.cpp).
//
// MEG: swp30_meg.sv, run after the mixer each sample (the reference's run_sample: sample_step,
// then the program). Its m20-m2F are the mixer's inputs 40-4F of the next sample, its m30/m31
// the DAC pair (adc_step) of the next sample. Its registers (constants, offsets, LFOs, program,
// map, reverb RAM) go to it through ra_*.
//
// A sample runs as four overlapped stages, each in voice order 0-63:
//   F1  reads the voice's streaming fields (sram, a copy of part of vram) and requests the wave
//       words the voice will use this sample, one a clock, ahead of the others;
//   F2  takes the words in order (dq) and makes the four samples to interpolate: the 8/12/16-bit
//       extract and scaling, or the compressed decode (one byte a clock);
//   C   the voice itself, as three stages on three voices at once: X interpolation, pitch step,
//       glides and LFO (2 clocks); Y the filter stages and the envelope (2-7); Z the IIR pair,
//       volume and the write back (3); a silent voice a clock in each. P prepares X's next voice;
//   M   adds the voice's output to the 32 mixer sums, 4 outputs (8 sums) a clock, then the 32
//       MEG/MELI inputs after the last voice.
// Stages touch different voices except through the FIFOs, and a voice's record is written only
// by C's Z, after F1, F2, X and Y have used it, so the order of the reference is kept. The only
// state shared between voices is the random seed (X, in voice order) and the mixer sums
// (wrapping adds, order free).
//
// Commands (one at a time; cmd_ready pulses when done). A command acts once cmd_n samples exist:
// the engine first makes samples until it has cmd_n, as the reference's CPU runs before each sample.
//   0 GEN    nothing more
//   1 WRITE  write16(cmd_addr, cmd_data[15:0])
//   2 READ   read16(cmd_addr), on rd_data while cmd_ready
//   3 MELI   MELI input cmd_addr[3:0] = cmd_data (from the other chip's MELO)
// Wave memory: 32-bit words at word address wv_addr (the chip's 25-bit space, as the reference's
// unmasked sums; the memory wraps). wv_req is a one-clock request, accepted on that clock; the
// data comes back in request order on wv_ack, at any latency. At most DQD words are requested
// and not yet used.
//
// NCHIP = 2: the MU2000's two chips on one datapath. The voice records, mixer entries and the
// per-chip registers (sample counter, random seed, keyon mask, internal address) are kept per
// chip; the stages above run one chip's sample at a time (cc), master and slave in turn, as the
// reference's mu2000::run_sample does. Each chip has its own MEG (the slave's left out with
// SLAVE_MEG = 0, a debug option: as an empty program, exact only while the firmware leaves the
// slave's MEG empty, which insertion effects on slave voices do not), which runs its program
// while the datapath goes on: the other chip's voices, then the chip's own next sample, whose X
// waits for the MEG before a random LFO step (the seed) and whose mixer waits for it before the
// MEG's returns (m20-m2F; so the sample's end, which replaces the sends, comes after it). Of a
// chip's commands only the MEG's registers and keyon (which draws from the seed) wait for its MEG. The MELI inputs are wired here as the MU2000 wires them: the master's 0-13 are the slave's
// MELO 0-13 of the previous sample, the slave's 0-5, 8, 9 the master's MELO 0-5, 8, 9 of the
// previous sample, each clamped to +-2^26 (swp30_device::melo); the slave's 6, 7 (A/D) and the
// others 0. Commands name their chip (cmd_chip); smp_valid comes when a chip's MEG ends, with
// smp_chip; mix_out / dac_out are the master's, mix_out1 / dac_out1 the slave's.
module swp30
    import swp30_pkg::*;
#(
    parameter logic [31:0] RAND_SEED = 32'h9d14abd7,    // swp30_device's default seed
    parameter int          DQD = 32,                    // wave words in flight or buffered
    parameter int          NCHIP = 1,                   // 1, or 2 (master and slave)
    parameter bit          SLAVE_MEG = 1                // NCHIP = 2: build the slave's MEG
)(
    input  logic        clk,
    input  logic        rst,

    input  logic        cmd_valid,
    input  logic        cmd_chip,           // NCHIP = 2: 0 master, 1 slave
    input  logic [1:0]  cmd_kind,
    input  logic [31:0] cmd_n,
    input  logic [11:0] cmd_addr,
    input  logic [31:0] cmd_data,
    output logic        cmd_ready,
    output logic [15:0] rd_data,

    output logic        smp_valid,          // one clock after each sample; mix_out holds it
    output logic        smp_chip,           // NCHIP = 2: whose sample
    output logic [31:0] sample_count,
    output logic [31:0] mix_out [32],       // MELO 0-15 (mix 00-0F), MEG sends m20-m2F (10-1F)
    output logic [31:0] mix_out1 [32],      // NCHIP = 2: the slave's
    output logic        vo_valid,           // each voice's output as it is made (bench)
    output logic [5:0]  vo_chan,
    output logic [31:0] vo_data,

    output logic        wv_req,
    output logic [31:0] wv_addr,
    input  logic        wv_ack,
    input  logic [31:0] wv_data,

    output logic [31:0] dac_out [2],        // the sample's DAC pair (adc_step's m_adc[0], [1])
    output logic [31:0] dac_out1 [2],       // NCHIP = 2: the slave's
    // reverb RAM and sine table (swp30_meg.sv); rv1_* / st1_* the slave MEG's
    output logic        rv_req,
    output logic        rv_we,
    output logic [17:0] rv_addr,
    output logic [15:0] rv_wdata,
    input  logic        rv_ready,
    input  logic        rv_ack,
    input  logic [15:0] rv_rdata,
    output logic        st_req,
    output logic [14:0] st_addr,
    input  logic        st_ack,
    input  logic [15:0] st_data,
    output logic        rv1_req,
    output logic        rv1_we,
    output logic [17:0] rv1_addr,
    output logic [15:0] rv1_wdata,
    input  logic        rv1_ready,
    input  logic        rv1_ack,
    input  logic [15:0] rv1_rdata,
    output logic        st1_req,
    output logic [14:0] st1_addr,
    input  logic        st1_ack,
    input  logic [15:0] st1_data
);
`include "swp30_tables.svh"

    localparam logic [1:0] CMD_GEN = 2'd0, CMD_WRITE = 2'd1, CMD_READ = 2'd2, CMD_MELI = 2'd3;
    localparam int DQB = $clog2(DQD);
    typedef logic [DQB:0] dcnt_t;
    localparam bit PAIR = NCHIP > 1;
    localparam int VI = $clog2(64 * NCHIP);      // voice record index {chip, channel}
    localparam int MI = $clog2(128 * NCHIP);     // mixer entry index {chip, entry}
    logic cc;                                    // the chip the stages and commands work on

    // ---------------------------------------------------------------- storage
    // the streaming fields F1 and F2 read, copied from every write of vram
    typedef struct packed {
        logic [31:0] address;
        logic        rev, inact, done;
        logic [31:0] pos, dpcm_pos;
        logic [15:0] ds0, ds1, ds2, ds3;
        logic [31:0] dpcm_delta;
    } strm_t;
    function automatic strm_t to_strm(input voice_t v);
        strm_t s;
        s.address = v.address; s.rev = v.loop[31];
        s.inact = v.env_level == 16'h3fff && v.env_mode == RELEASE;
        s.done = v.done; s.pos = v.pos; s.dpcm_pos = v.dpcm_pos;
        s.ds0 = v.ds0; s.ds1 = v.ds1; s.ds2 = v.ds2; s.ds3 = v.ds3; s.dpcm_delta = v.dpcm_delta;
        return s;
    endfunction

    voice_t vram [64 * NCHIP];
    logic [5:0]  vra;               // read address (registered read), in chip cc
    voice_t      vrd;
    logic        vwe;
    logic [5:0]  vwa;
    voice_t      vwd;
    strm_t       sram [64 * NCHIP];
    logic [5:0]  sra1;
    strm_t       srd1;
    always_ff @(posedge clk) begin
        if (vwe) begin vram[VI'({cc, vwa})] <= vwd; sram[VI'({cc, vwa})] <= to_strm(vwd); end
        vrd <= vram[VI'({cc, vra})];
        srd1 <= sram[VI'({cc, sra1})];
    end

    // mixer: entry 00-3F input = voice, 40-7F slots 38-3D of channels 00-3F; per entry vol 0-2, route 0-2
    // (six RAMs, one a field, so that each is a plain block RAM)
    logic [6:0]  mra;
    logic [15:0] mrd [6];
    logic        mwe, mclr;
    logic [7:0]  icnt;
    logic [6:0]  mwa;
    logic [2:0]  mwk;
    logic [15:0] mwd;
    genvar gk;
    generate
        for (gk = 0; gk < 6; gk++) begin : mixram
            logic [15:0] ram [128 * NCHIP];
            always_ff @(posedge clk) begin
                if (mclr || (mwe && mwk == 3'(gk))) ram[MI'({cc, mwa})] <= mclr ? 16'd0 : mwd;
                mrd[gk] <= ram[MI'({cc, mra})];
            end
        end
    endgenerate

    // the active chip's registers; the other chip's wait in bk_* (NCHIP = 2)
    logic [31:0] sample_counter;
    logic [31:0] seed;
    logic [63:0] keyon_mask;
    logic [15:0] internal_adr;
    logic [31:0] bk_sample_counter, bk_seed;
    logic [63:0] bk_keyon_mask;
    logic [15:0] bk_internal_adr;
    logic [31:0] meli [16];
    logic [31:0] megm [16], megm0 [16], megm1 [16];   // m20-m2F (the MEGs')
    logic [31:0] mdac0 [2], mdac1 [2];
    logic        ra_valid, meg_run;
    logic        ra_done, ra_done0, ra_done1, meg_done0, meg_done1;
    logic [15:0] ra_rdata, ra_rdata0, ra_rdata1;
    logic [31:0] meg_seed0, meg_seed1;
    logic [31:0] meg_sends0 [16], meg_sends1 [16];
    logic [31:0] sc0, sc1;                       // each chip's sample counter, for its MEG
    logic [1:0]  megbusy;                        // the chip's MEG is running its program
    logic [31:0] melo_old [10];                  // NCHIP = 2: the master's MELO 0-9 of the sample before
    logic [1:0]  smp_pend;                       // NCHIP = 2: a chip's sample to report on smp_valid
    function automatic logic [31:0] melo_clamp(input logic [31:0] x);   // swp30_device::melo
        if ($signed(x) < -32'sh4000000) return 32'hfc000000;
        if ($signed(x) > 32'sh4000000) return 32'h04000000;
        return x;
    endfunction
    always_comb begin
        for (int i = 0; i < 16; i++) begin meg_sends0[i] = mix_out[16 + i]; meg_sends1[i] = mix_out1[16 + i]; end
        sc0 = (PAIR && cc) ? bk_sample_counter : sample_counter;
        sc1 = cc ? sample_counter : bk_sample_counter;
        for (int i = 0; i < 16; i++) megm[i] = cc ? megm1[i] : megm0[i];
        ra_done = cc ? ra_done1 : ra_done0;
        ra_rdata = cc ? ra_rdata1 : ra_rdata0;
    end
    swp30_meg meg (
        .clk, .rst,
        .ra_valid(ra_valid && !cc), .ra_we(cmd_kind == CMD_WRITE), .ra_addr(cmd_addr), .ra_wdata(cmd_data[15:0]),
        .ra_done(ra_done0), .ra_rdata(ra_rdata0),
        .run(meg_run && !cc), .sends(meg_sends0), .scount(sc0), .seed_in(seed),
        .seed_out(meg_seed0), .run_done(meg_done0), .mret(megm0), .mdac(mdac0),
        .rv_req, .rv_we, .rv_addr, .rv_wdata, .rv_ready, .rv_ack, .rv_rdata,
        .st_req, .st_addr, .st_ack, .st_data
    );
    generate
        if (PAIR && SLAVE_MEG) begin : g_meg1
            swp30_meg meg1 (
                .clk, .rst,
                .ra_valid(ra_valid && cc), .ra_we(cmd_kind == CMD_WRITE), .ra_addr(cmd_addr), .ra_wdata(cmd_data[15:0]),
                .ra_done(ra_done1), .ra_rdata(ra_rdata1),
                .run(meg_run && cc), .sends(meg_sends1), .scount(sc1), .seed_in(seed),
                .seed_out(meg_seed1), .run_done(meg_done1), .mret(megm1), .mdac(mdac1),
                .rv_req(rv1_req), .rv_we(rv1_we), .rv_addr(rv1_addr), .rv_wdata(rv1_wdata),
                .rv_ready(rv1_ready), .rv_ack(rv1_ack), .rv_rdata(rv1_rdata),
                .st_req(st1_req), .st_addr(st1_addr), .st_ack(st1_ack), .st_data(st1_data)
            );
        end else begin : g_nomeg1
            // no slave MEG, as an empty program: m20-m2F are the sends of the sample before (the
            // mixer reads them before this sample's sends replace them), m30/m31 0, the seed
            // unchanged, its registers read 0. Exact only while the firmware leaves the slave's MEG
            // empty
            logic dn, rd;
            logic [31:0] sd;
            always_ff @(posedge clk) begin
                dn <= meg_run && cc; sd <= seed;
                rd <= ra_valid && cc;
            end
            assign meg_done1 = dn;
            assign meg_seed1 = sd;
            assign ra_done1 = rd;
            assign ra_rdata1 = 16'd0;
            always_comb begin
                for (int i = 0; i < 16; i++) megm1[i] = mix_out1[16 + i];
                mdac1[0] = 32'd0; mdac1[1] = 32'd0;
            end
            assign rv1_req = 1'b0; assign rv1_we = 1'b0; assign rv1_addr = 18'd0; assign rv1_wdata = 16'd0;
            assign st1_req = 1'b0; assign st1_addr = 15'd0;
        end
    endgenerate
    function automatic logic is_meg_reg(input logic [11:0] a);
        case (a[5:0])
            6'h21, 6'h23, 6'h25, 6'h27, 6'h29, 6'h2b, 6'h30, 6'h31, 6'h3e, 6'h3f: return 1'b1;
            default: ;
        endcase
        case (a)
            12'h40e, 12'h40f, 12'h44e, 12'h44f, 12'h48e, 12'h48f,
            12'h60e, 12'h64e, 12'h68e, 12'h6ce, 12'h70e, 12'h74e, 12'h78e, 12'h7ce,
            12'h80e, 12'h80f, 12'h84e, 12'h94e, 12'h94f, 12'h98e, 12'h98f: return 1'b1;
            default: return 1'b0;
        endcase
    endfunction
    function automatic logic [31:0] adc(input logic [31:0] m);
        logic signed [31:0] x;
        x = $signed(m) >>> 4;
        if (x < -32'sh20000) return 32'hfffe0000;
        if (x > 32'sh1ffff) return 32'h0001ffff;
        return x;
    endfunction
    logic [31:0] acc [32];
    assign sample_count = sample_counter;

    // ---------------------------------------------------------------- helpers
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
        t = x - 32'($signed(mul4(x, a[3:0])) >>> 5);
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

    // the stored position as the non-compressed formats read it (backwards reversed)
    function automatic logic signed [31:0] spos_of(input logic [31:0] pos, input logic rev);
        return rev ? -$signed(pos) - 32'sd1 : $signed(pos);
    endfunction

    // first and last word (relative to the base word) a non-compressed read uses
    function automatic logic [9:0] pcm_span(input logic [1:0] fmt, input logic signed [31:0] sp);
        // {first[2:0], last[2:0]} in [5:3], [2:0]
        case (fmt)
            2'd0: return {4'd0, 3'd0, sp[0] ? 3'd2 : 3'd1};
            2'd1: case (sp[2:0])
                3'd0, 3'd1: return {4'd0, 3'd0, 3'd1};
                3'd2:       return {4'd0, 3'd0, 3'd2};
                3'd3, 3'd4: return {4'd0, 3'd1, 3'd2};
                3'd5:       return {4'd0, 3'd1, 3'd3};
                3'd6:       return {4'd0, 3'd2, 3'd3};
                default:    return {4'd0, 3'd2, 3'd4};
            endcase
            default: return {4'd0, 3'd0, sp[1:0] == 0 ? 3'd0 : 3'd1};
        endcase
    endfunction
    function automatic logic [31:0] pcm_base(input logic [31:0] address, input logic signed [31:0] sp);
        logic [31:0] wb;
        wb = {7'd0, address[24:0]};
        case (address[31:30])
            2'd0:    return wb + 32'(sp >>> 1);
            2'd1:    return wb + 32'(sp >>> 3) * 3;
            default: return wb + 32'(sp >>> 2);
        endcase
    endfunction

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
        k.first_smp = 1; k.ft_active = 0; k.done = 0;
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
            default: begin sd = rand_next(sd); k.lfo_state = 12'(rand_val(sd)); end
        endcase
        k.peg_cur = sext14(v.pitch_off);
        k.peg_reached = 1;
        sd_out = sd;
        return k;
    endfunction

    // the pitch EG step (pitch_block)
    function automatic voice_t peg_step(input voice_t v, input logic [31:0] sc);
        voice_t k;
        logic signed [31:0] tgt, cur, stp;
        k = v;
        tgt = sext14(v.pitch_off);
        cur = $signed(v.peg_cur);
        if (cur == tgt) k.peg_reached = 1;
        else begin
            stp = 32'(level_step(32'(v.peg_rate[14:8]) - 32'sd16, sc));
            if (cur < tgt) begin cur = cur + stp; if (cur > tgt) cur = tgt; end
            else begin cur = cur - stp; if (cur < tgt) cur = tgt; end
            k.peg_cur = cur;
            k.peg_reached = cur == tgt;
        end
        return k;
    endfunction

    // ---------------------------------------------------------------- FIFOs between the stages
    // fq: F1 -> F2, the streaming record of each voice whose words have been (or are being) requested
    strm_t      fq [4];
    logic [1:0] fq_w, fq_r;
    logic [2:0] fq_n;
    // dq: wave words, in request order
    logic [31:0] dq [DQD];
    logic [DQB-1:0] dq_w, dq_r;
    dcnt_t          dcnt;            // requested and not yet taken by F2
    dcnt_t          dq_n;            // in dq
    // rq: F2 -> C, the four samples to interpolate and the compressed decoder's new state
    typedef struct packed {
        logic        upd;            // compressed forward: ds0-3, dpcm_delta, dpcm_pos below
        logic [15:0] sv0, sv1, sv2, sv3;
        logic [15:0] ds0, ds1, ds2, ds3;
        logic [31:0] delta, dpos;
    } fres_t;
    fres_t rq [2];
    logic   rq_w, rq_r;
    logic [1:0] rq_n;
    // mq: C -> M, mixer inputs (00-3F voices, 40-5F MEG returns and MELI)
    logic [6:0]  mq_i [4];
    logic [31:0] mq_v [4];
    logic [1:0]  mq_w, mq_r;
    logic [2:0]  mq_n;

    // ---------------------------------------------------------------- stage registers
    typedef enum logic [4:0] {
        E_INIT, E_IDLE, E_CMD,
        E_WR0, E_WR1, E_WR2, E_RD0, E_RD1, E_RD2,
        E_KON0, E_KON1, E_KON2, E_KON3,
        E_RUN, E_MEND, E_MEG0, E_MEG1, E_MRA, E_SWAP, E_INI2
    } estate_t;
    estate_t st;
    logic go;

    typedef enum logic [1:0] { F1_IDLE, F1_W, F1_D, F1_ISS } f1state_t;
    f1state_t f1st;
    logic [5:0]  f1ch;
    logic [31:0] faddr;
    logic [31:0] fleft;

    typedef enum logic [2:0] { F2_A, F2_P, F2_X, F2_DW, F2_D, F2_E } f2state_t;
    f2state_t f2st;
    strm_t       fs;                 // the voice F2 is on
    logic [31:0] L [5];
    logic [2:0]  fk, fhi;
    logic signed [31:0] dspos;
    logic [31:0] dcv, dl;
    logic [15:0] d0, d1, d2, d3;
    logic signed [10:0] ex_r;        // DPCM_EXPAND of the byte at dspos
    logic signed [31:0] acc_r;       // d3 >>> scale, the decoder's accumulator
    logic [6:0]  f2n;                // voices F2 has finished this sample

    // C runs as three overlapped stages, each on its own voice, in voice order:
    //   X  load (from P and F2) and C_B: interpolation, pitch step, glides, p2 * B, LFO (the seed)
    //   Y  the filter stages (C_Q or C_F0-C_F2, twice for two stages) and C_R (envelope, s2)
    //   Z  the IIR pair (C_I1, C_I2), volume, write back and the mixer (C_V)
    // A stage hands its voice to the next when that one is free (x_full, y_full); only Z writes
    // the record back. Silent voices go through X, Y and Z a clock each.
    typedef enum logic [1:0] { X_IDLE, X_A, X_B } xstate_t;
    typedef enum logic [3:0] { Y_IDLE, Y_Q, Y_F0, Y_F1, Y_F2, Y_R } ystate_t;
    typedef enum logic [1:0] { Z_IDLE, Z_I1, Z_I2, Z_V } zstate_t;
    xstate_t xst;
    ystate_t yst;
    zstate_t zst;
    logic [3:0]  cst;                // the Y stage (bench profile)
    assign cst = 4'(yst);
    logic [5:0]  cch;                // keyon's channel
    logic [5:0]  xch, xcho, ych, zch;   // X's next voice; the voice X, Y, Z hold
    logic        x_full, y_full, xsil, ysil, xf1on;
    logic        vage;               // vrd holds vram[vra]
    logic [5:0]  xi;                 // M: MEG/MELI mixer inputs taken this sample
    logic        cdone;

    typedef enum logic [2:0] { P_IDLE, P_W, P_1, P_2, P_RDY } pstate_t;
    pstate_t pst;

    typedef enum logic [1:0] { M_IDLE, M_W, M_D, M_G } mstate_t;
    mstate_t mst;
    logic [1:0]  mgrp;
    logic [31:0] min_val, nval;
    logic        mnext;
    logic        m2v;                // M2: the terms of group m2g are added next clock
    logic [1:0]  m2g;
    logic [31:0] tL [4], tR [4];
    logic [3:0]  enL, enR;
    logic [2:0]  dmode [16];         // the entry, decoded per output (mode, left and right attenuation)
    logic [8:0]  daL [16], daR [16];

    // C datapath: X
    voice_t VX;
    logic signed [31:0] lfo_p;       // pitch LFO this sample
    logic [31:0] lfo_a_x;            // amplitude LFO this sample
    logic signed [15:0] sv [4];
    logic [10:0] t0n, t1n, t1i, t0i; // interpolation factors (T0[~i], T1[~i], T1[i], T0[i])
    logic [12:0] pbase;
    logic [3:0]  pe;
    logic signed [15:0] s1x;
    logic signed [41:0] p2B1x, p2B2x;
    logic        f2onx;
    logic [31:0] p2ax, p2bx;
    // Y
    voice_t VY;
    logic [31:0] lfo_a_y;
    logic signed [15:0] s1;
    logic        stg;                // 0 = filter 1, 1 = filter 2
    logic signed [31:0] y0_1, fy0, fH, fB;
    logic signed [49:0] fPh;         // p1 * h, p1 * x
    logic signed [41:0] fPq;         // p2 * B, p2 * d
    logic signed [41:0] p2B1, p2B2;
    logic        f2on;
    logic [31:0] p2a, p2b;
    logic signed [31:0] s2y;
    logic [15:0] eresy;
    logic signed [31:0] fv1;         // fvol(lvl1, s1 << 6), made in the clock after C_B
    // Z
    voice_t VZ;
    logic [31:0] lfo_a;
    logic signed [31:0] s2, s3, ya;
    logic [15:0] eres;

    // ---------------------------------------------------------------- C: combinational parts
    logic [1:0] fmt;
    logic       rev;
    assign fmt = VX.address[31:30];
    assign rev = VX.loop[31];

    logic [31:0] loop_size;
    always_comb begin
        loop_size = {8'd0, VX.loop[23:0]};
        if (loop_size == 0 && !(VX.loop[31] || VX.start[30])) loop_size = 32'h400;
    end

    // P: the next voice, prepared while C runs the current one (P0: pitch EG step and LFO values
    // from the record; P1: pitch sum and interpolation factors; P2: pitch table)
    fres_t  rqh;
    assign rqh = rq[rq_r];
    logic signed [31:0] lfo_p_n;
    logic [31:0] lfo_a_n;
    always_comb begin
        logic signed [31:0] lp;
        logic [11:0] stt;
        lp = (32'(vrd.lfo_state) - 32'h800) * 32'(vrd.lfo_tsp[6:0]);
        lfo_p_n = vrd.lfo_tsp[7] ? lp >>> 9 : lp >>> 12;
        stt = vrd.lfo_tsp[15:14] == 2'd1 ? (vrd.lfo_counter[17] ? (~vrd.lfo_counter[16:5]) & 12'hffe
                                                                  : vrd.lfo_counter[16:5] & 12'hffe)
                                          : vrd.lfo_state;
        lfo_a_n = (32'(stt) * 32'(vrd.lfo_amp[6:0])) >> 5;
    end
    voice_t Pv;                      // the record after the pitch EG step
    logic signed [31:0] lfo_p_r, sp_r;
    logic [31:0] lfo_a_r;
    logic        psil;               // silent: only the pitch EG step
    logic [12:0] pbase_r;
    logic [3:0]  pe_r;
    logic [10:0] t0n_r, t1n_r, t1i_r, t0i_r;
    logic signed [31:0] sp_n;
    always_comb begin
        logic signed [31:0] sp0;
        sp0 = sext14(16'(Pv.pitch + {2'd0, Pv.peg_cur[13:0]})) + lfo_p_r;
        sp_n = sp0;
        if (Pv.ft_active) begin
            sp_n = sp0 + {{25{Pv.loop[30]}}, Pv.loop[30:24]};
            if (sp_n < -32'sh2000) sp_n = -32'sh2000;
            else if (sp_n > 32'sh1fff) sp_n = 32'sh1fff;
        end
    end
    logic [31:0] pstep;
    assign pstep = ({19'd0, pbase} << 10) >> (4'd15 - pe);

    // envelope step (combinational on VY and the sample counter)
    logic [15:0] env_res, env_lvl_n;
    logic [1:0]  env_mode_n;
    always_comb begin
        logic signed [31:0] lv, lim;
        logic [15:0] reg_;
        env_res = VY.env_level + {2'd0, VY.rel_glo[7:0], 6'd0};
        env_lvl_n = VY.env_level;
        env_mode_n = VY.env_mode;
        lv = 32'(VY.env_level);
        lim = 0; reg_ = 0;
        case (VY.env_mode)
            ATTACK: begin
                lv = lv - 32'(level_step(32'(VY.attack[15:8]) + ((32'(VY.env_level) >> 9) << 2), sample_counter));
                if (lv <= 0) begin lv = 0; env_mode_n = DECAY1; end
                env_lvl_n = 16'(lv);
                if (VY.attack[7:0] == 0) env_res = {2'd0, VY.rel_glo[7:0], 6'd0};
            end
            DECAY1, DECAY2: begin
                reg_ = VY.env_mode == DECAY1 ? VY.decay1 : VY.decay2;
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
                    if (VY.env_mode == DECAY1) env_mode_n = DECAY2;
                    else if (VY.rel_glo[15]) env_mode_n = RELEASE;
                end
            end
            default: begin
                lv = lv + 32'(level_step(32'(VY.rel_glo[15:8] ^ 8'h80), sample_counter));
                if (lv > 32'sh3fff) lv = 32'sh3fff;
                env_lvl_n = 16'(lv);
            end
        endcase
    end

    // the filter stage being run: its mode and state
    logic [3:0] fmode;
    logic       fiir;                // IIR forms (bit 13), else Chamberlin
    logic [31:0] fx1, fx2, fyy0, fyy1, fl, fb_, fp1, fp2;
    logic signed [41:0] fp2B;
    always_comb begin
        if (!stg) begin
            fmode = VY.f1a[15:12]; fiir = VY.f1a[13];
            fx1 = VY.f1_x1; fx2 = VY.f1_x2; fyy0 = VY.f1_y0; fyy1 = VY.f1_y1;
            fb_ = VY.f1_b; fl = VY.f1_l; fp1 = VY.p1_1; fp2 = p2a; fp2B = p2B1;
        end else begin
            fmode = VY.f2a[15:12]; fiir = VY.f2a[13];
            fx1 = VY.f2_x1; fx2 = VY.f2_x2; fyy0 = VY.f2_y0; fyy1 = VY.f2_y1;
            fb_ = VY.f2_b; fl = VY.f2_l; fp1 = VY.p1_2; fp2 = p2b; fp2B = p2B2;
        end
    end
    // the stage's input u (raw sample for filter 1, filter 1's output for filter 2) and its scale
    logic signed [31:0] fu, fus;
    assign fu = stg ? y0_1 : 32'(s1);
    assign fus = stg ? fu : (fu <<< 6);
    // p1 < 2^17 and p2 <= 0x100 (filter_p1, the 0x04 write), so the products are narrower than
    // the reference's s64 arithmetic but the same values
    function automatic logic signed [49:0] mul_p1(input logic [31:0] p1, input logic signed [31:0] x);
        return 50'($signed({1'b0, p1[16:0]})) * 50'(x);
    endfunction
    function automatic logic signed [41:0] mul_p2(input logic [31:0] p2, input logic signed [31:0] x);
        return 42'($signed({1'b0, p2[8:0]})) * 42'(x);
    endfunction

    // one mixer entry, per output: mode and the two attenuations
    function automatic logic [20:0] mix_dec(input logic [15:0] m [6], input logic [3:0] o);
        logic [2:0] mode;
        logic [7:0] sl;
        mode = {m[3][o], m[4][o], m[5][o]};
        case (mode[1:0])
            2'd0: sl = m[1][15:8];
            2'd1: sl = m[1][7:0];
            2'd2: sl = m[2][15:8];
            default: sl = m[2][7:0];
        endcase
        return {mode, {1'b0, m[0][15:8]} + {1'b0, sl}, {1'b0, m[0][7:0]} + {1'b0, sl}};
    endfunction

    // the multipliers of Y: p1 (filter stages), p2 (C_F0: an IIR form's p2 * d); of Z: the IIR
    // pair's three (C_I1, then C_I2). X has its own two p2 * B (C_B)
    logic signed [31:0] f_h, f_x, f_b;
    logic signed [49:0] m1_p;
    logic signed [41:0] m2a_p;
    logic signed [63:0] iir_sum;
    always_comb begin
        f_h = fus - $signed(fl) - 32'(fp2B >>> 7);
        case (fmode)
            4'h2, 4'h3: f_x = fus - $signed(fyy0);
            4'he, 4'hf: f_x = ($signed(fx1) <<< 6) - $signed(fyy0);
            default:    f_x = 0 - $signed(fyy0);
        endcase
        f_b = $signed(fb_) + 32'(fPh >>> 16);
        m1_p = mul_p1(fp1, yst == Y_F1 ? f_b : fiir ? f_x : f_h);
        m2a_p = mul_p2(fp2, $signed(fyy1) - $signed(fyy0));
        if (zst == Z_I1)
            iir_sum = 64'($signed(VZ.ia00)) * 64'($signed(s2[24:0])) + 64'($signed(VZ.ia01)) * 64'($signed(VZ.hx0[24:0]))
                    + 64'($signed(VZ.ib0)) * 64'($signed(VZ.hy0[24:0]));
        else
            iir_sum = 64'($signed(VZ.ia10)) * 64'($signed(ya[24:0])) + 64'($signed(VZ.ia11)) * 64'($signed(VZ.hx1[24:0]))
                    + 64'($signed(VZ.ib1)) * 64'($signed(VZ.hy1[24:0]));
    end

    // ---------------------------------------------------------------- all stages
    always_ff @(posedge clk) begin
        logic fq_push, fq_pop, dq_pop, rq_push, rq_pop, mq_push, mq_pop, issue;
        strm_t       fq_d;
        fres_t       rq_d;
        logic [6:0]  mq_di;
        logic [31:0] mq_dv;
        fq_push = 0; fq_pop = 0; dq_pop = 0; rq_push = 0; rq_pop = 0; mq_push = 0; mq_pop = 0; issue = 0;
        fq_d = '0; rq_d = '0; mq_di = 0; mq_dv = 0;

        cmd_ready <= 0;
        smp_valid <= 0;
        vo_valid <= 0;
        vwe <= 0;
        mwe <= 0;
        mclr <= 0;
        wv_req <= 0;
        go <= 0;
        meg_run <= 0;
        ra_valid <= 0;
        if (vage == 0) vage <= 1;

        // wave words come back in order
        if (wv_ack) begin dq[dq_w] <= wv_data; dq_w <= dq_w + 1; end

        if (rst) begin
            st <= E_INIT;
            icnt <= 0;
            cc <= 0;
            megbusy <= 0;
            smp_pend <= 0;
            sample_counter <= 0;
            seed <= RAND_SEED;
            keyon_mask <= 0;
            internal_adr <= 0;
            bk_sample_counter <= 0;
            bk_seed <= RAND_SEED;
            bk_keyon_mask <= 0;
            bk_internal_adr <= 0;
            for (int i = 0; i < 10; i++) melo_old[i] <= 0;
            dac_out1[0] <= 0; dac_out1[1] <= 0;
            for (int i = 0; i < 32; i++) mix_out1[i] <= 0;
            smp_chip <= 0;
            f1st <= F1_IDLE; f2st <= F2_A; mst <= M_IDLE; pst <= P_IDLE;
            xst <= X_IDLE; yst <= Y_IDLE; zst <= Z_IDLE; x_full <= 0; y_full <= 0;
            fq_w <= 0; fq_r <= 0; fq_n <= 0;
            dq_w <= 0; dq_r <= 0; dcnt <= 0; dq_n <= 0; cdone <= 0; m2v <= 0;
            rq_w <= 0; rq_r <= 0; rq_n <= 0;
            mq_w <= 0; mq_r <= 0; mq_n <= 0;
            for (int i = 0; i < 16; i++) meli[i] <= 0;
            ra_valid <= 0;
            dac_out[0] <= 0; dac_out[1] <= 0;
            for (int i = 0; i < 32; i++) begin acc[i] <= 0; mix_out[i] <= 0; end
        end else begin
            // ============================================== control and commands
            case (st)
                // power-on: every voice and mixer entry as the reference's reset()
                E_INIT: begin
                    voice_t z;
                    z = '0;
                    z.env_level = 16'h3fff;
                    z.env_mode = RELEASE;
                    vwa <= icnt[5:0]; vwd <= z; vwe <= 1;
                    mwa <= icnt[6:0]; mclr <= 1;
                    cc <= PAIR && icnt[7];
                    icnt <= icnt + 1;
                    if (icnt == 8'(128 * NCHIP - 1)) st <= E_INI2;
                end
                E_INI2: begin cc <= 0; st <= E_IDLE; end   // after the last clear (in chip cc)
                E_IDLE: if (cmd_valid) begin
                    logic x, y;
                    logic [31:0] scx, scm, scs;
                    x = PAIR && cmd_chip;
                    scm = (PAIR && cc) ? bk_sample_counter : sample_counter;
                    scs = cc ? sample_counter : bk_sample_counter;
                    scx = x ? scs : scm;
                    y = PAIR && scm > scs;           // the next sample is the master's unless it is ahead
                    // a chip's sample may start while its MEG still runs the sample before: X waits
                    // for the MEG before it draws from the seed, the mixer before it takes the MEG's
                    // returns (and so the sample's end, which replaces the MEG's sends)
                    if (cmd_n > scx) begin
                        if (y != cc) st <= E_SWAP;
                        else begin
                            go <= 1; cdone <= 0; xi <= 0; st <= E_RUN;
                            // the MELI inputs of this sample (NCHIP = 2; else written by commands)
                            if (PAIR) for (int i = 0; i < 16; i++)
                                if (!cc) meli[i] <= i < 14 ? melo_clamp(mix_out1[i]) : 32'd0;
                                else meli[i] <= (i <= 5 || i == 8 || i == 9) ? melo_clamp(melo_old[i]) : 32'd0;
                        end
                    end else if (!megbusy[x] || !(is_meg_reg(cmd_addr) || (cmd_kind == CMD_WRITE && cmd_addr == 12'h20e))) begin
                        // only the MEG's registers and keyon (the seed) wait for the chip's MEG
                        if (x != cc) st <= E_SWAP;
                        else st <= E_CMD;
                    end
                end
                // NCHIP = 2: the other chip becomes the active one
                E_SWAP: begin
                    cc <= !cc;
                    sample_counter <= bk_sample_counter; bk_sample_counter <= sample_counter;
                    seed <= bk_seed; bk_seed <= seed;
                    keyon_mask <= bk_keyon_mask; bk_keyon_mask <= keyon_mask;
                    internal_adr <= bk_internal_adr; bk_internal_adr <= internal_adr;
                    st <= E_IDLE;
                end
                E_CMD: begin
                    case (cmd_kind)
                        CMD_GEN: begin cmd_ready <= 1; st <= E_IDLE; end
                        CMD_MELI: begin meli[cmd_addr[3:0]] <= cmd_data; cmd_ready <= 1; st <= E_IDLE; end
                        CMD_WRITE: begin
                            if (is_meg_reg(cmd_addr)) begin ra_valid <= 1; st <= E_MRA; end
                            else if (is_chan_slot(cmd_addr[5:0])) begin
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
                                if (cmd_addr == 12'h20e) begin cch <= 0; st <= E_KON0; end
                                else begin cmd_ready <= 1; st <= E_IDLE; end
                            end
                        end
                        default: begin   // CMD_READ
                            if (is_meg_reg(cmd_addr)) begin ra_valid <= 1; st <= E_MRA; end
                            else if (is_chan_slot(cmd_addr[5:0])) begin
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

                // keyon: every channel of the mask, in order
                E_KON0: begin
                    if (keyon_mask[cch]) begin vra <= cch; st <= E_KON1; end
                    else if (cch == 6'd63) begin keyon_mask <= 0; cmd_ready <= 1; st <= E_IDLE; end
                    else cch <= cch + 1;
                end
                E_KON1: st <= E_KON2;
                E_KON2: begin
                    logic [31:0] sd;
                    vwd <= keyon_voice(vrd, seed, sd);
                    seed <= sd;
                    vwa <= cch; vwe <= 1;
                    st <= E_KON3;
                end
                E_KON3: begin
                    if (cch == 6'd63) begin keyon_mask <= 0; cmd_ready <= 1; st <= E_IDLE; end
                    else begin cch <= cch + 1; st <= E_KON0; end
                end

                // one sample: the stages run until the last mixer input is in
                E_RUN: if (cdone && xi == 6'd32 && mst == M_IDLE && mq_n == 0 && !m2v) st <= E_MEND;
                E_MEND: begin
                    for (int i = 0; i < 32; i++) acc[i] <= 0;
                    if (!cc) begin
                        for (int i = 0; i < 10; i++) melo_old[i] <= mix_out[i];
                        for (int i = 0; i < 32; i++) mix_out[i] <= acc[i];
                        dac_out[0] <= adc(mdac0[0]); dac_out[1] <= adc(mdac0[1]);
                    end else begin
                        for (int i = 0; i < 32; i++) mix_out1[i] <= acc[i];
                        dac_out1[0] <= adc(mdac1[0]); dac_out1[1] <= adc(mdac1[1]);
                    end
                    sample_counter <= sample_counter + 1;
                    st <= E_MEG0;
                end
                // the MEG program, on the sends in mix_out[16:31] and the new sample counter; with
                // NCHIP = 2 it runs while the datapath goes on with the other chip
                E_MEG0: begin
                    meg_run <= 1;
                    if (PAIR) begin megbusy[cc] <= 1; st <= E_IDLE; end
                    else st <= E_MEG1;
                end
                E_MEG1: if (meg_done0) begin seed <= meg_seed0; smp_valid <= 1; st <= E_IDLE; end
                // a MEG register
                E_MRA: if (ra_done) begin
                    if (cmd_kind == CMD_READ) rd_data <= ra_rdata;
                    cmd_ready <= 1;
                    st <= E_IDLE;
                end
                default: st <= E_IDLE;
            endcase

            // ============================================== F1: request the wave words
            case (f1st)
                F1_IDLE: if (go) begin f1ch <= 0; sra1 <= 0; f1st <= F1_W; end
                F1_W: f1st <= F1_D;          // srd1 = sram[f1ch] next clock
                F1_D: if (fq_n != 3'd4) begin
                    logic [31:0] n, start;
                    logic signed [31:0] sp;
                    logic [9:0] span;
                    n = 0; start = 0;
                    sp = spos_of(srd1.pos, srd1.rev);
                    span = pcm_span(srd1.address[31:30], sp);
                    if (srd1.inact || srd1.done) n = 0;
                    else if (srd1.address[31:30] == 2'd3) begin
                        if (!srd1.rev) begin
                            // bytes dpcm_pos .. pos+3 decoded; a word first, then one after each byte at x3
                            start = {7'd0, srd1.address[24:0]} + 32'($signed(srd1.dpcm_pos) >>> 2);
                            n = 32'd1 + 32'(($signed(srd1.pos) + 32'sd4) >>> 2) - 32'($signed(srd1.dpcm_pos) >>> 2);
                        end
                    end else begin
                        start = pcm_base(srd1.address, sp) + 32'(span[5:3]);
                        n = 32'(span[2:0]) - 32'(span[5:3]) + 1;
                    end
                    fq_push = 1; fq_d = srd1;
                    sra1 <= f1ch + 1;
                    if (n == 0) begin
                        if (f1ch == 6'd63) f1st <= F1_IDLE;
                        else begin f1ch <= f1ch + 1; f1st <= F1_W; end
                    end else begin
                        faddr <= start; fleft <= n;
                        f1st <= F1_ISS;
                    end
                end
                F1_ISS: if (dcnt < dcnt_t'(DQD)) begin
                    issue = 1;
                    wv_req <= 1; wv_addr <= faddr;
                    faddr <= faddr + 1;
                    fleft <= fleft - 1;
                    if (fleft == 1) begin
                        if (f1ch == 6'd63) f1st <= F1_IDLE;
                        else begin f1ch <= f1ch + 1; f1st <= F1_D; end
                    end
                end
                default: f1st <= F1_IDLE;
            endcase

            // ============================================== F2: the four samples of each voice
            case (f2st)
                F2_A: if (fq_n != 0) begin
                    strm_t h;
                    logic signed [31:0] sp;
                    logic [9:0] span;
                    h = fq[fq_r];
                    sp = spos_of(h.pos, h.rev);
                    span = pcm_span(h.address[31:30], sp);
                    fs <= h;
                    if (h.inact || h.done || (h.address[31:30] == 2'd3 && h.rev)) begin
                        if (rq_n != 2'd2) begin
                            fq_pop = 1;
                            rq_push = 1;
                            rq_d.upd = 0;
                            rq_d.sv0 = h.ds0; rq_d.sv1 = h.ds1; rq_d.sv2 = h.ds2; rq_d.sv3 = h.ds3;
                        end
                    end else if (h.address[31:30] == 2'd3) begin
                        fq_pop = 1;
                        dspos <= $signed(h.dpcm_pos);
                        d0 <= h.ds0; d1 <= h.ds1; d2 <= h.ds2; d3 <= h.ds3;
                        acc_r <= 32'($signed(h.ds3)) >>> h.address[29:27];
                        dl <= h.dpcm_delta;
                        f2st <= F2_DW;
                    end else begin
                        fq_pop = 1;
                        fk <= span[5:3]; fhi <= span[2:0];
                        f2st <= F2_P;
                    end
                end
                F2_P: if (dq_n != 0) begin
                    L[fk] <= dq[dq_r]; dq_pop = 1;
                    if (fk == fhi) f2st <= F2_X;
                    else fk <= fk + 1;
                end
                F2_X: if (rq_n != 2'd2) begin
                    logic [15:0] v [4];
                    logic [7:0] by [8];
                    logic signed [31:0] sp;
                    sp = spos_of(fs.pos, fs.rev);
                    for (int i = 0; i < 4; i++) begin by[i] = L[0][8*i +: 8]; by[4 + i] = L[1][8*i +: 8]; end
                    case (fs.address[31:30])
                        2'd0: if (!sp[0]) begin v[0] = L[0][15:0]; v[1] = L[0][31:16]; v[2] = L[1][15:0]; v[3] = L[1][31:16]; end
                              else begin v[0] = L[0][31:16]; v[1] = L[1][15:0]; v[2] = L[1][31:16]; v[3] = L[2][15:0]; end
                        2'd1: case (sp[2:0])
                            3'd0: begin v[0] = {L[0][11:0], 4'd0}; v[1] = {L[0][23:12], 4'd0}; v[2] = {L[1][3:0], L[0][31:24], 4'd0}; v[3] = {L[1][15:4], 4'd0}; end
                            3'd1: begin v[0] = {L[0][23:12], 4'd0}; v[1] = {L[1][3:0], L[0][31:24], 4'd0}; v[2] = {L[1][15:4], 4'd0}; v[3] = {L[1][27:16], 4'd0}; end
                            3'd2: begin v[0] = {L[1][3:0], L[0][31:24], 4'd0}; v[1] = {L[1][15:4], 4'd0}; v[2] = {L[1][27:16], 4'd0}; v[3] = {L[2][7:0], L[1][31:28], 4'd0}; end
                            3'd3: begin v[0] = {L[1][15:4], 4'd0}; v[1] = {L[1][27:16], 4'd0}; v[2] = {L[2][7:0], L[1][31:28], 4'd0}; v[3] = {L[2][19:8], 4'd0}; end
                            3'd4: begin v[0] = {L[1][27:16], 4'd0}; v[1] = {L[2][7:0], L[1][31:28], 4'd0}; v[2] = {L[2][19:8], 4'd0}; v[3] = {L[2][31:20], 4'd0}; end
                            3'd5: begin v[0] = {L[2][7:0], L[1][31:28], 4'd0}; v[1] = {L[2][19:8], 4'd0}; v[2] = {L[2][31:20], 4'd0}; v[3] = {L[3][11:0], 4'd0}; end
                            3'd6: begin v[0] = {L[2][19:8], 4'd0}; v[1] = {L[2][31:20], 4'd0}; v[2] = {L[3][11:0], 4'd0}; v[3] = {L[3][23:12], 4'd0}; end
                            default: begin v[0] = {L[2][31:20], 4'd0}; v[1] = {L[3][11:0], 4'd0}; v[2] = {L[3][23:12], 4'd0}; v[3] = {L[4][3:0], L[3][31:24], 4'd0}; end
                        endcase
                        default: for (int i = 0; i < 4; i++) v[i] = {by[sp[1:0] + 3'(i)], 8'd0};
                    endcase
                    rq_push = 1;
                    rq_d.upd = 0;
                    rq_d.sv0 = scl($signed(v[0]), fs.address[29:27]);
                    rq_d.sv1 = scl($signed(v[1]), fs.address[29:27]);
                    rq_d.sv2 = scl($signed(v[2]), fs.address[29:27]);
                    rq_d.sv3 = scl($signed(v[3]), fs.address[29:27]);
                    f2st <= F2_A;
                end
                // compressed: decode bytes up to pos+4, one a clock
                F2_DW: if (dq_n != 0) begin
                    dcv <= dq[dq_r]; dq_pop = 1;
                    f2st <= F2_E;
                end
                F2_E: begin                      // the expansion of the byte at dspos
                    ex_r <= DPCM_EXPAND[dcv[8*dspos[1:0] +: 8]];
                    f2st <= F2_D;
                end
                F2_D: begin
                    if (dspos == $signed(fs.pos) + 32'sd4) begin
                        if (rq_n != 2'd2) begin
                            rq_push = 1;
                            rq_d.upd = 1;
                            rq_d.sv0 = d0; rq_d.sv1 = d1; rq_d.sv2 = d2; rq_d.sv3 = d3;
                            rq_d.ds0 = d0; rq_d.ds1 = d1; rq_d.ds2 = d2; rq_d.ds3 = d3;
                            rq_d.delta = dl; rq_d.dpos = dspos;
                            f2st <= F2_A;
                        end
                    end else begin
                        // (accv + d) << sc clamped to [-0x8000, 0x8000 - (1 << sc)] and shifted back is
                        // accv + d clamped to [-(0x8000 >> sc), 0x7fff >> sc]; the sample is that << sc
                        logic [1:0] mode;
                        logic [2:0] sc;
                        logic signed [31:0] rem, d, u, smp, y, dn;
                        logic [1:0] nb;
                        mode = fs.address[26:25];
                        sc = fs.address[29:27];
                        rem = -$signed({29'd0, dl[2:0]});
                        d = ($signed(dl) >>> 8) + 32'(ex_r);
                        nb = dspos[1:0] + 2'd1;
                        ex_r <= DPCM_EXPAND[dcv[8*nb +: 8]];   // the next byte of this word
                        u = acc_r + d;
                        if (u < -(32'sh8000 >>> sc)) u = -(32'sh8000 >>> sc);
                        else if (u > (32'sh7fff >>> sc)) u = 32'sh7fff >>> sc;
                        d = u - acc_r;
                        smp = u <<< sc;
                        case (mode)
                            2'd0: begin y = (d <<< 3) - d + rem; dn = ((y >>> 3) <<< 8) + ((y[2:0] != 0) ? 32'(4'd8 - {1'b0, y[2:0]}) : 0); end
                            2'd1: begin y = (d <<< 1) + d + rem; dn = ((y >>> 2) <<< 8) + ((y[1:0] != 0) ? 32'(3'd4 - {1'b0, y[1:0]}) : 0); end
                            2'd2: begin y = d + rem;     dn = ((y >>> 1) <<< 8) + (y[0] ? 32'd1 : 0); end
                            default: begin y = 0; dn = 0; end
                        endcase
                        acc_r <= u;
                        d0 <= d1; d1 <= d2; d2 <= d3; d3 <= 16'(smp);
                        dl <= dn;
                        dspos <= dspos + 1;
                        if (dspos[1:0] == 2'd3) f2st <= F2_DW;
                    end
                end
                default: f2st <= F2_A;
            endcase

            // ============================================== C: X, Y, Z (one voice each)
            begin : cstages
                logic y_take, z_take, x_set, y_set;
                z_take = zst == Z_IDLE && y_full;
                y_take = yst == Y_IDLE && x_full && (!y_full || z_take);
                x_set = 0; y_set = 0;

                // ---------------------------------------- X: load, then interpolation etc. (C_A, C_B)
                case (xst)
                    X_IDLE: if (go) begin
                        xch <= 0; vra <= 0; vage <= 0;
                        pst <= P_W;
                        xst <= X_A;
                    end
                    X_A: if (pst == P_RDY && rq_n != 0 && (!x_full || y_take)) begin
                        rq_pop = 1;
                        if (xch != 6'd63) begin vra <= xch + 1; vage <= 0; pst <= P_W; end
                        else pst <= P_IDLE;
                        if (psil) begin
                            // silent: the pitch EG only, output 0 (through Y and Z as it is)
                            VX <= Pv; xsil <= 1; x_set = 1; xcho <= xch;
                            if (xch == 6'd63) xst <= X_IDLE;
                            else xch <= xch + 1;
                        end else begin
                            voice_t m;
                            m = Pv;
                            if (rqh.upd) begin
                                m.ds0 = rqh.ds0; m.ds1 = rqh.ds1; m.ds2 = rqh.ds2; m.ds3 = rqh.ds3;
                                m.dpcm_delta = rqh.delta; m.dpcm_pos = rqh.dpos;
                            end
                            VX <= m;
                            xsil <= 0;
                            lfo_p <= lfo_p_r;
                            lfo_a_x <= lfo_a_r;
                            pbase <= pbase_r;
                            pe <= pe_r;
                            t0n <= t0n_r; t1n <= t1n_r; t1i <= t1i_r; t0i <= t0i_r;
                            sv[0] <= $signed(rqh.sv0); sv[1] <= $signed(rqh.sv1);
                            sv[2] <= $signed(rqh.sv2); sv[3] <= $signed(rqh.sv3);
                            xst <= X_B;
                        end
                    end
                    // interpolation and pitch step; filter glides; p2 * B of both stages; LFO
                    X_B: if (!(megbusy[cc] && VX.lfo_tsp[15:14] == 2'd3
                                   && (((VX.lfo_counter ^ (VX.lfo_counter + {12'd0, VX.lfo_tsp[13:8]})) & 18'h3fe00) != 0
                                       || ((VX.lfo_counter + {12'd0, VX.lfo_tsp[13:8]}) & 18'h3fc0) == 18'h2000))) begin
                        logic signed [31:0] racc, r, pd, ps;
                        logic signed [15:0] res, a0, a1, a2, a3;
                        logic [31:0] tgt, cur, rr;
                        logic signed [31:0] t2, c2, r2;
                        logic [6:0] code;
                        logic [31:0] pa, pb;
                        logic [17:0] pc, nc;
                        if (VX.done) s1x <= $signed(VX.last_smp);
                        else begin
                            // -T0[~i]*v0 + T1[~i]*v1 + T1[i]*v2 - T0[i]*v3 (v0 = 0 on the first sample;
                            // backwards non-compressed samples reversed)
                            a0 = (rev && fmt != 2'd3) ? sv[3] : sv[0];
                            a1 = (rev && fmt != 2'd3) ? sv[2] : sv[1];
                            a2 = (rev && fmt != 2'd3) ? sv[1] : sv[2];
                            a3 = (rev && fmt != 2'd3) ? sv[0] : sv[3];
                            if (VX.first_smp) a0 = 0;
                            racc = 32'($signed({1'b0, t1n})) * 32'(a1) + 32'($signed({1'b0, t1i})) * 32'(a2)
                                 - 32'($signed({1'b0, t0n})) * 32'(a0) - 32'($signed({1'b0, t0i})) * 32'(a3);
                            r = racc >>> 10;
                            res = r < -32'sh8000 ? -16'sh8000 : r > 32'sh7fff ? 16'sh7fff : 16'(r);
                            s1x <= res;
                            pd = $signed(VX.pos_dec) + $signed(pstep);
                            ps = $signed(VX.pos);
                            if (pd >= 32'sh8000) begin
                                VX.first_smp <= 0;
                                ps = ps + (pd >>> 15);
                                if (!VX.ft_active && ps >= 0) VX.ft_active <= 1;
                                pd = pd & 32'h7fff;
                                if (ps >= $signed(loop_size)) begin
                                    if (!(VX.loop[31] || VX.start[30])) begin
                                        ps = ps - $signed(loop_size);
                                        pd = pd + ((VX.start >>> 15) & 32'h7e00);
                                        if (pd >= 32'sh8000) ps = ps + 1;
                                        pd = pd & 32'h7fff;
                                        VX.dpcm_pos <= VX.dpcm_pos - loop_size;
                                    end else begin
                                        VX.done <= 1;
                                        VX.last_smp <= res;
                                        VX.rel_glo <= VX.rel_glo | 16'hff00;
                                        VX.env_mode <= RELEASE;
                                    end
                                end
                            end
                            VX.pos <= ps;
                            VX.pos_dec <= pd;
                        end
                        // filter 1 glide
                        tgt = {5'd0, VX.f1a[10:0], 16'd0};
                        cur = VX.fcur;
                        if (cur != tgt) begin
                            code = VX.lvl1[14:8];
                            rr = (32'd8 + {29'd0, code[2:0]}) << (5'(code[6:3]) + 5'd2);
                            if (cur < tgt) cur = (tgt - cur <= rr) ? tgt : cur + rr;
                            else cur = (cur - tgt <= rr) ? tgt : cur - rr;
                            VX.fcur <= cur;
                            VX.p1_1 <= filter_p1(cur >> 16);
                        end
                        // filter 2 glide
                        t2 = filter_2_target(VX.f2a);
                        c2 = $signed(VX.fcur2);
                        if (c2 != t2) begin
                            code = VX.lvl2[14:8];
                            r2 = $signed((32'd8 + {29'd0, code[2:0]}) << (5'(code[6:3]) + 5'd2)) * 3 / 2;
                            if (c2 < t2) c2 = (t2 - c2 <= r2) ? t2 : c2 + r2;
                            else c2 = (c2 - t2 <= r2) ? t2 : c2 - r2;
                            VX.fcur2 <= c2;
                            VX.p1_2 <= filter_p1(c2 < 0 ? 32'd0 : 32'(c2 >>> 16));
                        end
                        f2onx <= ({1'b0, VX.f2a[14:11], 11'd0} | (c2 < 0 ? 16'd0 : 16'(c2 >>> 16))) != 0;
                        pa = VX.f1a[12] ? 32'(VX.p2) : 32'h80;
                        pb = VX.f2a[12] ? 32'(VX.p2) : 32'h80;
                        p2ax <= pa; p2bx <= pb;
                        p2B1x <= mul_p2(pa, $signed(VX.f1_b));
                        p2B2x <= mul_p2(pb, $signed(VX.f2_b));
                        // LFO
                        pc = VX.lfo_counter;
                        nc = pc + {12'd0, VX.lfo_tsp[13:8]};
                        if ((nc & 18'h3fc0) == 18'h2000) nc = nc + 18'h40;
                        VX.lfo_counter <= nc;
                        case (VX.lfo_tsp[15:14])
                            2'd0: VX.lfo_state <= nc[17:6];
                            2'd1: VX.lfo_state <= tri_state(nc);
                            2'd2: VX.lfo_state <= nc[17] ? 12'hfff : 12'h000;
                            default: if (((pc ^ nc) & 18'h3fe00) != 0) begin
                                VX.lfo_state <= 12'(rand_val(rand_next(seed)));
                                seed <= rand_next(seed);
                            end
                        endcase
                        xf1on <= (VX.f1a & 16'h7fff) != 0;
                        x_set = 1; xcho <= xch;
                        if (xch == 6'd63) xst <= X_IDLE;
                        else begin xch <= xch + 1; xst <= X_A; end
                    end
                    default: xst <= X_IDLE;
                endcase

                // ---------------------------------------- Y: the filter stages and the envelope
                case (yst)
                    Y_IDLE: if (y_take) begin
                        VY <= VX; ych <= xcho;
                        ysil <= xsil;
                        s1 <= s1x; p2a <= p2ax; p2b <= p2bx; p2B1 <= p2B1x; p2B2 <= p2B2x; f2on <= f2onx;
                        lfo_a_y <= lfo_a_x;
                        stg <= 0;
                        fy0 <= 0;
                        if (xsil) y_set = 1;
                        else if (xf1on) yst <= Y_F0;
                        else yst <= Y_Q;
                    end
                    Y_Q: begin                       // filter 1 off: fv1 only
                        fv1 <= fvol(VY.lvl1[7:0], 32'(s1) <<< 6);
                        yst <= Y_R;
                    end
                    // one filter stage: Chamberlin (three products, two after p2 * B) or an IIR form
                    Y_F0: begin
                        if (!stg) fv1 <= fvol(VY.lvl1[7:0], 32'(s1) <<< 6);
                        fPh <= m1_p;
                        if (!fiir) begin
                            fH <= f_h;
                            yst <= Y_F1;
                        end else begin
                            fPq <= m2a_p;
                            yst <= Y_F2;
                        end
                    end
                    Y_F1: begin                      // Chamberlin: B' and p1 * B'
                        fB <= f_b;
                        fPh <= m1_p;
                        yst <= Y_F2;
                    end
                    Y_F2: begin
                        logic signed [31:0] y, nl, nn, base;
                        if (!fiir) begin
                            nn = fH + $signed(fl);
                            nl = $signed(fl) + 32'(fPh >>> 16);
                            case (stg ? VY.f2a[15:14] : VY.f1a[15:14])
                                2'd0: y = nl;
                                2'd1: y = fB;
                                2'd2: y = fH;
                                default: y = nn;
                            endcase
                            if (!stg) begin VY.f1_h <= fH; VY.f1_b <= fB; VY.f1_n <= nn; VY.f1_l <= nl; end
                            else begin VY.f2_h <= fH; VY.f2_b <= fB; VY.f2_n <= nn; VY.f2_l <= nl; end
                        end else begin
                            case (fmode)
                                4'h2:  base = $signed(fyy0);
                                4'h3:  base = 2 * $signed(fyy0) - $signed(fyy1);
                                4'h6:  base = ((fu - $signed(fx1)) <<< (stg ? 0 : 6)) + $signed(fyy0);
                                4'h7:  base = ((fu - $signed(fx1)) <<< (stg ? 0 : 6)) + 2 * $signed(fyy0) - $signed(fyy1);
                                4'ha, 4'he: base = ((fu - 2 * $signed(fx1) + $signed(fx2)) <<< (stg ? 0 : 6)) + $signed(fyy0);
                                default: base = ((fu - 2 * $signed(fx1) + $signed(fx2)) <<< (stg ? 0 : 6)) + 2 * $signed(fyy0) - $signed(fyy1);
                            endcase
                            y = base + 32'(fPh >>> 16) + (fmode[0] ? 32'(fPq >>> 7) : 32'd0);
                            if (!stg) begin VY.f1_x2 <= fx1; VY.f1_x1 <= fu; VY.f1_y1 <= fyy0; VY.f1_y0 <= y; end
                            else begin VY.f2_x2 <= fx1; VY.f2_x1 <= fu; VY.f2_y1 <= fyy0; VY.f2_y0 <= y; end
                        end
                        fy0 <= y;
                        if (!stg && f2on) begin
                            y0_1 <= y;
                            stg <= 1;
                            yst <= Y_F0;
                        end else yst <= Y_R;
                    end
                    // filter result; the envelope step (after the pitch step, which may start the release)
                    Y_R: if (!y_full || z_take) begin
                        logic signed [31:0] r;
                        eresy <= env_res;
                        VY.env_level <= env_lvl_n;
                        VY.env_mode <= env_mode_n;
                        r = fv1 + $signed(fvol(VY.lvl2[7:0], fy0));
                        if (r < -32'sh400000) r = -32'sh400000;
                        else if (r > 32'sh3fffff) r = 32'sh3fffff;
                        s2y <= r;
                        y_set = 1;
                        yst <= Y_IDLE;
                    end
                    default: yst <= Y_IDLE;
                endcase

                // ---------------------------------------- Z: IIR pair, volume, write back
                case (zst)
                    Z_IDLE: if (z_take) begin
                        if (ysil) begin
                            vwa <= ych; vwd <= VY; vwe <= 1;
                            vo_valid <= 1; vo_chan <= ych; vo_data <= 0;
                            if (ych == 6'd63) cdone <= 1;
                        end else begin
                            VZ <= VY; zch <= ych;
                            s2 <= s2y; eres <= eresy; lfo_a <= lfo_a_y;
                            zst <= Z_I1;
                        end
                    end
                    // IIR pair: three products, then three (s2 and the states are clamped to 24 bits)
                    Z_I1: begin
                        logic signed [63:0] a;
                        a = iir_sum;
                        a = a >>> 13;
                        ya <= a < -64'sh800000 ? -32'sh800000 : a > 64'sh7fffff ? 32'sh7fffff : 32'(a);
                        zst <= Z_I2;
                    end
                    Z_I2: begin
                        logic signed [63:0] a;
                        logic signed [31:0] c;
                        a = iir_sum;
                        a = a >>> 13;
                        c = a < -64'sh800000 ? -32'sh800000 : a > 64'sh7fffff ? 32'sh7fffff : 32'(a);
                        s3 <= c;
                        VZ.hx0 <= s2; VZ.hy0 <= ya; VZ.hx1 <= ya; VZ.hy1 <= c;
                        zst <= Z_V;
                    end
                    // volume, write back, to the mixer
                    Z_V: if (mq_n != 3'd4) begin
                        logic [31:0] lv, mul;
                        logic signed [63:0] p;
                        logic signed [31:0] s4;
                        lv = 32'(eres) + lfo_a;
                        if (lv >= 32'h3fff) s4 = 0;
                        else begin
                            mul = (32'h4000000 - ({22'd0, lv[9:0]} << 15)) >> lv[13:10];
                            p = 64'($signed(s3[24:0])) * 64'($signed({1'b0, mul[26:0]}));
                            s4 = 32'(p >>> 26);
                        end
                        vwa <= zch; vwd <= VZ; vwe <= 1;
                        vo_valid <= 1; vo_chan <= zch; vo_data <= s4;
                        if (s4 != 0) begin mq_push = 1; mq_di = {1'b0, zch}; mq_dv = s4; end
                        if (zch == 6'd63) cdone <= 1;
                        zst <= Z_IDLE;
                    end
                    default: zst <= Z_IDLE;
                endcase

                x_full <= (x_full && !y_take) || x_set;
                y_full <= (y_full && !z_take) || y_set;
            end

            // ============================================== P: prepare the next voice for C
            case (pst)
                P_W: if (vage) begin
                    Pv <= peg_step(vrd, sample_counter);
                    lfo_p_r <= lfo_p_n;
                    lfo_a_r <= lfo_a_n;
                    psil <= vrd.env_level == 16'h3fff && vrd.env_mode == RELEASE;
                    pst <= (vrd.env_level == 16'h3fff && vrd.env_mode == RELEASE) ? P_RDY : P_1;
                end
                P_1: begin
                    sp_r <= sp_n;
                    t0n_r <= INTERP_T0[~Pv.pos_dec[14:4]]; t1n_r <= INTERP_T1[~Pv.pos_dec[14:4]];
                    t1i_r <= INTERP_T1[Pv.pos_dec[14:4]];  t0i_r <= INTERP_T0[Pv.pos_dec[14:4]];
                    pst <= P_2;
                end
                P_2: begin
                    pbase_r <= PITCH_BASE[sp_r[9:0]];
                    pe_r <= sp_r[13:10] + 4'd8;
                    pst <= P_RDY;
                end
                default: ;
            endcase

            // ============================================== M2: add the terms of the last group
            m2v <= 0;
            if (m2v)
                for (int j = 0; j < 4; j++) begin
                    if (enL[j]) acc[2*{m2g, 2'(j)}] <= acc[2*{m2g, 2'(j)}] + tL[j];
                    if (enR[j]) acc[2*{m2g, 2'(j)}+1] <= acc[2*{m2g, 2'(j)}+1] + tR[j];
                end

            // ============================================== M: mixer, 4 outputs (8 sums) a clock
            case (mst)
                M_IDLE: if (mq_n != 0) begin
                    mra <= mq_i[mq_r]; min_val <= mq_v[mq_r]; mq_pop = 1;
                    mst <= M_W;
                end else if (st == E_RUN && !go && xi != 6'd32 && !megbusy[cc]) begin
                    mra <= 7'h40 + 7'(xi); min_val <= xi < 6'd16 ? megm[xi[3:0]] : meli[xi[3:0]];
                    xi <= xi + 1;
                    mst <= M_W;
                end
                M_W: mst <= M_D;                 // mrd valid next clock
                M_D: begin
                    for (int o = 0; o < 16; o++) {dmode[o], daL[o], daR[o]} <= mix_dec(mrd, 4'(o));
                    mgrp <= 0; mnext <= 0; mst <= M_G;
                end
                M_G: begin
                    // M1: this group's terms (the sums take them next clock, M2)
                    for (int j = 0; j < 4; j++) begin
                        logic [3:0] o;
                        o = {mgrp, 2'(j)};
                        tL[j] <= min_val; tR[j] <= min_val;
                        enL[j] <= 0; enR[j] <= 0;
                        case (dmode[o])
                            3'd1: begin enL[j] <= 1; enR[j] <= 1; end
                            3'd2: enL[j] <= 1;
                            3'd3: enR[j] <= 1;
                            3'd4, 3'd5, 3'd6, 3'd7: begin
                                tL[j] <= att_term(min_val, daL[o]); enL[j] <= daL[o] < 9'hff;
                                tR[j] <= att_term(min_val, daR[o]); enR[j] <= daR[o] < 9'hff;
                            end
                            default: ;
                        endcase
                    end
                    m2v <= 1; m2g <= mgrp;
                    mgrp <= mgrp + 1;
                    // the next input: its entry is read in group 1, decoded in group 3
                    if (mgrp == 2'd1 && mq_n != 0) begin
                        mra <= mq_i[mq_r]; nval <= mq_v[mq_r]; mq_pop = 1; mnext <= 1;
                    end else if (mgrp == 2'd1 && xi != 6'd32 && st == E_RUN && !megbusy[cc]) begin
                        mra <= 7'h40 + 7'(xi); nval <= xi < 6'd16 ? megm[xi[3:0]] : meli[xi[3:0]];
                        xi <= xi + 1; mnext <= 1;
                    end
                    if (mgrp == 2'd3) begin
                        if (mnext) begin
                            for (int o = 0; o < 16; o++) {dmode[o], daL[o], daR[o]} <= mix_dec(mrd, 4'(o));
                            min_val <= nval; mnext <= 0;
                        end else mst <= M_IDLE;
                    end
                end
                default: mst <= M_IDLE;
            endcase

            // ============================================== NCHIP = 2: a chip's MEG ends its program
            // (its seed back to the chip, wherever its registers are; one smp_valid a clock)
            if (PAIR) begin
                logic [1:0] dn;
                dn = {meg_done1, meg_done0};
                for (int k = 0; k < 2; k++)
                    if (dn[k]) begin
                        logic [31:0] ms;
                        ms = k == 1 ? meg_seed1 : meg_seed0;
                        megbusy[k] <= 0;
                        smp_pend[k] <= 1;
                        if (st == E_SWAP) begin
                            if (1'(k) == cc) bk_seed <= ms;          // leaving: to the bank
                            else seed <= ms;
                        end else if (1'(k) == cc) seed <= ms;
                        else bk_seed <= ms;
                    end
                if (smp_pend[0] && !dn[0]) begin smp_valid <= 1; smp_chip <= 0; smp_pend[0] <= 0; end
                else if (smp_pend[1] && !dn[1]) begin smp_valid <= 1; smp_chip <= 1; smp_pend[1] <= 0; end
            end
        end

        // FIFO bookkeeping
        if (!rst) begin
            if (fq_push) begin fq[fq_w] <= fq_d; fq_w <= fq_w + 1; end
            if (fq_pop) fq_r <= fq_r + 1;
            fq_n <= fq_n + 3'(fq_push) - 3'(fq_pop);
            if (dq_pop) dq_r <= dq_r + 1;
            dcnt <= dcnt + dcnt_t'(issue) - dcnt_t'(dq_pop);
            dq_n <= dq_n + dcnt_t'(wv_ack) - dcnt_t'(dq_pop);
            if (rq_push) begin rq[rq_w] <= rq_d; rq_w <= rq_w + 1; end
            if (rq_pop) rq_r <= rq_r + 1;
            rq_n <= rq_n + 2'(rq_push) - 2'(rq_pop);
            if (mq_push) begin mq_i[mq_w] <= mq_di; mq_v[mq_w] <= mq_dv; mq_w <= mq_w + 1; end
            if (mq_pop) mq_r <= mq_r + 1;
            mq_n <= mq_n + 3'(mq_push) - 3'(mq_pop);
        end
    end
endmodule
