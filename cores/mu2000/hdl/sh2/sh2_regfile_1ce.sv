// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: srg320's SH-2 register file (modules/srg320-sh/core/SH_regfile.sv, module SH2_regfile)
// with both write ports written on the CE clock, so the core runs with CE on every clock.
//
// The original writes port A on the CE clock and port B, latched, on the clock after. That
// needs CE low on at least every other clock (Y1: CE on every clock loses a port B write), so a
// 28 MHz CPU would need a 56 MHz clock with no spare clocks for memory stalls. Here both ports
// are written on the same edge; port B wins when both write the same register, as it did by
// writing one clock later. The reads, the order of the writes and the core's view are the
// same as before, with CE on every other clock or on every clock.
//
// Synthesis: a live-value table. Port A writes one pair of srg320's MLAB register RAMs
// (SH_regram, core/SH_mem.sv), port B another, and a 16-bit table records which port wrote
// each register last. PR and R0 stay in registers as in the original.
//
// This file replaces modules/srg320-sh/core/SH_regfile.sv in the MU2000's file lists (same
// module name and ports); srg320's tree is unchanged.
module SH2_regfile (
	input             CLK,
	input             RST_N,
	input             CE,
	input             EN,

	input       [4:0] WA_ADDR,
	input      [31:0] WA_D,
	input             WAE,
	input       [4:0] WB_ADDR,
	input      [31:0] WB_D,
	input             WBE,

	input       [4:0] RA_ADDR,
	output     [31:0] RA_Q,
	input       [4:0] RB_ADDR,
	output     [31:0] RB_Q,
	output     [31:0] R0_Q
);
	wire wa = WAE && CE && EN;
	wire wb = WBE && CE && EN;

	// R0 (read on its own port by the core), in a register: port B wins a same-clock write
	bit [31:0] GR0;
	always @(posedge CLK or negedge RST_N) begin
		if (!RST_N) GR0 <= '0;
		else if (wb && WB_ADDR == 5'd0) GR0 <= WB_D;
		else if (wa && WA_ADDR == 5'd0) GR0 <= WA_D;
	end
	assign R0_Q = GR0;

	// synopsys translate_off
	`define SIM_1CE
	// synopsys translate_on

`ifdef SIM_1CE
	// Simulation: one array (the benches set its start values through GR), R0-R15 and PR
	reg [31:0] GR[16+1];
	always @(posedge CLK or negedge RST_N) begin
		if (!RST_N) begin
			GR <= '{'h01234567,'h11111111,'h89ABCDEF,'h11111111,'0,'0,'0,'0,'0,'0,'0,'0,'0,'0,'0,'0,'0};
		end else begin
			if (wa && !(wb && WB_ADDR == WA_ADDR)) GR[WA_ADDR] <= WA_D;
			if (wb) GR[WB_ADDR] <= WB_D;
		end
	end
	assign RA_Q = GR[RA_ADDR];
	assign RB_Q = GR[RB_ADDR];
`else
	bit [31:0] PR;
	always @(posedge CLK or negedge RST_N) begin
		if (!RST_N) PR <= '0;
		else if (wb && WB_ADDR[4]) PR <= WB_D;
		else if (wa && WA_ADDR[4]) PR <= WA_D;
	end

	// lvt[r]: 1 when port B wrote R[r] last
	bit [15:0] lvt;
	always @(posedge CLK or negedge RST_N) begin
		if (!RST_N) lvt <= '0;
		else begin
			if (wa && !WA_ADDR[4]) lvt[WA_ADDR[3:0]] <= 1'b0;
			if (wb && !WB_ADDR[4]) lvt[WB_ADDR[3:0]] <= 1'b1;
		end
	end
	wire wea = wa && !WA_ADDR[4] && !(wb && WB_ADDR == WA_ADDR);
	wire web = wb && !WB_ADDR[4];
	bit [31:0] a_ra, a_rb, b_ra, b_rb;
	SH_regram ramAA(.clock(CLK), .wraddress(WA_ADDR[3:0]), .data(WA_D), .wren(wea), .rdaddress(RA_ADDR[3:0]), .q(a_ra));
	SH_regram ramAB(.clock(CLK), .wraddress(WA_ADDR[3:0]), .data(WA_D), .wren(wea), .rdaddress(RB_ADDR[3:0]), .q(a_rb));
	SH_regram ramBA(.clock(CLK), .wraddress(WB_ADDR[3:0]), .data(WB_D), .wren(web), .rdaddress(RA_ADDR[3:0]), .q(b_ra));
	SH_regram ramBB(.clock(CLK), .wraddress(WB_ADDR[3:0]), .data(WB_D), .wren(web), .rdaddress(RB_ADDR[3:0]), .q(b_rb));
	assign RA_Q = RA_ADDR[4] ? PR : lvt[RA_ADDR[3:0]] ? b_ra : a_ra;
	assign RB_Q = RB_ADDR[4] ? PR : lvt[RB_ADDR[3:0]] ? b_rb : a_rb;
`endif
endmodule
