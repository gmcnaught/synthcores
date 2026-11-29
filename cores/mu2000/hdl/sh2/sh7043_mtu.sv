// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the SH7043's MTU (hardware manual section 12) as the reference models it (S-MU2000
// src/mame/cpu/sh_mtu.cpp): channels 0, 1 and 3 (sh7043_mtu_ch.sv) and the common registers
// (TSTR, TSYR, TOER, TOCR, TGCR, TCDR, TDDR, TCNTS, TCBR as plain storage). Channels 2 and 4 are
// not built: the firmware never uses them (Y2 survey). Register operations are the reference's
// handler calls: a byte op for an 8-bit register, a 16-bit op with a mask for a 16-bit one (the
// bus side splits a word access to a pair of 8-bit registers into two byte ops, high byte first,
// as the reference's map does). FULL: per channel (0, 1, 3), the full channel or registers only
// (sh7043_mtu_reg.sv, for a channel whose count the firmware never sees; trim flags otherwise).
module sh7043_mtu #(
    parameter logic [2:0] FULL = 3'b111
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        tick,
    input  logic        op_valid,
    input  logic [1:0]  op_kind,     // 0 read, 1 write, 2 catch-up
    input  logic        op_at_now,
    input  logic        op_size8,
    input  logic [11:0] op_addr,     // address - FFFF8000
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    output logic [15:0] rdata,
    output logic [5:0]  raise0, raise1, raise3,
    output logic [47:0] next_event,
    output logic        req,         // a channel's write asks for the CPU's internal_update
    output logic        busy,        // a channel's event recalculation is running
    output logic        trim         // a registers-only channel saw an operation it cannot answer
);
    logic [7:0]  tstr, tsyr, toer, tocr, tgcr;
    logic [15:0] tcdr, tddr, tcnts, tcbr;

    // channel register of an address: {valid, channel 0/1/3 as 0/1/2, register}
    function automatic logic [6:0] chreg(input logic [11:0] a, input logic size8);
        logic [1:0] ch;
        logic [3:0] r;
        logic ok;
        ok = 1'b1; ch = 2'd0; r = 4'd0;
        if (a[11:4] == 8'h26 || a[11:4] == 8'h28) begin
            ch = a[11:4] == 8'h26 ? 2'd0 : 2'd1;
            case (a[3:0])
                4'h0: r = 4'd0; 4'h1: r = 4'd1; 4'h2, 4'h3: r = 4'd2; 4'h4: r = 4'd3; 4'h5: r = 4'd4;
                4'h6: r = 4'd5; 4'h8: r = 4'd8; 4'ha: r = 4'd9;
                4'hc: begin r = 4'd10; ok = a[11:4] == 8'h26; end
                4'he: begin r = 4'd11; ok = a[11:4] == 8'h26; end
                default: ok = 1'b0;
            endcase
        end else begin
            ch = 2'd2;
            case (a)
                12'h200: r = 4'd0; 12'h202: r = 4'd1; 12'h204, 12'h205: r = 4'd2; 12'h208: r = 4'd3;
                12'h22c: r = 4'd4; 12'h210: r = 4'd5; 12'h218: r = 4'd8; 12'h21a: r = 4'd9;
                12'h224: r = 4'd10; 12'h226: r = 4'd11;
                default: ok = 1'b0;
            endcase
        end
        return {ok, ch, r};
    endfunction

    wire [6:0] cr = chreg(op_addr, op_size8);
    wire cr_ok = cr[6];
    wire is_tstr = op_addr == 12'h240 && op_size8;
    wire chan_op = op_valid && op_kind < 2'd2 && cr_ok;
    wire tstr_w = op_valid && op_kind == 2'd1 && is_tstr;
    wire cu = op_valid && op_kind == 2'd2;
    logic [7:0] tstr_n;
    always_comb tstr_n = op_wdata[7:0];

    logic [15:0] rd [3];
    logic [47:0] ev [3];
    logic [5:0]  rs [3];
    logic [2:0]  rq, bz, tr;
    assign trim = |tr;
    assign busy = |bz || |bz_d;
    genvar g;
    generate
    for (g = 0; g < 3; g++) begin : ch
        localparam int TG = g == 1 ? 2 : 4;
        localparam logic [7:0] TM = g == 1 ? 8'h4c : 8'h60;
        localparam logic [7:0] IB = g == 0 ? 8'd88 : g == 1 ? 8'd96 : 8'd112;
        localparam logic [3:0] C4 = g == 2 ? 4'd8 : 4'd15;
        localparam logic [3:0] C5 = g == 2 ? 4'd10 : 4'd15;
        localparam logic [3:0] C6 = g == 1 ? 4'd8 : 4'd15;
        if (FULL[g]) begin : f
            sh7043_mtu_ch #(.TGRS(TG), .TIER_MASK(TM), .IRQ_BASE(IB),
                            .CT0(0), .CT1(2), .CT2(4), .CT3(6), .CT4(C4), .CT5(C5), .CT6(C6), .CT7(4'd15)) u (
                .clk, .rst_n, .now, .tick,
                .op_valid((chan_op && cr[5:4] == 2'(g)) || cu || tstr_w),
                .op_kind(tstr_w ? 4'd3 : cu ? 4'd2 : {2'b00, op_kind}),
                .op_at_now, .op_reg(cr[3:0]), .op_wdata, .op_wmask,
                .op_enable(g == 0 ? tstr_n[0] : g == 1 ? tstr_n[1] : tstr_n[6]),
                .rdata(rd[g]), .raise(rs[g]), .event_time(ev[g]), .req(rq[g]), .busy(bz[g])
            );
            assign tr[g] = 1'b0;
        end else begin : r
            sh7043_mtu_reg #(.TIER_MASK(TM)) u (
                .clk, .rst_n,
                .op_valid((chan_op && cr[5:4] == 2'(g)) || cu || tstr_w),
                .op_kind(tstr_w ? 4'd3 : cu ? 4'd2 : {2'b00, op_kind}),
                .op_reg(cr[3:0]), .op_wdata, .op_wmask,
                .op_enable(g == 0 ? tstr_n[0] : g == 1 ? tstr_n[1] : tstr_n[6]),
                .rdata(rd[g]), .trim(tr[g])
            );
            assign rs[g] = 6'b0; assign ev[g] = 48'd0; assign rq[g] = 1'b0; assign bz[g] = 1'b0;
        end
    end
    endgenerate
    assign req = |rq;
    assign raise0 = rs[0];
    assign raise1 = rs[1];
    assign raise3 = rs[2];

    always_comb begin
        rdata = 16'h0;
        if (cr_ok) rdata = rd[cr[5:4]];
        else case (op_addr)
            12'h240: rdata = {8'h0, tstr};
            12'h241: rdata = {8'h0, tsyr};
            12'h20a: rdata = {8'h0, toer};
            12'h20b: rdata = {8'h0, tocr};
            12'h20d: rdata = {8'h0, tgcr};
            12'h214: rdata = tcdr;
            12'h216: rdata = tddr;
            12'h220: rdata = tcnts;
            12'h222: rdata = tcbr;
            default: rdata = 16'h0;
        endcase
    end

    // the channels' earliest event in two registered steps (busy covers the two clocks after a
    // channel's change)
    function automatic logic [47:0] earliest(input logic [47:0] a, input logic [47:0] b);
        if (a == 48'd0) return b;
        if (b == 48'd0) return a;
        return a < b ? a : b;
    endfunction
    logic [47:0] e01, e2;
    logic [1:0]  bz_d;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin next_event <= 48'd0; e01 <= 48'd0; e2 <= 48'd0; bz_d <= 2'b00; end
        else begin
            e01 <= earliest(ev[0], ev[1]);
            e2 <= ev[2];
            next_event <= earliest(e01, e2);
            bz_d <= {bz_d[0], |bz};
        end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tstr <= 8'h0; tsyr <= 8'h0; toer <= 8'hc0; tocr <= 8'h0; tgcr <= 8'h80;
            tcdr <= 16'hffff; tddr <= 16'hffff; tcnts <= 16'h0; tcbr <= 16'hffff;
        end else if (op_valid && op_kind == 2'd1 && !cr_ok) begin
            case (op_addr)
                12'h240: tstr <= op_wdata[7:0];
                12'h241: tsyr <= op_wdata[7:0];
                12'h20a: toer <= op_wdata[7:0];
                12'h20b: tocr <= op_wdata[7:0];
                12'h20d: tgcr <= op_wdata[7:0];
                12'h214: tcdr <= (tcdr & ~op_wmask) | (op_wdata & op_wmask);
                12'h216: tddr <= (tddr & ~op_wmask) | (op_wdata & op_wmask);
                12'h220: tcnts <= (tcnts & ~op_wmask) | (op_wdata & op_wmask);
                12'h222: tcbr <= (tcbr & ~op_wmask) | (op_wdata & op_wmask);
                default: ;
            endcase
        end
    end
endmodule
