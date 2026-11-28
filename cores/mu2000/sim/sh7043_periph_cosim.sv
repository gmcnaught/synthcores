// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y2: the SH7043 peripheral HDL run beside S-MU2000's C++ peripherals inside the
// co-simulation (ref/sh2_cosim.cpp, MU2000_COSIM_PERIPH=1). Every operation the reference's
// peripheral sees (register read, register write, catch-up at internal_update, an interrupt
// raise, an IRQ line change, an interrupt taken) is applied here in the same order, one per
// clock, and the read values, interrupt raises and the INTC's request are compared.
// Simulation only. Units so far: CMT, INTC, MTU (channels 0, 1, 3).
module sh7043_periph_cosim (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        tick,
    input  logic        op_valid,
    input  logic [2:0]  op_kind,      // 0 read, 1 write, 2 catch-up, 3 raise, 4 IRQ line, 5 taken
    input  logic        op_at_now,
    input  logic [31:0] op_addr,      // the register's address (16-bit aligned, or the byte for op_size8)
    input  logic        op_size8,     // a byte op on an 8-bit register (MTU)
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    input  logic [7:0]  op_vec,
    input  logic [2:0]  op_line,
    input  logic        op_state,
    output logic [15:0] rdata,
    output logic [1:0]  cmt_irq,
    output logic        cmt_cu_after,
    output logic [47:0] cmt_next_event,
    output logic [5:0]  mtu_raise0, mtu_raise1, mtu_raise3,
    output logic [47:0] mtu_next_event,
    output logic signed [4:0] intc_level,
    output logic [7:0]  intc_vector
);
    wire cmt_sel  = op_addr[31:4] == 28'hffff83d;
    wire intc_sel = op_addr >= 32'hffff8348 && op_addr < 32'hffff835c;
    wire mtu_sel  = op_addr >= 32'hffff8200 && op_addr < 32'hffff8300;
    logic [15:0] cmt_rd, intc_rd, mtu_rd;
    sh7043_mtu mtu (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && mtu_sel))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_size8, .op_addr(op_addr[11:0]), .op_wdata, .op_wmask,
        .rdata(mtu_rd), .raise0(mtu_raise0), .raise1(mtu_raise1), .raise3(mtu_raise3), .next_event(mtu_next_event)
    );

    sh7043_cmt cmt (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && cmt_sel))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_off(op_addr[3:0]), .op_wdata, .op_wmask,
        .rdata(cmt_rd), .irq(cmt_irq), .cu_after(cmt_cu_after), .next_event(cmt_next_event)
    );
    sh7043_intc intc (
        .clk, .rst_n,
        .op_valid(op_valid && (op_kind >= 3'd3 || (op_kind < 3'd2 && intc_sel))), .op_kind,
        .op_off(5'(op_addr - 32'hffff8348)), .op_wdata, .op_wmask, .op_vec, .op_line, .op_state,
        .rdata(intc_rd), .level(intc_level), .vector(intc_vector)
    );
    assign rdata = intc_sel ? intc_rd : mtu_sel ? mtu_rd : cmt_rd;
endmodule
