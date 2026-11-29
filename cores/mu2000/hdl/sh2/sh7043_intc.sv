// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the SH7043's interrupt controller (INTC, hardware manual section 6) as the reference
// models it (S-MU2000 src/mame/cpu/sh_intc.cpp, BSD-3-Clause, Olivier Galibert and tarboh):
// an on-chip source raises its vector as pending (cleared when the CPU takes it); IRQ0-7 are
// level (ICR bit 7-n = 0: pending while the line is high, kept on taking while it is still high)
// or falling edge (bit = 1: pending on assertion until taken); the request is the pending vector
// with the highest IPRA-H level (lowest vector on a tie), level 0 included, -1 when none.
// The register layout follows srg320's SH7034 INTC (modules/srg320-sh/SH7034/INTC.sv) with the
// SH7043's eight IPRs, its slot table (manual table 6.3) and ISR.
//
// Operations, one per clock (op_valid): 0 register read, 1 register write (16-bit with a mask),
// 3 raise(op_vec), 4 IRQ line op_line set to op_state, 5 taken(op_vec).
// The on-chip units' raises (hw_raise, vectors 64-159) and the IRQ lines driven by HDL devices
// (hw_line where hw_line_en) are taken every clock as well, after that clock's operation.
module sh7043_intc (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        op_valid,
    input  logic [2:0]  op_kind,
    input  logic [4:0]  op_off,      // register offset from FFFF8348 (even): IPRA 0 .. IPRH E, ICR 10, ISR 12
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    input  logic [7:0]  op_vec,
    input  logic [2:0]  op_line,
    input  logic        op_state,
    input  logic [95:0] hw_raise,    // vectors 64-159 raised this clock by the on-chip units
    input  logic [7:0]  hw_line,     // IRQ0-7 levels from HDL devices
    input  logic [7:0]  hw_line_en,  // which IRQ lines hw_line drives
    output logic [15:0] rdata,
    output logic signed [4:0] level, // the request: -1 none
    output logic [7:0]  vector
);
    logic [15:0] ipr [8];
    logic [15:0] icr, isr;
    logic [7:0]  lines;
    logic [95:0] pend;               // vectors 64-159

    // IPR slot of a vector (the reference's pribit table): IRQ0-7 one slot each, then four vectors
    // to a slot
    function automatic [4:0] slot_of(input logic [7:0] v);
        if (v < 8'd72) return 5'(v - 8'd64);
        return 5'd8 + 5'((v - 8'd72) >> 2);
    endfunction

    always_comb begin
        logic signed [4:0] best;
        logic [7:0] bv;
        best = -5'sd1; bv = 8'd0;
        for (int i = 0; i < 96; i++) begin
            if (pend[i]) begin
                logic [4:0] sl;
                logic [3:0] lv;
                sl = slot_of(8'(64 + i));
                lv = 4'(ipr[sl[4:2]] >> (12 - 4 * sl[1:0]));
                if ($signed({1'b0, lv}) > best) begin best = $signed({1'b0, lv}); bv = 8'(64 + i); end
            end
        end
        level = best;
        vector = bv;
    end

    always_comb begin
        rdata = 16'h0;
        if (op_off < 5'h10) rdata = ipr[op_off[3:1]];
        else if (op_off == 5'h10) rdata = icr;
        else if (op_off == 5'h12) rdata = isr;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < 8; i++) ipr[i] <= 16'h0;
            icr <= 16'h0; isr <= 16'h0; lines <= 8'h0; pend <= '0;
        end else begin
            logic [7:0]  ln;
            logic [95:0] pd;
            logic [15:0] ic;
            ln = lines; pd = pend; ic = icr;
            if (op_valid) begin
                case (op_kind)
                    3'd1: begin
                        if (op_off < 5'h10) ipr[op_off[3:1]] <= (ipr[op_off[3:1]] & ~op_wmask) | (op_wdata & op_wmask);
                        else if (op_off == 5'h10) ic = (icr & ~op_wmask) | (op_wdata & op_wmask);
                        else if (op_off == 5'h12) isr <= (isr & ~op_wmask) | (op_wdata & op_wmask);
                    end
                    3'd3: if (op_vec >= 8'd64 && op_vec < 8'd160) pd[op_vec - 8'd64] = 1'b1;
                    3'd4: if (ln[op_line] != op_state) begin
                        ln[op_line] = op_state;
                        if (!ic[7 - op_line]) pd[op_line] = op_state;      // level
                        else if (op_state) pd[op_line] = 1'b1;             // falling edge
                    end
                    3'd5: begin
                        // a level IRQ still asserted stays pending
                        if (op_vec < 8'd64 || op_vec >= 8'd72 || ic[7 - op_vec[2:0]] || !ln[op_vec[2:0]])
                            if (op_vec >= 8'd64 && op_vec < 8'd160) pd[op_vec - 8'd64] = 1'b0;
                    end
                    default: ;
                endcase
            end
            pd = pd | hw_raise;
            for (int i = 0; i < 8; i++)
                if (hw_line_en[i] && ln[i] != hw_line[i]) begin
                    ln[i] = hw_line[i];
                    if (!ic[7 - i]) pd[i] = hw_line[i];
                    else if (hw_line[i]) pd[i] = 1'b1;
                end
            lines <= ln; pend <= pd; icr <= ic;
        end
    end
endmodule
