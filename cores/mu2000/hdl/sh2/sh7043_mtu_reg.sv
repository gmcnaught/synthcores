// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: an MTU channel as registers only, for a channel the firmware never observes counting
// (Y2 survey of v2.01: channel 1 runs with no interrupt enabled and its TCNT and TSR never read;
// channel 3 is set up and never started). Reads and writes give what sh7043_mtu_ch.sv gives as
// long as the channel's count is not seen: no interrupt enable (TIER bits 0-4) is ever set, and
// TCNT and TSR are not read once the channel has run. `trim` flags an operation outside that (the
// full channel would differ from here on), for the core's unknown-access report.
module sh7043_mtu_reg #(
    parameter logic [7:0] TIER_MASK = 8'h60
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        op_valid,
    input  logic [3:0]  op_kind,     // 0 read, 1 write, 2 catch-up, 3 enable
    input  logic [3:0]  op_reg,      // 0 TCR, 1 TMDR, 2 TIOR, 3 TIER, 4 TSR, 5 TCNT, 8-11 TGRA-D
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    input  logic        op_enable,
    output logic [15:0] rdata,
    output logic        trim
);
    logic [7:0]  tcr, tmdr, tior, tier, tsr;
    logic [15:0] tcnt, tgr0, tgr1, tgr2, tgr3;
    logic        ran;                // the channel has been started

    always_comb begin
        case (op_reg)
            4'd0: rdata = {8'h0, tcr};
            4'd1: rdata = {8'h0, tmdr};
            4'd2: rdata = {8'h0, tior};
            4'd3: rdata = {8'h0, tier};
            4'd4: rdata = {8'h0, tsr};
            4'd5: rdata = (tmdr[3:0] != 4'h0) ? 16'h0 : tcnt;
            4'd8: rdata = tgr0;
            4'd9: rdata = tgr1;
            4'd10: rdata = tgr2;
            4'd11: rdata = tgr3;
            default: rdata = 16'h0;
        endcase
        // an interrupt enable matters only while the channel runs (a stopped channel has no event)
        trim = op_valid && (
            (op_kind == 4'd0 && (op_reg == 4'd4 || op_reg == 4'd5) && ran) ||
            (op_kind == 4'd1 && op_reg == 4'd3 && |op_wdata[4:0] && ran) ||
            (op_kind == 4'd3 && op_enable && |tier[4:0]));
    end

    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            tcr <= 8'h0; tmdr <= 8'hc0; tior <= 8'h0; tier <= 8'h40 & TIER_MASK; tsr <= 8'hc0;
            tcnt <= 16'h0; tgr0 <= 16'hffff; tgr1 <= 16'hffff; tgr2 <= 16'hffff; tgr3 <= 16'hffff;
            ran <= 1'b0;
        end else if (op_valid)
            case (op_kind)
                4'd1: case (op_reg)
                    4'd0: tcr <= op_wdata[7:0];
                    4'd1: tmdr <= op_wdata[7:0];
                    4'd2: tior <= op_wdata[7:0];
                    4'd3: tier <= op_wdata[7:0];
                    4'd4: tsr <= (op_wdata[7:0] & 8'h80) | (tsr & ~op_wdata[7:0] & 8'h7f);
                    4'd5: tcnt <= (tcnt & ~op_wmask) | (op_wdata & op_wmask);
                    4'd8: tgr0 <= (tgr0 & ~op_wmask) | (op_wdata & op_wmask);
                    4'd9: tgr1 <= (tgr1 & ~op_wmask) | (op_wdata & op_wmask);
                    4'd10: tgr2 <= (tgr2 & ~op_wmask) | (op_wdata & op_wmask);
                    4'd11: tgr3 <= (tgr3 & ~op_wmask) | (op_wdata & op_wmask);
                    default: ;
                endcase
                4'd3: if (op_enable) ran <= 1'b1;
                default: ;
            endcase
endmodule
