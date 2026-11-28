// SPDX-License-Identifier: GPL-2.0-or-later
// Yamaha SWP30: voice record and helper functions of the AWM2 block (swp30.sv).
// Written from S-MU2000's swp30.cpp (BSD-3-Clause, Olivier Galibert and tarboh; NOTICE).
package swp30_pkg;

    // One voice: the registers the CPU writes and the running state of the streaming, filter,
    // IIR, envelope, LFO and pitch-EG blocks. Field order is the bench's (sim/swp30_bench.cpp,
    // VFIELDS): first field most significant.
    typedef struct packed {
        // registers
        logic [15:0] f1a, lvl1, f2a, lvl2, fb;          // 00-04
        logic [15:0] lfo_amp, attack, decay1, decay2;    // 05-08
        logic [15:0] rel_glo, lfo_tsp, peg_rate;         // 09-0b
        logic [15:0] pitch_off, pitch;                   // 10-11
        logic [31:0] start, loop, address;               // 12-17
        logic [15:0] ia00, ia01, ib0, ia10, ia11, ib1;   // 24, 20, 22, 2a, 28, 26
        // streaming block
        logic [31:0] pos, pos_dec;
        logic [15:0] ds0, ds1, ds2, ds3;
        logic [31:0] dpcm_pos, dpcm_delta;
        logic        first_smp, ft_active, done;
        logic [15:0] last_smp;
        // filter block
        logic [31:0] p1_1, p1_2;
        logic [15:0] p2;
        logic [31:0] f1_x1, f1_x2, f1_y0, f1_y1, f1_h, f1_b, f1_l, f1_n;
        logic [31:0] f2_x1, f2_x2, f2_y0, f2_y1, f2_h, f2_b, f2_l, f2_n;
        logic [31:0] fcur, fcur2;
        // IIR block
        logic [31:0] hx0, hy0, hx1, hy1;
        // envelope, LFO, pitch EG
        logic [15:0] env_level;
        logic [1:0]  env_mode;
        logic [17:0] lfo_counter;
        logic [11:0] lfo_state;
        logic [31:0] peg_cur;
        logic        peg_reached;
    } voice_t;

    localparam logic [1:0] ATTACK = 2'd0, DECAY1 = 2'd1, DECAY2 = 2'd2, RELEASE = 2'd3;

    function automatic logic signed [31:0] sext14(input logic [15:0] v);
        return {{18{v[13]}}, v[13:0]};
    endfunction

    // envelope_block::level_step: the per-sample step for a speed (signed; the pitch EG passes
    // down to -16) and the sample counter
    function automatic logic [6:0] level_step(input logic signed [31:0] level, input logic [31:0] sc);
        logic signed [31:0] k0;
        logic [2:0] k1;
        logic [7:0] mx8;
        logic [15:0] mx16;
        logic [4:0] sh;
        logic [31:0] mask;
        k0 = level >>> 3;
        k1 = level[2:0];
        if (level >= 32'sh78) return 7'h7f;
        if (level >= 32'sh48) begin
            case (k1)
                3'd0: mx8 = 8'h00; 3'd1: mx8 = 8'h20; 3'd2: mx8 = 8'h44; 3'd3: mx8 = 8'ha2;
                3'd4: mx8 = 8'h55; 3'd5: mx8 = 8'h75; 3'd6: mx8 = 8'hee; default: mx8 = 8'hfe;
            endcase
            // k0 - 9 in 0..5: a = (4 << k) - 1, b = (2 << k) - 1
            return mx8[sc[2:0]] ? 7'((32'd4 << (k0 - 9)) - 1) : 7'((32'd2 << (k0 - 9)) - 1);
        end
        if (level >= 32'sh40) begin
            if (sc[0]) return 7'd1;
            case (k1)
                3'd0: mx8 = 8'h00; 3'd1: mx8 = 8'h01; 3'd2: mx8 = 8'h22; 3'd3: mx8 = 8'ha8;
                3'd4: mx8 = 8'h55; 3'd5: mx8 = 8'hab; 3'd6: mx8 = 8'h77; default: mx8 = 8'hfd;
            endcase
            return {6'd0, mx8[sc[3:1]]};
        end
        sh = 5'(8 - k0);                 // 1..10 (level -16..0x3f)
        mask = (32'd1 << sh) - 1;
        if ((sc & mask) != 0) return 7'd0;
        case (k1)
            3'd0: mx16 = 16'h5555; 3'd1: mx16 = 16'h5557; 3'd2: mx16 = 16'h5757; 3'd3: mx16 = 16'h5777;
            3'd4: mx16 = 16'h7777; 3'd5: mx16 = 16'h777f; 3'd6: mx16 = 16'h7f7f; default: mx16 = 16'h7fff;
        endcase
        return {6'd0, mx16[4'(sc >> sh)]};
    endfunction

    // filter_block::filter_p1: (0x101 + a.m) << a.e, a fp 3.8
    function automatic logic [31:0] filter_p1(input logic [31:0] a);
        return (32'h101 + {24'd0, a[7:0]}) << a[10:8];
    endfunction

    // filter_block::filter_2_target
    function automatic logic signed [31:0] filter_2_target(input logic [15:0] a);
        return (a[10:0] != 0) ? {5'd0, a[10:0], 16'd0} : -32'sh8000000;
    endfunction

    // x * k for a 4-bit k, 32-bit wrap, as shifts and adds (no DSP block for a 4-bit factor)
    function automatic logic [31:0] mul4(input logic [31:0] x, input logic [3:0] k);
        return (k[0] ? x : 32'd0) + (k[1] ? x << 1 : 32'd0) + (k[2] ? x << 2 : 32'd0) + (k[3] ? x << 3 : 32'd0);
    endfunction

    // filter_block::volume_apply: 4.4 attenuation on a 16.6 sample (32-bit wrap, as the reference)
    function automatic logic [31:0] fvol(input logic [7:0] level, input logic [31:0] s);
        logic [31:0] t;
        if (level == 8'hff) return 32'd0;
        t = (s << 5) - mul4(s, level[3:0]);
        return 32'($signed(t) >>> (level[7:4] + 5));
    endfunction

    // lfo_block::tri_state
    function automatic logic [11:0] tri_state(input logic [17:0] counter);
        logic [17:0] c;
        c = counter + 18'h10000;
        return c[17] ? (~c[16:5]) & 12'hffe : c[16:5] & 12'hffe;
    endfunction

    // the per-chip random sequence (swp30_device::rand)
    function automatic logic [31:0] rand_next(input logic [31:0] seed);
        return 32'd1664525 * seed + 32'd1013904223;
    endfunction
    function automatic logic [31:0] rand_val(input logic [31:0] seed);
        return {seed[15:0], seed[31:16]};
    endfunction

endpackage
