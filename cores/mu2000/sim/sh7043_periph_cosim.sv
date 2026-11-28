// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y2: the SH7043 peripheral HDL run beside S-MU2000's C++ peripherals inside the
// co-simulation (ref/sh2_cosim.cpp, MU2000_COSIM_PERIPH=1). Every operation the reference's
// peripheral sees (register read, register write, catch-up at internal_update, an interrupt
// raise, an IRQ line change, an interrupt taken) is applied here in the same order, one per
// clock, and the read values, interrupt raises and the INTC's request are compared.
// Simulation only. Units so far: CMT, INTC, MTU (channels 0, 1, 3), SCI0/SCI1, the A/D pair, ports A/E + PFC, BSC
// (op kind 7: the cost of a bus access starting now, op_wmask[2:0] its size, op_state a write).
module sh7043_periph_cosim (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        tick,
    input  logic        x_op_valid,
    input  logic [2:0]  x_op_kind,      // 0 read, 1 write, 2 catch-up, 3 raise, 4 IRQ line, 5 taken, 6 SCI rx line, 7 bus cost
    input  logic        x_op_at_now,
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
    output logic [7:0]  intc_vector,
    output logic [3:0]  sci_raise0, sci_raise1,   // ERI, RXI, TXI, TEI raised by this operation
    output logic [1:0]  sci_txd,
    output logic [47:0] sci_next_event0, sci_next_event1,
    output logic [31:0] sci_dbg0, sci_dbg1,
    input  logic [79:0] adc_in,                    // AN0-AN7, 10 bits each (the board's inputs)
    output logic [1:0]  adc_raise,                 // ADI0, ADI1
    output logic [47:0] adc_next_event0, adc_next_event1,
    input  logic [31:0] port_ext_a,                // the pins as the reference's board last returned them
    input  logic [15:0] port_ext_e,
    output logic [31:0] port_a_dr, port_a_io,
    output logic [15:0] port_e_dr, port_e_io,
    output logic [31:0] port_pfc,
    output logic [31:0] bsc_cost,
    output logic [31:0] bsc_n_refresh,
    // the board's I/O (hdl/mu2000_board_io.sv) on its own operation channel
    input  logic        brd_valid,
    input  logic [1:0]  brd_kind,
    input  logic [23:0] brd_addr,
    input  logic [15:0] brd_data,
    output logic [15:0] brd_rdata,
    output logic [15:0] brd_leds,
    // the scheduler (MU2000_COSIM_SCHED): sched_step clocks carry its catch-ups instead of the
    // reference's (which the harness then does not send)
    input  logic        sched_step,
    input  logic        sched_top,
    output logic        sched_busy,
    output logic [47:0] sched_event_time,
    // the SCI4 (hdl/mu2000_sci4.sv) on its own operation channel
    input  logic        s4_valid,
    input  logic [1:0]  s4_kind,
    input  logic [5:0]  s4_off,
    input  logic [7:0]  s4_data,
    output logic [7:0]  s4_rdata,
    output logic [3:0]  s4_irq,
    output logic        s4_due
);
    mu2000_sci4 sci4 (
        .clk, .rst_n, .now, .op_valid(s4_valid), .op_kind(s4_kind), .op_off(s4_off), .op_data(s4_data),
        .rdata(s4_rdata), .irq(s4_irq), .timers_due(s4_due)
    );
    // the units' operation: the harness's, or the scheduler's catch-up on a step clock
    logic       sched_cu, sched_cu_at_now;
    wire        op_valid  = sched_step ? sched_cu : x_op_valid;
    wire  [2:0] op_kind   = sched_step ? 3'd2 : x_op_kind;
    wire        op_at_now = sched_step ? sched_cu_at_now : x_op_at_now;
    logic       mtu_req, sci_req0, sci_req1, adc_req0, adc_req1;
    sh7043_sched sched (
        .clk, .rst_n, .now, .step(sched_step), .top(sched_top),
        .req(!sched_step && (cmt_cu_after || mtu_req || sci_req0 || sci_req1 || adc_req0 || adc_req1)),
        .ev_cmt(cmt_next_event), .ev_mtu(mtu_next_event), .ev_sci0(sci_next_event0), .ev_sci1(sci_next_event1),
        .ev_adc0(adc_next_event0), .ev_adc1(adc_next_event1),
        .cu_valid(sched_cu), .cu_at_now(sched_cu_at_now), .busy(sched_busy), .event_time(sched_event_time)
    );
    mu2000_board_io board (
        .clk, .rst_n, .now, .op_valid(brd_valid), .op_kind(brd_kind), .op_addr(brd_addr), .op_data(brd_data),
        .keys(48'hffffffffffff), .rdata(brd_rdata), .leds(brd_leds), .d80()
    );
    wire cmt_sel  = op_addr[31:4] == 28'hffff83d;
    wire intc_sel = op_addr >= 32'hffff8348 && op_addr < 32'hffff835c;
    wire mtu_sel  = op_addr >= 32'hffff8200 && op_addr < 32'hffff8300;
    logic [15:0] cmt_rd, intc_rd, mtu_rd;
    // SCI0 FFFF81A0-81A5, SCI1 FFFF81B0-81B5: 8-bit registers, byte operations (op_size8)
    wire sci_sel  = op_addr[31:5] == 27'h7fffc0d && op_addr[3:0] < 4'h6;
    logic [7:0] sci_rd0, sci_rd1;
    // A/D (die A): ADDR FFFF8400-840F (unit 0: 8400-8407, unit 1: 8408-840F; 16-bit), ADCSR0/1
    // FFFF8410/8411 and ADCR0/1 8412/8413 (8-bit, byte operations)
    wire adc_sel  = op_addr[31:5] == 27'h7fffc20 && op_addr[4:0] < 5'h14;
    wire adc_unit = op_addr[4] ? op_addr[0] : op_addr[3];
    wire [2:0] adc_reg = op_addr[4] ? (op_addr[1] ? 3'd5 : 3'd4) : {1'b0, op_addr[2:1]};
    logic [15:0] adc_rd0, adc_rd1;
    // ports A/E and the PFC: FFFF8380-FFFF83C9
    wire port_sel = op_addr >= 32'hffff8380 && op_addr < 32'hffff83ca;
    logic [15:0] port_rd;
    // BSC: FFFF8620-FFFF8631
    wire bsc_sel = op_addr >= 32'hffff8620 && op_addr < 32'hffff8632;
    logic [15:0] bsc_rd;
    sh7043_bsc bsc (
        .clk, .rst_n, .now, .op_valid(op_valid && ((op_kind < 3'd2 && bsc_sel) || op_kind == 3'd7)), .op_kind,
        .op_addr, .op_wdata, .op_wmask, .op_size(op_wmask[2:0]), .op_write(op_state),
        .rdata(bsc_rd), .cost(bsc_cost), .n_refresh(bsc_n_refresh)
    );
    sh7043_port port (
        .clk, .rst_n, .op_valid(op_valid && op_kind < 3'd2 && port_sel), .op_kind(op_kind[0]),
        .op_off(8'(op_addr - 32'hffff8380)), .op_wdata, .op_wmask, .ext_a(port_ext_a), .ext_e(port_ext_e),
        .rdata(port_rd), .a_dr(port_a_dr), .a_io(port_a_io), .e_dr(port_e_dr), .e_io(port_e_io), .pfc_ah_al_hi(port_pfc)
    );
    sh7043_adc_ms adc0 (
        .clk, .rst_n, .now,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && adc_sel && !adc_unit))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_reg(adc_reg), .op_wdata(op_wdata[7:0]), .an(adc_in[39:0]),
        .rdata(adc_rd0), .raise(adc_raise[0]), .next_event(adc_next_event0), .req(adc_req0)
    );
    sh7043_adc_ms adc1 (
        .clk, .rst_n, .now,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && adc_sel && adc_unit))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_reg(adc_reg), .op_wdata(op_wdata[7:0]), .an(adc_in[79:40]),
        .rdata(adc_rd1), .raise(adc_raise[1]), .next_event(adc_next_event1), .req(adc_req1)
    );
    sh7043_sci_ch sci0 (
        .clk, .rst_n, .now,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && sci_sel && !op_addr[4]) || (op_kind == 3'd6 && op_line == 3'd0))),
        .op_kind, .op_at_now, .op_off(op_addr[2:0]), .op_wdata(op_wdata[7:0]), .op_rx(op_state),
        .rdata(sci_rd0), .raise(sci_raise0), .txd(sci_txd[0]), .next_event(sci_next_event0), .req(sci_req0), .dbg(sci_dbg0)
    );
    sh7043_sci_ch sci1 (
        .clk, .rst_n, .now,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && sci_sel && op_addr[4]) || (op_kind == 3'd6 && op_line == 3'd1))),
        .op_kind, .op_at_now, .op_off(op_addr[2:0]), .op_wdata(op_wdata[7:0]), .op_rx(op_state),
        .rdata(sci_rd1), .raise(sci_raise1), .txd(sci_txd[1]), .next_event(sci_next_event1), .req(sci_req1), .dbg(sci_dbg1)
    );
    sh7043_mtu mtu (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && mtu_sel))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_size8, .op_addr(op_addr[11:0]), .op_wdata, .op_wmask,
        .rdata(mtu_rd), .raise0(mtu_raise0), .raise1(mtu_raise1), .raise3(mtu_raise3), .next_event(mtu_next_event), .req(mtu_req)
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
    assign rdata = bsc_sel ? bsc_rd : port_sel ? port_rd : adc_sel ? (adc_unit ? adc_rd1 : adc_rd0) : sci_sel ? {8'h00, op_addr[4] ? sci_rd1 : sci_rd0} : intc_sel ? intc_rd : mtu_sel ? mtu_rd : cmt_rd;
endmodule
