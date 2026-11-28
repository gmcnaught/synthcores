// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y2: the SH7043 peripheral HDL run beside S-MU2000's C++ peripherals inside the
// co-simulation (ref/sh2_cosim.cpp, MU2000_COSIM_PERIPH=1). Every operation the reference's
// peripheral sees (register read, register write, catch-up at internal_update) is applied here
// in the same order, one per clock, and the read values and interrupt raises are compared.
// Simulation only. Peripherals so far: the CMT.
module sh7043_periph_cosim (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        tick,
    input  logic        op_valid,
    input  logic [1:0]  op_kind,      // 0 read, 1 write, 2 catch-up
    input  logic        op_at_now,
    input  logic [31:0] op_addr,      // the register's address (16-bit aligned for the CMT)
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    output logic [15:0] rdata,
    output logic [1:0]  cmt_irq,
    output logic        cmt_cu_after,
    output logic [47:0] cmt_next_event
);
    wire cmt_sel = op_addr[31:4] == 28'hffff83d;
    sh7043_cmt cmt (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 2'd2 || cmt_sel)), .op_kind, .op_at_now,
        .op_off(op_addr[3:0]), .op_wdata, .op_wmask,
        .rdata, .irq(cmt_irq), .cu_after(cmt_cu_after), .next_event(cmt_next_event)
    );
endmodule
