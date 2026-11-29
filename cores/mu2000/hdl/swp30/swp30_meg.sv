// SPDX-License-Identifier: GPL-2.0-or-later
// Yamaha SWP30 MEG (effects DSP), as S-MU2000's swp30_device::meg_state::run_program runs it
// (ref/swp30/swp30.cpp; BSD-3-Clause, Olivier Galibert and tarboh; NOTICE). Sample-exact to the
// reference: every register, p, t, the flags, the index registers, the delayed writes and the
// reverb RAM (sim/swp30_bench.cpp).
//
// One program step a clock, in a lockstep pipeline (every stage advances together; S4 may hold
// it while it waits for the reverb RAM):
//   S0  fetch: the program words and the constant of step pc (five 384 x 16 RAMs)
//   S1  decode; read m[sm] and r[sr] (64 x 32 and 128 x 32 RAMs)
//   S2  operands: the RAM outputs, or the write of the step now in S5 (the step three ahead,
//       whose write the RAM read in S1 did not see yet); both multiplier products (the
//       constant and t as first input; t taken after the t write of the step now in S3)
//   S3  branch and skip, the ALU (p), the flags, the t write
//   S4  the reference's delayed slots (index, memory read and write values, t value), the m and
//       r writes (dm, dr, with the random draws), the reverb RAM access
//   S5  the write the S2 of the step three behind takes
// A register written by step i is read by steps i + 3 and later (the reference applies its
// writes three steps late): the RAM has it from S4's clock on, and the step reading it in that
// clock takes it from S5 the clock after. The delayed index, memory and t slots are the
// reference's arrays at S4 (slot pc mod 3 and pc mod 2: 384 is a multiple of both, so the slots
// line up across samples). At the end of a sample the index slots are flushed
// (meg_state::flush_writes); m and r are already written.
//
// A sample (run): the LFO counters step, the mixer's sends go to m20-m2F, the 24 LFO values are
// made (the sine table on the st port, in order), then the 384 steps. The random seed comes in
// after the voices and goes out at the end (the reference draws from one sequence).
//
// Reverb RAM: 256 K x 16 at word address rv_addr. A request is taken in a clock with rv_req and
// rv_ready; read data comes back in request order on rv_ack. Register accesses (CPU) use the same
// port between samples. The memory must keep request order (a read sees every write requested
// before it) and answer a read 2 or more clocks after its request (the bitmap stage below).
//
// Read prefetch (so a slow memory, such as DDR3 behind the MiSTer's arbiter, costs little): a
// lookahead walks the program ahead of S4, one step a clock, from the start of the sample (R_PRE),
// and requests each read whose address is already fixed (in stages, for timing: the copies, a
// two-entry buffer, L1 making the address, L2 requesting): the offset, the map, the enables and the
// sample counter are fixed for the sample; the index registers are, once every index-writing step
// at or before step - 3 has passed S4 (iwq holds the index writers the lookahead has passed and S4
// not yet). The requests wait in a queue (PFQ entries, in step order) with their data; S4 takes
// the head for its step instead of requesting (a skipped step drops it). A write S4 makes goes,
// the clock after, into every queued entry for the same address (the entries are all for later
// steps), so a read requested before the write still returns what the reference reads.
//
// LAZY_CLEAR: a region clear (register 80F) does not write the memory. A bitmap holds one bit a
// word, set by the clear (32 words a clock) and after reset (all words, 8,192 clocks, as the
// reference's RAM starts at 0; a sample or register access waits for it), cleared by any write; a
// read of a word whose bit is set returns 0 (the cleared value). So a clear of 128 K words takes
// 4,096 clocks instead of 131,072 memory writes.
module swp30_meg #(
    parameter int PFQ = 16,          // prefetch queue entries
    parameter bit LAZY_CLEAR = 1
) (
    input  logic        clk,
    input  logic        rst,

    // register access between samples (ra_valid a pulse; ra_we, ra_addr, ra_wdata held until ra_done)
    input  logic        ra_valid,
    input  logic        ra_we,
    input  logic [11:0] ra_addr,
    input  logic [15:0] ra_wdata,
    output logic        ra_done,
    output logic [15:0] ra_rdata,

    // one sample
    input  logic        run,            // pulse
    input  logic [31:0] sends [16],     // the mixer's outputs 10-1F: m20-m2F
    input  logic [31:0] scount,         // the sample counter (after the mixer's increment)
    input  logic [31:0] seed_in,
    output logic [31:0] seed_out,
    output logic        run_done,       // pulse; seed_out valid
    output logic [31:0] mret [16],      // m20-m2F (the mixer's inputs 40-4F)
    output logic [31:0] mdac [2],       // m30, m31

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
    input  logic [15:0] st_data
);
    // ---------------------------------------------------------------- helpers
    function automatic logic [31:0] rand_next(input logic [31:0] s);
        return 32'd1664525 * s + 32'd1013904223;
    endfunction
    function automatic logic [31:0] rand_val(input logic [31:0] s);   // the value rand() returns
        return {s[15:0], s[31:16]};
    endfunction
    function automatic logic signed [15:0] m1_expand(input logic signed [15:0] v);
        logic [2:0]  s;
        logic [15:0] x;
        if (v < 0) return 16'sd0;
        s = v[14:12];
        x = {3'd0, 1'b1, v[11:0]};
        if (s == 3'd5) return $signed(x);
        if (s < 3'd5)  return $signed(x >> (3'd5 - s));
        return $signed(x << (s - 3'd5));
    endfunction
    // p / 32768, toward zero (the reference's s64 division)
    function automatic logic signed [47:0] div15(input logic signed [47:0] p);
        return p < 0 ? (p + 48'sd32767) >>> 15 : p >>> 15;
    endfunction
    // meg_pack24: p (27.15) to a 24-bit register, wrapping, the one-over values held
    function automatic logic [31:0] pack24(input logic signed [47:0] p);
        logic signed [47:0] q;
        q = div15(p);
        if (q == 48'sh800000) q = 48'sh7fffff;
        if (q == -48'sh800001) q = -48'sh800000;
        return {{8{q[23]}}, q[23:0]};
    endfunction
    function automatic logic [15:0] revram_encode(input logic [31:0] vin);
        logic [31:0] v;
        logic        s;
        logic [3:0]  e;
        logic [10:0] m;
        v = vin & 32'h7ffffff;
        s = 0;
        if (v[26]) begin v = v ^ 32'h7ffffff; s = 1; end
        e = 0;
        for (int k = 15; k >= 1; k--) if (e == 0 && v[10 + k]) e = 4'(k);
        m = e != 0 ? 11'(v >> (e - 4'd1)) : v[10:0];
        return {e, s, m};
    endfunction
    function automatic logic [31:0] revram_decode(input logic [15:0] v);
        logic [3:0]  e;
        logic [31:0] vb;
        e = v[15:12];
        vb = e != 0 ? {20'd0, 1'b1, v[10:0]} << (e - 4'd1) : {21'd0, v[10:0]};
        if (v[11]) vb = vb ^ (e != 0 ? 32'hffffffff << (e - 4'd1) : 32'hffffffff);
        return vb;
    endfunction
    function automatic logic meg_cond(input logic [7:0] c, input logic n, input logic z);
        logic r;
        if (!c[3]) return 1'b1;
        r = c[2] ? n : !n;
        if (c[1]) r = r || z;
        return r;
    endfunction
    function automatic logic [11:0] lfo_incr(input logic [7:0] i);
        logic [2:0] sc;
        logic [11:0] dt;
        sc = i[7:5];
        case (sc)
            3'd0: dt = 0; 3'd1: dt = 32; 3'd2: dt = 64; 3'd3: dt = 128;
            3'd4: dt = 256; 3'd5: dt = 512; 3'd6: dt = 1024; default: dt = 2048;
        endcase
        return (12'(i[4:0]) << (sc == 0 ? 3'd0 : sc - 3'd1)) + dt;
    endfunction

    // ---------------------------------------------------------------- storage
    // program: 64-bit words as four 16-bit RAMs (word 0 = bits 63-48) and the constants
    logic [8:0]  pa;                 // read address (fetch, or the register access)
    logic [15:0] pq [5];

    logic [4:0]  pwe;
    logic [8:0]  pwa;
    logic [15:0] pwd;
    genvar gk;
    generate
        for (gk = 0; gk < 5; gk++) begin : prgram
            logic [15:0] ram [512];      // 384 used; a full 9-bit address so Quartus infers block RAM
            always_ff @(posedge clk) begin
                pq[gk] <= ram[pa];
                if (pwe[gk]) ram[pwa] <= pwd;
            end
        end
    endgenerate

    logic [15:0] oram [128];         // offsets
    logic [6:0]  oa;
    logic [15:0] oq;
    logic        ore, owe;
    logic [6:0]  owa;
    logic [15:0] owd;
    always_ff @(posedge clk) begin
        if (ore) oq <= oram[oa];
        if (owe) oram[owa] <= owd;
    end

    // the lookahead's copies: the step's index-write bit (o[62], word 0) and memory fields
    // (o[37:33], word 1: memop, table, useidx2, useidx), and the offsets
    logic [8:0]  la_ra;              // lookahead read address
    logic        dsa_ram [512];
    logic [4:0]  dsb_ram [512];
    logic [15:0] oram2 [128];
    logic        dsa_q;
    logic [4:0]  dsb_q;
    logic [15:0] o2q;
    always_ff @(posedge clk) begin
        dsa_q <= dsa_ram[la_ra];
        dsb_q <= dsb_ram[la_ra];
        o2q <= oram2[7'(la_ra / 9'd3)];
        if (pwe[0]) dsa_ram[pwa] <= pwd[14];
        if (pwe[1]) dsb_ram[pwa] <= pwd[5:1];
        if (owe) oram2[owa] <= owd;
    end

    logic [31:0] mram [64];
    logic [31:0] rram [128];
    logic [5:0]  mra_a, mwa_a;
    logic [6:0]  rra_a, rwa_a;
    logic [31:0] mq, rq, mwd_a, rwd_a;
    logic        rre, mwe_a, rwe_a;
    // write ports: S4's writes in its own clock; the sends (R_PRE) registered
    logic        mwe_w, rwe_w;
    logic [5:0]  mwa_w;
    logic [6:0]  rwa_w;
    logic [31:0] mwd_w, rwd_w;
    always_ff @(posedge clk) begin
        if (rre) begin mq <= mram[mra_a]; rq <= rram[rra_a]; end
        if (mwe_w) mram[mwa_w] <= mwd_w;
        if (rwe_w) rram[rwa_w] <= rwd_w;
    end

    logic [15:0] lfo_cfg [24];
    logic [11:0] lfo_inc [24];
    logic [21:0] lfo_cnt [24];
    logic [31:0] lfo_val [24];
    logic [15:0] map [8];
    logic [8:0]  prg_adr;
    // get_lfo: the phase of LFO i (17 bits) and the value from the sine table word
    function automatic logic [16:0] lfo_base(input logic [4:0] i);
        logic [19:0] b;
        logic [16:0] off;
        case (lfo_cfg[i][15:12])
            4'h0: off = 17'h00000; 4'h1: off = 17'h02aaa; 4'h2: off = 17'h04000; 4'h3: off = 17'h05555;
            4'h4: off = 17'h08000; 4'h5: off = 17'h0aaaa; 4'h6: off = 17'h0c000; 4'h7: off = 17'h0d555;
            4'h8: off = 17'h10000; 4'h9: off = 17'h12aaa; 4'ha: off = 17'h14000; 4'hb: off = 17'h15555;
            4'hc: off = 17'h18000; 4'hd: off = 17'h1aaaa; 4'he: off = 17'h1c000; default: off = 17'h1d555;
        endcase
        b = 20'(lfo_cnt[i][21:5]) << lfo_cfg[i][9:8];
        b = b + 20'(off);
        return b[16:0];
    endfunction
    function automatic logic [31:0] lfo_value(input logic [4:0] i, input logic [15:0] sv);
        logic [16:0] b, r;
        b = lfo_base(i);
        case (lfo_cfg[i][11:10])
            2'd0: r = {1'b0, b[16] ? sv ^ 16'hffff : sv};
            2'd1: begin r = b + 17'h8000; if (r[16]) r = r ^ 17'h1ffff; end
            2'd2: r = {1'b0, b[16:1]};
            default: r = (b ^ 17'h1ffff) >> 1;
        endcase
        return {8'd0, r, 7'd0};
    endfunction
    logic [15:0] revram_enable;
    logic [31:0] revram_adr, revram_data;

    // pipeline-wide state
    logic signed [47:0] p;           // 27.15, 42 bits significant
    logic        flag_n, flag_z;
    logic [8:0]  skip_to;
    logic [15:0] tr [8];
    logic [15:0] tval [2];
    logic [31:0] seed, seed1, seed2;   // the seed and the next two (rand_next applied once, twice)
    // rand_next applied twice: A^2 s + c (A + 1)
    function automatic logic [31:0] rand_next2(input logic [31:0] s);
        return (32'd1664525 * 32'd1664525) * s + (32'd1013904223 * 32'd1664525 + 32'd1013904223);
    endfunction
    logic [31:0] ram_index, ram_index2, ram_write;
    // a read in flight: its sequence number, or its data once back
    typedef struct packed { logic act; logic pend; logic [7:0] seq; logic [31:0] data; } rd_t;
    rd_t         memr [2];
    rd_t         ram_read;           // act unused
    logic        memw_act [2];
    logic [31:0] memw_val [2];
    logic        idx_act [3], ix2_act [3];
    logic [31:0] idx_val [3], ix2_val [3];
    logic [7:0]  rd_issued, rd_back; // reads requested, answered (all reads, CPU's too)

    // lookahead and prefetch queue
    localparam int PQB = $clog2(PFQ);
    logic        lact;               // the lookahead runs (R_PRE, R_EXEC)
    logic [8:0]  la;                 // the step the copies read
    logic [8:0]  ncom;               // steps S4 has finished this sample
    logic [1:0]  ncom_m3;            // ncom mod 3
    logic [8:0]  lskip;              // index-dependent reads wait until ncom reaches it (steps
                                     // the lookahead passed without looking)
    logic [8:0]  iwq [8];            // index-writing steps passed by the lookahead, not by S4
    logic [2:0]  iwq_h, iwq_t;
    logic [3:0]  iwq_n;
    logic        pq_v [PFQ], pq_pend [PFQ];
    logic [8:0]  pq_step [PFQ];
    logic [17:0] pq_addr [PFQ];
    logic [7:0]  pq_seq [PFQ];
    logic [15:0] pq_raw [PFQ];
    logic [PQB-1:0] pq_h, pq_t;
    logic [PQB:0]   pq_n;
    // a read's cleared bit (LAZY_CLEAR), by sequence number
    logic        zq [32];
    logic        zc_v;               // a read was requested last clock (zc_seq, zc_col)
    logic [7:0]  zc_seq;
    logic [4:0]  zc_col;
    wire  [31:0] bm_q;               // the bitmap row of last clock's request
    logic        rd_zero;            // the read answered now reads a cleared word
    logic [15:0] rv_rd;              // the answered word, 0 for a cleared word
    logic        bm_init;            // the bitmap is being set after reset (row bm_ia)
    logic [12:0] bm_ia;
    logic        run_pend;           // a run that came during it
    logic        ra_pend;            // a register access that came during it

    // ---------------------------------------------------------------- pipeline registers
    typedef struct packed {
        logic [5:0] sm, dm; logic [6:0] sr, dr; logic [2:0] t;
        logic [1:0] mmode, m1t, asel, rop, shift, clamp, memop;
        logic [2:0] dm_src;
        logic m1x, m2m, drr, nonoise, memw, index, index2, twr, tfp, useidx, useidx2, table_;
        logic latch, jump;
        logic [7:0] cond, tgt;
    } dec_t;
    function automatic dec_t decode(input logic [63:0] o);
        dec_t d;
        d.sm = o[9:4]; d.sr = o[17:11]; d.dm = o[44:39]; d.dr = o[54:48]; d.t = o[58:56];
        d.mmode = o[23:22]; d.m1t = o[21:20]; d.asel = o[25:24]; d.rop = o[27:26];
        d.shift = o[29:28]; d.clamp = o[31:30]; d.dm_src = o[47:45]; d.memop = o[37:36];
        d.m1x = o[19]; d.m2m = o[18]; d.drr = o[55]; d.nonoise = o[10];
        d.index = o[62] && !o[61]; d.index2 = o[62] && o[61]; d.memw = o[61] && !o[62];
        d.useidx2 = o[34]; d.twr = o[59]; d.tfp = o[60]; d.useidx = o[33]; d.table_ = o[35];
        d.latch = o[32]; d.jump = o[63]; d.cond = o[31:24]; d.tgt = o[23:16];
        return d;
    endfunction

    logic        v1, v2, v3, v4, v5;
    logic [8:0]  pcf, pc1, pc2, pc3, pc4;
    logic [1:0]  m3f;                // pcf mod 3
    logic [1:0]  m3_1, m3_2, m3_3, m3_4;
    logic [6:0]  oi1, oi2, oi3;      // pc / 3
    logic        fetching;
    logic [6:0]  oif;
    dec_t        d2, d3, d4;
    logic [15:0] c2, c3;             // constants
    logic signed [31:0] mop3, rop3, mop4, rop4;
    logic signed [47:0] pc_prod3, pt_prod3;  // const x m2, t x m2
    logic signed [15:0] m1c3, m1t3;  // the first inputs (expanded)
    logic        doit4;              // S4: not skipped, not a branch
    logic signed [47:0] p4;          // p after the step
    logic [2:0]  reg4;               // region of the step
    // S5: the writes of the step in S5
    logic [5:0]  w5m; logic [31:0] w5mv;
    logic [6:0]  w5r; logic [31:0] w5rv;

    logic adv;                       // the pipeline advances this clock
`ifdef MEG_TRACE
    int unsigned trace_from;
    initial if (!$value$plusargs("megfrom=%d", trace_from)) trace_from = 32'hffffffff;
`endif
    dec_t d1;
    assign d1 = decode({pq[0], pq[1], pq[2], pq[3]});

    // ---------------------------------------------------------------- run control
    typedef enum logic [2:0] { R_IDLE, R_PRE, R_LFO, R_EXEC, R_FLUSH } rstate_t;
    rstate_t rs;
    logic [4:0]  li, lr;             // LFO values requested, back
    logic [4:0]  si;                 // sends written

    typedef enum logic [3:0] { A_IDLE, A_RD, A_RD2, A_RVR, A_RVA, A_RVW, A_CLRN, A_CLR, A_DONE } astate_t;
    astate_t as_;
    logic [7:0]  a_seq;
    logic [3:0]  clr_j;
    logic [7:0]  clr_bits;
    logic [18:0] clr_a, clr_end;

    // S4 combinational
    logic        s4_stall, s4_hit;
    logic        s4_rv_req, s4_rv_we;
    logic [17:0] s4_rv_addr;
    logic [15:0] s4_rv_wdata;

    // S2: operands with the forward from S5, and the t the step sees
    logic signed [31:0] mop2, rop2;
    logic [15:0] t2eff;
    logic        t3we;               // S3 writes t this clock
    logic [15:0] t3wv;
    always_comb begin
        mop2 = (w5m != 0 && v5 && w5m == d2.sm) ? w5mv : mq;
        rop2 = (w5r != 0 && v5 && w5r == d2.sr) ? w5rv : rq;
        t2eff = (t3we && d3.t == d2.t) ? t3wv : tr[d2.t];
    end

    // S3: branch/skip and the ALU
    logic        skip3, doit3;
    logic [8:0]  skip_to_n;
    logic signed [47:0] p3n;
    logic        fn3, fz3;
    always_comb begin
        logic [8:0] st;
        logic signed [55:0] m, a, r;   // up to 2^52 before the wrap or saturation
        logic signed [15:0] m1;
        st = skip_to;
        if (st != 0 && pc3 >= st) st = 0;
        skip3 = st != 0 || d3.jump;
        skip_to_n = st;
        if (st == 0 && d3.jump && meg_cond(d3.cond, flag_n, flag_z) && {pc3[8], d3.tgt} > pc3)
            skip_to_n = {pc3[8], d3.tgt};
        doit3 = !skip3;
        t3we = v3 && d3.twr && (doit3 || d3.jump);
        t3wv = d3.tfp ? tval[pc3[0]] : c3;
        // ALU
        m1 = d3.m1t == 2'd1 ? m1t3 : d3.m1t == 2'd2 ? (flag_n ? m1t3 : m1c3) : m1c3;
        case (d3.mmode)
            2'd0: m = 0;
            2'd1: m = 56'(m1) <<< 23;
            2'd2: m = 56'((d3.m1t == 2'd1 || (d3.m1t == 2'd2 && flag_n)) ? pt_prod3 : pc_prod3);
            default: m = 56'($signed(d3.m2m ? mop3 : rop3)) <<< 15;
        endcase
        case (d3.asel)
            2'd0: a = 56'(p);
            2'd1: a = d3.sr != 0 ? 56'(rop3) <<< 15 : 56'(p >>> 15);
            2'd2: a = d3.sm != 0 ? 56'(mop3) <<< 15 : 56'(p >>> 15);
            default: a = 0;
        endcase
        case (d3.rop)
            2'd0: r = m + a;
            2'd1: r = m - a;
            2'd2: r = m + (a < 0 ? -a : a);
            default: r = m & a;
        endcase
        r = r <<< (d3.shift == 2'd3 ? 3'd4 : 3'(d3.shift));
        case (d3.clamp)
            2'd0: r = {{14{r[41]}}, r[41:0]};
            2'd1: r = r < -56'sh4000000000 ? -56'sh4000000000 : r > 56'sh3fffffffff ? 56'sh3fffffffff : r;
            2'd2: r = r < 0 ? 56'sd0 : r > 56'sh3fffffffff ? 56'sh3fffffffff : r;
            default: begin r = r < 0 ? -r : r; if (r > 56'sh3fffffffff) r = 56'sh3fffffffff; end
        endcase
        p3n = p; fn3 = flag_n; fz3 = flag_z;
        if (doit3 && (d3.mmode != 0 || d3.shift != 0 || d3.clamp != 0 || d3.rop != 0)) begin
            p3n = 48'(r);
            if (d3.latch) begin fn3 = r < 0; fz3 = r == 0; end
        end
    end

    // the constant a register slot addresses: 6 * channel + (slot - 21h) / 2
    function automatic logic [8:0] const_idx(input logic [11:0] a);
        logic [5:0] k;
        k = a[5:0] - 6'h21;
        return 9'({3'd0, a[11:6]} * 9'd6) + 9'(k[5:1]);
    endfunction
    // region of a step: the first map entry whose next one starts above it
    function automatic logic [2:0] region_of(input logic [8:0] pcv);
        logic [4:0] key;
        key = 5'(pcv / 9'd12);
        for (int i = 0; i < 7; i++)
            if (map[i + 1] <= map[i] || map[i + 1][15:11] > key) return 3'(i);
        return 3'd7;
    endfunction

    // S4: the delayed slots, the register writes, the memory access
    logic [31:0] ri_n, ri2_n, rw_n;
    rd_t         rr_n;
    logic [31:0] dmv, drv, seed_n;
    logic [1:0]  ndraw;              // draws this step (0-2): the seed after is seed, seed1 or seed2
    logic        dme, dre;
    always_comb begin
        logic [1:0] k3;
        logic       k2;
        logic [31:0] off, mask, base;
        logic signed [47:0] q;
        logic [31:0] rvv;
        off = 0; mask = 0; base = 0; q = 0; rvv = 0;
        k3 = m3_4; k2 = pc4[0];
        ri_n = ram_index; ri2_n = ram_index2; rw_n = ram_write; rr_n = ram_read;
        if (idx_act[k3]) ri_n = idx_val[k3];
        if (ix2_act[k3]) ri2_n = ix2_val[k3];
        if (memw_act[k2]) rw_n = memw_val[k2];
        if (memr[k2].act) begin rr_n = memr[k2]; rr_n.act = 0; end
        // a read answered this clock
        if (rv_ack && rr_n.pend && rr_n.seq == rd_back) begin rr_n.pend = 0; rr_n.data = revram_decode(rv_rd); end

        ndraw = 0;
        dme = 0; dre = 0; dmv = 0; drv = 0;
        s4_stall = 0;
        s4_rv_req = 0; s4_rv_we = 0; s4_rv_addr = 0; s4_rv_wdata = 0;
        s4_hit = 0;
        if (v4 && doit4) begin
            if (d4.dm != 0) begin
                dme = 1;
                case (d4.dm_src)
                    3'd0, 3'd1, 3'd2, 3'd3: dmv = lfo_val[pc4[8:4]];
                    3'd4: begin dmv = rr_n.data; if (rr_n.pend) s4_stall = 1; end
                    3'd5: begin ndraw = 1; rvv = rand_val(seed1); dmv = {{8{rvv[23]}}, rvv[23:0]}; end
                    3'd6: begin
                        q = p4;
                        if (!d4.nonoise) begin ndraw = 1; q = q + 48'(rand_val(seed1) & 32'h7e0); end
                        dmv = pack24(q);
                    end
                    default: dmv = mop4;
                endcase
            end
            if (d4.dr != 0) begin
                dre = 1;
                if (d4.drr) drv = rop4;
                else begin
                    q = p4;
                    if (!d4.nonoise) begin q = q + 48'(rand_val(ndraw == 0 ? seed1 : seed2) & 32'h7e0); ndraw = ndraw + 1; end
                    drv = pack24(q);
                end
            end
            // the reverb RAM
            if (d4.memop >= 2'd2 && d4.table_) begin
                s4_rv_req = 1;
                s4_rv_addr = 18'(32'(oq) + (d4.useidx ? ri_n : 0) + (d4.useidx2 ? ri2_n : 0) + (d4.memop == 2'd3 ? 32'd1 : 32'd0));
            end else if (d4.memop != 0 && !revram_enable[{1'b0, reg4}]) begin
                off = 32'(oq) + (d4.useidx ? ri_n : 0) + (d4.useidx2 ? ri2_n : 0) - scount + (d4.memop == 2'd3 ? 32'd1 : 32'd0);
                mask = (32'd1 << (5'd10 + 5'(map[reg4][10:8]))) - 32'd1;
                base = {14'd0, map[reg4][7:0], 10'd0};
                s4_rv_req = 1;
                s4_rv_we = d4.memop == 2'd1;
                s4_rv_addr = 18'((off & mask) + base);
                s4_rv_wdata = revram_encode(rw_n);
            end
            // a read the lookahead made: take it from the queue
            if (s4_rv_req && !s4_rv_we && pq_n != 0 && pq_step[pq_h] == pc4) begin
                s4_hit = 1;
                s4_rv_req = 0;
            end
            if (s4_rv_req && !rv_ready) s4_stall = 1;
        end
        seed_n = ndraw == 0 ? seed : ndraw == 1 ? seed1 : seed2;
    end
    assign adv = !(v4 && s4_stall);
    always_comb begin
        if (rs == R_EXEC) begin
            mwe_w = v4 && adv && dme; mwa_w = d4.dm; mwd_w = dmv;
            rwe_w = v4 && adv && dre; rwa_w = d4.dr; rwd_w = drv;
        end else begin
            mwe_w = mwe_a; mwa_w = mwa_a; mwd_w = mwd_a;
            rwe_w = 0; rwa_w = 0; rwd_w = 0;
        end
    end

    // ---------------------------------------------------------------- lookahead
    // R0: the copies read step la (a register); q holds step qs the clock after. A two-entry
    // buffer takes q when q is the step it expects (lexp) and it has room; otherwise la goes back
    // to lexp. L1 is the buffer's head (step la1): a step S4 reaches within two clocks is
    // dropped, a step with no access passes, a read moves to L2 once its address is fixed and L2
    // is free (L1 makes the address into L2's register). L2 requests it when the port is free.
    logic        l1v, l_go, l_load2, l_behind, l_req, l_accept, l_jump;
    logic [8:0]  la1;
    logic [17:0] l1_addr;
    logic        l1_a;
    logic [4:0]  l1_b;
    logic [8:0]  qs;
    logic        qv;
    logic [8:0]  lexp;
    logic        sbh;                // buffer head
    logic [1:0]  sbn;
    logic [8:0]  sbs [2];
    logic        sba [2];
    logic [4:0]  sbb [2];
    logic [15:0] sbo [2];
    logic [4:0]  sbk [2];            // step / 12: the region table's key
    logic [2:0]  rgt [32];           // region of each 12 steps (map is fixed for a sample)
    logic        l2v;
    logic [8:0]  l2s;
    logic [17:0] l2a;
    assign la_ra = la;
    always_comb begin
        logic [31:0] ri_e, ri2_e, off, mask, base;
        logic [2:0]  rg;
        logic [1:0]  mo, kk;
        logic [15:0] l1_o;
        logic        acc, dep, port_ok, l2_behind;
        // the index registers as a step past every pending slot sees them (slots of steps
        // ncom-3 .. ncom-1, oldest first)
        off = 0; mask = 0; base = 0;
        ri_e = ram_index; ri2_e = ram_index2;
        kk = ncom_m3;
        for (int j = 0; j < 3; j++) begin
            if (idx_act[kk]) ri_e = idx_val[kk];
            if (ix2_act[kk]) ri2_e = ix2_val[kk];
            kk = kk == 2'd2 ? 2'd0 : kk + 1;
        end
        l1v = sbn != 0;
        la1 = sbs[sbh]; l1_a = sba[sbh]; l1_b = sbb[sbh]; l1_o = sbo[sbh];
        rg = rgt[sbk[sbh]];
        mo = l1_b[4:3];
        acc = mo >= 2'd2 && (l1_b[2] || !revram_enable[{1'b0, rg}]);
        if (l1_b[2])
            l1_addr = 18'(32'(l1_o) + (l1_b[0] ? ri_e : 0) + (l1_b[1] ? ri2_e : 0) + (mo == 2'd3 ? 32'd1 : 32'd0));
        else begin
            off = 32'(l1_o) + (l1_b[0] ? ri_e : 0) + (l1_b[1] ? ri2_e : 0) - scount + (mo == 2'd3 ? 32'd1 : 32'd0);
            mask = (32'd1 << (5'd10 + 5'(map[rg][10:8]))) - 32'd1;
            base = {14'd0, map[rg][7:0], 10'd0};
            l1_addr = 18'((off & mask) + base);
        end
        // a step S4 reaches in under two clocks is left to S4
        l_behind = {1'b0, la1} < {1'b0, ncom} + 10'd2;
        l2_behind = {1'b0, l2s} < {1'b0, ncom} + 10'd2;
        // an index-dependent read waits for every index writer at or before la1 - 3
        dep = (l1_b[0] || l1_b[1]) &&
              ((iwq_n != 0 && {1'b0, iwq[iwq_h]} + 10'd3 <= {1'b0, la1}) || ncom < lskip);
        port_ok = (rs == R_EXEC && !(s4_rv_req && adv)) || (rs == R_PRE && as_ == A_IDLE);
        l_req = lact && l2v && !l2_behind && pq_n < (PQB + 1)'(PFQ) && port_ok;
        // L2 takes the next read in the clock it requests (or drops) the one it holds
        l_go = 0; l_load2 = 0;
        if (lact && l1v) begin
            if (l_behind) l_go = 1;
            else if (l1_a && iwq_n == 4'd8) l_go = 0;
            else if (!acc) l_go = 1;
            else if ((!l2v || (l_req && rv_ready) || l2_behind) && !dep) begin l_go = 1; l_load2 = 1; end
        end
        l_jump = lact && {1'b0, lexp} < {1'b0, ncom} + 10'd2;
        l_accept = lact && !l_jump && qv && qs == lexp && sbn <= 2'd1;
    end

    logic iwq_push, iwq_pop, pq_push, pq_pop;
    always_comb begin
        logic s4c;
        s4c = rs == R_EXEC && adv && v4;
        iwq_push = l_go && !l_behind && l1_a;
        iwq_pop = s4c && iwq_n != 0 && iwq[iwq_h] == pc4;
        pq_push = l_req && rv_ready;
        pq_pop = s4c && pq_n != 0 && pq_step[pq_h] == pc4;
    end

    // the reverb RAM port: S4, the lookahead, or the register access, or the clear
    always_comb begin
        rv_req = 0; rv_we = 0; rv_addr = 0; rv_wdata = 0;
        if (rs == R_EXEC && s4_rv_req && adv) begin
            rv_req = 1; rv_we = s4_rv_we; rv_addr = s4_rv_addr; rv_wdata = s4_rv_wdata;
        end else if (l_req) begin
            rv_req = 1; rv_addr = l2a;
        end else if (rs == R_EXEC) begin
            rv_addr = s4_rv_addr;
        end else if (as_ == A_RVR) begin
            rv_req = 1; rv_addr = revram_adr[17:0];
        end else if (as_ == A_RVW) begin
            rv_req = 1; rv_we = 1; rv_addr = revram_adr[17:0];
            rv_wdata = revram_encode(32'($signed(revram_data) >>> 8));
        end else if (as_ == A_CLR && !LAZY_CLEAR) begin
            rv_req = clr_a < clr_end; rv_we = 1; rv_addr = clr_a[17:0]; rv_wdata = 0;
        end
    end

    // ---------------------------------------------------------------- cleared-word bitmap
    // A request is registered (br_*) and meets the bitmap the clock after: a write clears its
    // word's bit, a read reads its row, which comes back the clock after that with zc_* (so
    // the memory must answer a read 2 clocks or more after its request).
    logic        br_v, br_we;
    logic [17:0] br_a;
    logic [7:0]  br_seq;
    logic [31:0] bm_wcol;
    logic [12:0] bm_wrow;
    logic        bm_wval;
    always_comb begin
        bm_wcol = 0; bm_wrow = br_a[17:5]; bm_wval = 0;
        if (br_v && br_we) bm_wcol = 32'd1 << br_a[4:0];
        if (as_ == A_CLR && clr_a < clr_end) begin bm_wcol = '1; bm_wrow = clr_a[17:5]; bm_wval = 1; end
        if (bm_init) begin bm_wcol = '1; bm_wrow = bm_ia; bm_wval = 1; end
    end
    generate
        if (LAZY_CLEAR) begin : g_bm
            for (gk = 0; gk < 32; gk++) begin : g_col
                logic ram [8192];
                logic q;
                always_ff @(posedge clk) begin
                    q <= ram[br_a[17:5]];
                    if (bm_wcol[gk]) ram[bm_wrow] <= bm_wval;
                end
                assign bm_q[gk] = q;
            end
        end else begin : g_nobm
            assign bm_q = '0;
        end
    endgenerate
    always_comb begin
        rd_zero = LAZY_CLEAR && ((zc_v && zc_seq == rd_back) ? bm_q[zc_col] : zq[rd_back[4:0]]);
        rv_rd = rd_zero ? 16'h0 : rv_rdata;
    end

    // a write S4 made last clock, for the queued reads of the same word
    logic        fw_v;
    logic [17:0] fw_a;
    logic [15:0] fw_d;

    // RAM ports
    always_comb begin
        // program RAM read address: the fetch, or the register access
        pa = pcf;
        if (rs != R_EXEC) begin
            pa = prg_adr;
            if (ra_addr[5:4] == 2'b10 && ra_addr[0] && ra_addr[5:0] <= 6'h2b) pa = const_idx(ra_addr);
        end else if (!adv) pa = pc1;     // a stall: read the step in S1 again
        ore = rs == R_EXEC ? adv : 1'b1;
        oa = rs == R_EXEC ? oi3 : {ra_addr[11:6], ra_addr[0]};
        rre = adv;
        mra_a = d1.sm;
        rra_a = d1.sr;
    end


    logic [31:0] mret_r [16];
    logic [31:0] mdac_r [2];
    assign mret = mret_r;
    assign mdac = mdac_r;

    always_ff @(posedge clk) begin
        logic [31:0] rr_next;
        ra_done <= 0;
        run_done <= 0;
        st_req <= 0;
        pwe <= 0;
        owe <= 0;
        mwe_a <= 0;
        rwe_a <= 0;

        // a read answered: fill the slot, register or queue entry waiting for it
        if (rv_ack) begin
            rd_back <= rd_back + 1;
            for (int k = 0; k < 2; k++)
                if (memr[k].act && memr[k].pend && memr[k].seq == rd_back) begin
                    memr[k].pend <= 0; memr[k].data <= revram_decode(rv_rd);
                end
            if (ram_read.pend && ram_read.seq == rd_back) begin
                ram_read.pend <= 0; ram_read.data <= revram_decode(rv_rd);
            end
            for (int k = 0; k < PFQ; k++)
                if (pq_v[k] && pq_pend[k] && pq_seq[k] == rd_back) begin pq_pend[k] <= 0; pq_raw[k] <= rv_rd; end
        end
        if (rv_req && rv_ready && !rv_we) rd_issued <= rd_issued + 1;
        // the bitmap stage: a request meets the bitmap the clock after; a read's cleared bit
        // comes back the clock after that and is kept by sequence number
        br_v <= rv_req && rv_ready; br_we <= rv_we; br_a <= rv_addr; br_seq <= rd_issued;
        zc_v <= br_v && !br_we; zc_seq <= br_seq; zc_col <= br_a[4:0];
        if (zc_v) zq[zc_seq[4:0]] <= bm_q[zc_col];
        // a write S4 made last clock goes into the queued reads of the same word (all for later
        // steps; a read requested after the write sees it in the memory)
        fw_v <= rs == R_EXEC && rv_req && rv_ready && rv_we; fw_a <= rv_addr; fw_d <= rv_wdata;
        if (fw_v)
            for (int k = 0; k < PFQ; k++)
                if (pq_v[k] && pq_addr[k] == fw_a) begin pq_pend[k] <= 0; pq_raw[k] <= fw_d; end

        if (rst) begin
            rs <= R_IDLE; as_ <= A_IDLE;
            v1 <= 0; v2 <= 0; v3 <= 0; v4 <= 0; v5 <= 0;
            p <= 0; flag_n <= 0; flag_z <= 0; skip_to <= 0;
            for (int i = 0; i < 8; i++) begin tr[i] <= 0; map[i] <= 0; end
            tval[0] <= 0; tval[1] <= 0;
            ram_index <= 0; ram_index2 <= 0; ram_write <= 0; ram_read <= '0;
            memr[0] <= '0; memr[1] <= '0;
            for (int i = 0; i < 2; i++) begin memw_act[i] <= 0; memw_val[i] <= 0; end
            for (int i = 0; i < 3; i++) begin idx_act[i] <= 0; ix2_act[i] <= 0; idx_val[i] <= 0; ix2_val[i] <= 0; end
            for (int i = 0; i < 24; i++) begin lfo_cfg[i] <= 0; lfo_inc[i] <= 0; lfo_cnt[i] <= 0; lfo_val[i] <= 0; end
            for (int i = 0; i < 16; i++) mret_r[i] <= 0;
            mdac_r[0] <= 0; mdac_r[1] <= 0;
            prg_adr <= 0; revram_enable <= 0; revram_adr <= 0; revram_data <= 0;
            rd_issued <= 0; rd_back <= 0;
            w5m <= 0; w5r <= 0;
            lact <= 0; la <= 0; lexp <= 0; qv <= 0; sbn <= 0; sbh <= 0; l2v <= 0; ncom <= 0; ncom_m3 <= 0; lskip <= 0;
            br_v <= 0; zc_v <= 0; fw_v <= 0;
            bm_init <= LAZY_CLEAR; bm_ia <= 0; run_pend <= 0; ra_pend <= 0;
            iwq_h <= 0; iwq_t <= 0; iwq_n <= 0;
            pq_h <= 0; pq_t <= 0; pq_n <= 0;
            for (int k = 0; k < PFQ; k++) begin pq_v[k] <= 0; pq_pend[k] <= 0; end
        end else begin
            // ================================================== register access (between samples)
            case (as_)
                A_IDLE: if ((ra_valid || ra_pend) && rs == R_IDLE && !bm_init) begin
                    logic [5:0] sl;
                    logic [5:0] ch;
                    sl = ra_addr[5:0]; ch = ra_addr[11:6];
                    if (ra_we) begin
                        as_ <= A_DONE;
                        if (sl[5:4] == 2'b10 && sl[0] && sl <= 6'h2b) begin
                            pwa <= const_idx(ra_addr); pwd <= ra_wdata; pwe <= 5'b10000;
                        end else if (sl == 6'h30 || sl == 6'h31) begin
                            owa <= {ch, sl[0]}; owd <= ra_wdata; owe <= 1;
                        end else if (sl == 6'h3e || sl == 6'h3f) begin
                            if ({ch, sl[0]} < 7'd24) begin
                                lfo_cfg[5'({ch, sl[0]})] <= ra_wdata; lfo_cnt[5'({ch, sl[0]})] <= 0;
                            end
                        end else case (ra_addr)
                            12'h40e: for (int i = 0; i < 24; i++) lfo_inc[i] <= lfo_incr(lfo_cfg[i][7:0]);
                            12'h40f: prg_adr <= ra_wdata >= 16'h180 ? 9'd0 : ra_wdata[8:0];
                            12'h44e, 12'h44f, 12'h48e, 12'h48f: begin
                                logic [1:0] sel;
                                sel = {ra_addr[7], ra_addr[0]};
                                pwa <= prg_adr; pwd <= ra_wdata; pwe <= 5'b1 << sel;
                                if (sel == 2'd3) prg_adr <= prg_adr == 9'h17f ? 9'd0 : prg_adr + 1;
                            end
                            12'h60e, 12'h64e, 12'h68e, 12'h6ce, 12'h70e, 12'h74e, 12'h78e, 12'h7ce:
                                map[ra_addr[8:6]] <= ra_wdata;
                            12'h80e: revram_enable <= ra_wdata;
                            12'h80f: begin clr_bits <= ra_wdata[7:0]; clr_j <= 0; as_ <= A_CLRN; end
                            12'h94e: revram_adr[31:16] <= ra_wdata;
                            12'h94f: revram_adr[15:0] <= ra_wdata;
                            12'h98e: revram_data[31:16] <= ra_wdata;
                            12'h98f: begin revram_data[15:0] <= ra_wdata; as_ <= A_RVW; end
                            default: ;
                        endcase
                    end else begin
                        as_ <= A_DONE;
                        ra_rdata <= 0;
                        if ((sl[5:4] == 2'b10 && sl[0] && sl <= 6'h2b) ||
                            (ra_addr == 12'h44e || ra_addr == 12'h44f || ra_addr == 12'h48e || ra_addr == 12'h48f))
                            as_ <= A_RD;
                        else if (sl == 6'h30 || sl == 6'h31) as_ <= A_RD;
                        else if (sl == 6'h3e || sl == 6'h3f) ra_rdata <= {ch, sl[0]} < 7'd24 ? lfo_cfg[5'({ch, sl[0]})] : 16'd0;
                        else case (ra_addr)
                            12'h40f: ra_rdata <= {7'd0, prg_adr};
                            12'h60e, 12'h64e, 12'h68e, 12'h6ce, 12'h70e, 12'h74e, 12'h78e, 12'h7ce:
                                ra_rdata <= map[ra_addr[8:6]];
                            12'h80e: ra_rdata <= revram_enable;
                            12'h98e: as_ <= A_RVR;
                            12'h98f: ra_rdata <= revram_data[15:0];
                            default: ;
                        endcase
                    end
                end
                A_RD: as_ <= A_RD2;           // pq / oq valid next clock
                A_RD2: begin
                    logic [5:0] sl;
                    sl = ra_addr[5:0];
                    if (sl == 6'h30 || sl == 6'h31) ra_rdata <= oq;
                    else if (sl[5:4] == 2'b10) ra_rdata <= pq[4];
                    else ra_rdata <= pq[{1'b0, ra_addr[7], ra_addr[0]}];
                    as_ <= A_DONE;
                end
                A_RVR: if (rv_ready) begin a_seq <= rd_issued; as_ <= A_RVA; end
                A_RVA: if (rv_ack && rd_back == a_seq) begin
                    logic [31:0] v;
                    v = revram_decode(rv_rd) << 8;
                    revram_data <= v; ra_rdata <= v[31:16];
                    as_ <= A_DONE;
                end
                A_RVW: if (rv_ready) as_ <= A_DONE;
                // revram_clear_w: each map region whose bit is set, cleared one word a clock
                A_CLRN: begin
                    if (clr_j == 4'd8) as_ <= A_DONE;
                    else begin
                        if (clr_bits[clr_j[2:0]]) begin
                            logic [18:0] b, e;
                            b = {1'b0, map[clr_j[2:0]][7:0], 10'd0};
                            e = b + (19'd1 << (5'd10 + 5'(map[clr_j[2:0]][10:8])));
                            if (e > 19'h40000) e = 19'h40000;
                            clr_a <= b; clr_end <= e;
                            as_ <= A_CLR;
                        end
                        clr_j <= clr_j + 1;
                    end
                end
                A_CLR: if (clr_a >= clr_end) as_ <= A_CLRN;
                       else if (LAZY_CLEAR) clr_a <= clr_a + 19'd32;  // one bitmap row (32 words) a clock
                       else if (rv_ready) clr_a <= clr_a + 1;
                A_DONE: begin ra_done <= 1; as_ <= A_IDLE; end
                default: as_ <= A_IDLE;
            endcase

            // ================================================== a sample
            case (rs)
                R_IDLE: if ((run || run_pend) && !bm_init) begin
                    run_pend <= 0;
                    for (int i = 0; i < 24; i++) lfo_cnt[i] <= (lfo_cnt[i] + 22'(lfo_inc[i]));
                    seed <= seed_in; seed1 <= rand_next(seed_in); seed2 <= rand_next2(seed_in);
                    si <= 0; li <= 0; lr <= 0;
                    rs <= R_PRE;
                    lact <= 1; la <= 0; lexp <= 0; sbn <= 0; l2v <= 0; ncom <= 0; ncom_m3 <= 0; lskip <= 0;
                    for (int k = 0; k < 32; k++) rgt[k] <= region_of(9'(k * 12));
                end
                R_PRE: begin
                    // the sends to m20-m2F, one a clock; the LFO values meanwhile
                    if (si != 5'd16) begin
                        mwa_a <= 6'h20 + 6'(si); mwd_a <= sends[si[3:0]]; mwe_a <= 1;
                        mret_r[si[3:0]] <= sends[si[3:0]];
                        si <= si + 1;
                    end
                    if (li != 5'd24) begin
                        logic [16:0] b;
                        b = lfo_base(li);
                        st_req <= 1;
                        st_addr <= b[15] ? b[14:0] ^ 15'h7fff : b[14:0];
                        li <= li + 1;
                    end
                    if (st_ack) begin
                        lfo_val[lr] <= lfo_value(lr, st_data);
                        lr <= lr + 1;
                    end
                    if (si == 5'd16 && lr == 5'd24) begin
                        pcf <= 0; m3f <= 0; oif <= 0; fetching <= 1;
                        skip_to <= 0;            // run_program's skip_to is local to a sample
                        v1 <= 0; v2 <= 0; v3 <= 0; v4 <= 0; v5 <= 0;
                        rs <= R_EXEC;
                    end
                end
                R_EXEC: if (adv) begin
                    // S0 -> S1
                    v1 <= fetching;
                    pc1 <= pcf; m3_1 <= m3f; oi1 <= oif;
                    if (fetching) begin
                        if (pcf == 9'd383) fetching <= 0;
                        pcf <= pcf + 1;
                        m3f <= m3f == 2'd2 ? 2'd0 : m3f + 1;
                        if (m3f == 2'd2) oif <= oif + 1;
                    end
                    // S1 -> S2
                    v2 <= v1; pc2 <= pc1; m3_2 <= m3_1; oi2 <= oi1;
                    d2 <= decode({pq[0], pq[1], pq[2], pq[3]}); c2 <= pq[4];
                    // S2 -> S3
                    v3 <= v2; pc3 <= pc2; m3_3 <= m3_2; d3 <= d2; c3 <= c2; oi3 <= oi2;
                    mop3 <= mop2; rop3 <= rop2;
                    begin
                        logic signed [15:0] a, b;
                        logic signed [31:0] m2;
                        a = d2.m1x ? m1_expand($signed(c2)) : $signed(c2);
                        b = d2.m1x ? m1_expand($signed(t2eff)) : $signed(t2eff);
                        m2 = d2.m2m ? mop2 : rop2;
                        m1c3 <= a; m1t3 <= b;
                        pc_prod3 <= 48'(a) * 48'(m2);
                        pt_prod3 <= 48'(b) * 48'(m2);
                    end
                    // S3 -> S4
                    v4 <= v3; pc4 <= pc3; m3_4 <= m3_3; d4 <= d3;
                    mop4 <= mop3; rop4 <= rop3;
                    reg4 <= region_of(pc3);
                    if (v3) begin
                        skip_to <= skip_to_n;
                        p <= p3n; flag_n <= fn3; flag_z <= fz3;
                        if (t3we) tr[d3.t] <= t3wv;
                        p4 <= p3n;
                        doit4 <= doit3;
                    end
                    // S4: commit
                    v5 <= v4;
                    w5m <= 0; w5r <= 0;
                    if (v4) begin
                        logic [1:0] k3;
                        logic       k2;
                        k3 = m3_4; k2 = pc4[0];
                        ram_index <= ri_n; ram_index2 <= ri2_n; ram_write <= rw_n;
                        ram_read <= rr_n;
                        if (memw_act[k2]) memw_act[k2] <= 0;
                        if (memr[k2].act) memr[k2].act <= 0;
                        seed <= seed_n; seed1 <= rand_next(seed_n); seed2 <= rand_next2(seed_n);
                        if (dme) begin
                            w5m <= d4.dm; w5mv <= dmv;
                            if (d4.dm >= 6'h20 && d4.dm < 6'h30) mret_r[d4.dm[3:0]] <= dmv;
                            if (d4.dm == 6'h30) mdac_r[0] <= dmv;
                            if (d4.dm == 6'h31) mdac_r[1] <= dmv;
                        end
                        if (dre) begin w5r <= d4.dr; w5rv <= drv; end
                        if (doit4) begin
                            memw_act[k2] <= d4.memw;
                            if (d4.memw) memw_val[k2] <= 32'(div15(p4));
                            idx_act[k3] <= d4.index;
                            if (d4.index) idx_val[k3] <= 32'(p4 >>> 23);
                            ix2_act[k3] <= d4.index2;
                            if (d4.index2) ix2_val[k3] <= 32'(p4 >>> 23);
                            tval[k2] <= (d4.index || d4.index2) ? {1'b0, p4[22:8]}
                                       : (p4 >>> 23) < -48'sh8000 ? 16'h8000 : (p4 >>> 23) > 48'sh7fff ? 16'h7fff : 16'(p4 >>> 23);
                            if (s4_rv_req) begin
                                if (!s4_rv_we) begin
                                    memr[k2].act <= 1; memr[k2].pend <= 1; memr[k2].seq <= rd_issued; memr[k2].data <= 0;
                                end
                            end else if (s4_hit) begin
                                // the lookahead's read: its data, or its sequence number if still out
                                memr[k2].act <= 1; memr[k2].seq <= pq_seq[pq_h];
                                if (fw_v && fw_a == pq_addr[pq_h]) begin
                                    memr[k2].pend <= 0; memr[k2].data <= revram_decode(fw_d);
                                end else if (pq_pend[pq_h] && rv_ack && pq_seq[pq_h] == rd_back) begin
                                    memr[k2].pend <= 0; memr[k2].data <= revram_decode(rv_rd);
                                end else begin
                                    memr[k2].pend <= pq_pend[pq_h]; memr[k2].data <= revram_decode(pq_raw[pq_h]);
                                end
                            end else if (d4.memop >= 2'd2 && revram_enable[{1'b0, reg4}] && !d4.table_)
                                begin memr[k2].act <= 1; memr[k2].pend <= 0; memr[k2].seq <= 0; memr[k2].data <= 0; end
                        end else begin
                            memw_act[k2] <= 0;
                            idx_act[k3] <= 0;
                            ix2_act[k3] <= 0;
                            tval[k2] <= (p4 >>> 23) < -48'sh8000 ? 16'h8000 : (p4 >>> 23) > 48'sh7fff ? 16'h7fff : 16'(p4 >>> 23);
                        end
`ifdef MEG_TRACE
                        if (doit4 && scount >= trace_from && scount < trace_from + 2)
                            $display("%0d %03x p=%0d m%02x=%0d r%02x=%0d t%0d=%0d", scount, pc4, p4, d4.sm, mop4, d4.sr, rop4, d4.t,
                                     $signed(tr[d4.t]));
`endif
                        ncom <= ncom + 1;
                        ncom_m3 <= ncom_m3 == 2'd2 ? 2'd0 : ncom_m3 + 1;
                        if (pc4 == 9'd383) rs <= R_FLUSH;
                    end
                end
                R_FLUSH: begin
                    // the index slots of steps 381-383, oldest first (meg_state::flush_writes)
                    logic [31:0] a, b;
                    lact <= 0;
                    a = ram_index; b = ram_index2;
                    for (int i = 0; i < 3; i++) begin
                        if (idx_act[i]) a = idx_val[i];
                        if (ix2_act[i]) b = ix2_val[i];
                        idx_act[i] <= 0; ix2_act[i] <= 0;
                    end
                    ram_index <= a; ram_index2 <= b;
                    v5 <= 0;
                    seed_out <= seed;
                    run_done <= 1;
                    rs <= R_IDLE;
                end
                default: rs <= R_IDLE;
            endcase

            if (bm_init) begin bm_ia <= bm_ia + 1; if (bm_ia == 13'h1fff) bm_init <= 0; end
            if (run && !(rs == R_IDLE && !bm_init)) run_pend <= 1;
            if (as_ == A_IDLE && rs == R_IDLE && !bm_init) ra_pend <= 0;
            else if (ra_valid) ra_pend <= 1;

            // ================================================== lookahead, queues
            qs <= la; qv <= lact && la < 9'd384;
            if (lact) begin
                if (l_jump) begin
                    // every step the buffer holds or expects is one S4 reaches within two clocks
                    lexp <= ncom + 9'd2; la <= ncom + 9'd2; sbn <= 0;
                    if (ncom + 9'd2 > lskip) lskip <= ncom + 9'd2;
                end else begin
                    if (l_accept) begin
                        sbs[sbh ^ sbn[0]] <= qs; sba[sbh ^ sbn[0]] <= dsa_q; sbb[sbh ^ sbn[0]] <= dsb_q;
                        sbo[sbh ^ sbn[0]] <= o2q; sbk[sbh ^ sbn[0]] <= 5'(qs / 9'd12);
                        lexp <= lexp + 9'd1;
                        // the read in flight is lexp + 1 when streaming: ask for lexp + 2
                        la <= la == lexp + 9'd1 ? lexp + 9'd2 : lexp + 9'd1;
                    end else la <= la == lexp ? lexp + 9'd1 : lexp;   // lexp in flight, or ask again
                    if (l_go) sbh <= ~sbh;
                    sbn <= sbn + 2'(l_accept) - 2'(l_go);
                    if (l_go && l_behind && la1 + 9'd1 > lskip) lskip <= la1 + 9'd1;
                end
                if (l_load2) begin l2v <= 1; l2s <= la1; l2a <= l1_addr; end
                else if (l2v && ({1'b0, l2s} < {1'b0, ncom} + 10'd2 || pq_push)) l2v <= 0;
            end
            if (iwq_push) begin iwq[iwq_t] <= la1; iwq_t <= iwq_t + 1; end
            if (iwq_pop) iwq_h <= iwq_h + 1;
            iwq_n <= iwq_n + (iwq_push ? 4'd1 : 4'd0) - (iwq_pop ? 4'd1 : 4'd0);
            if (pq_push) begin
                pq_v[pq_t] <= 1; pq_pend[pq_t] <= 1; pq_step[pq_t] <= l2s; pq_addr[pq_t] <= l2a; pq_seq[pq_t] <= rd_issued;
                pq_t <= pq_t + 1;
            end
            if (pq_pop) begin pq_v[pq_h] <= 0; pq_h <= pq_h + 1; end
            pq_n <= pq_n + (PQB + 1)'(pq_push) - (PQB + 1)'(pq_pop);
`ifndef SYNTHESIS
            if (s4_hit && pq_addr[pq_h] != s4_rv_addr && v4 && adv && rs == R_EXEC)
                $display("swp30_meg: prefetched address %05x for step %0d, S4 %05x", pq_addr[pq_h], pc4, s4_rv_addr);
`endif
        end
    end
endmodule
