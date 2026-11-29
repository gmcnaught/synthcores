// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y2: the SH7043 peripheral HDL run beside S-MU2000's C++ peripherals inside the
// co-simulation (ref/sh2_cosim.cpp, MU2000_COSIM_PERIPH=1). Every operation the reference's
// peripheral sees (register read, register write, catch-up at internal_update, an interrupt
// raise, an IRQ line change, an interrupt taken) is applied here in the same order, one per
// clock, and the read values, interrupt raises and the INTC's request are compared.
// Simulation only: hdl/sh2/sh7043_periph.sv with the board's I/O and the SCI4 beside it. Units so far: CMT, INTC, MTU (channels 0, 1, 3), SCI0/SCI1, the A/D pair, ports A/E + PFC, BSC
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
    output logic [15:0] rdata_q,      // the last read's value once periph_busy is low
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
    output logic        periph_busy,     // an SCI is recomputing its divider phase: hold operations and ticks
    output logic        bsc_hold,        // the BSC made a refresh instead of answering the cost query: keep it on
    input  logic        bq_valid,        // the BSC's cost query (address, size, write, at now)
    input  logic [31:0] bq_addr,
    input  logic [2:0]  bq_size,
    input  logic        bq_wr,
    // the board's I/O (hdl/mu2000_board_io.sv) on its own operation channel
    input  logic        brd_valid,
    input  logic [1:0]  brd_kind,
    input  logic [23:0] brd_addr,
    input  logic [15:0] brd_data,
    output logic [15:0] brd_rdata,
    output logic [15:0] brd_leds,
    // the scheduler (MU2000_COSIM_SCHED): sched_step clocks carry its catch-ups instead of the
    // reference's (which the harness then does not send)
    input  logic        hw_int,          // MU2000_COSIM_HWINT: the INTC takes the units' raises and the SCI4's IRQ lines from the HDL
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
    logic [3:0] s4_irq_next;
    logic       s4_busy, p_busy;
    assign periph_busy = p_busy || s4_busy;
    mu2000_sci4 sci4 (
        .clk, .rst_n, .op_valid(s4_valid), .op_kind(s4_kind), .op_off(s4_off), .op_data(s4_data),
        .rdata(s4_rdata), .irq(s4_irq), .irq_next(s4_irq_next), .tick, .timers_due(s4_due), .busy(s4_busy)
    );
    mu2000_board_io board (
        .clk, .rst_n, .now, .op_valid(brd_valid), .op_kind(brd_kind), .op_addr(brd_addr), .op_data(brd_data),
        .keys(48'hffffffffffff), .rdata(brd_rdata), .leds(brd_leds), .d80(),
        .r_line(1'b0), .r_pos(5'd0), .r_row(3'd0), .r_code(), .r_cgbits(), .r_is_cg(), .r_cursor(), .lcd_on(), .lcd_4bit()
    );
    sh7043_periph #(.MTU_FULL(3'b111)) u (
        .clk, .rst_n, .now, .tick, .x_op_valid, .x_op_kind, .x_op_at_now, .op_addr, .op_size8, .op_wdata, .op_wmask,
        .op_vec, .op_line, .op_state, .rdata, .rdata_q, .cmt_irq, .cmt_cu_after, .cmt_next_event, .mtu_raise0, .mtu_raise1,
        .mtu_raise3, .mtu_next_event, .intc_level, .intc_vector, .sci_raise0, .sci_raise1, .sci_txd, .sci_next_event0,
        .sci_next_event1, .sci_dbg0, .sci_dbg1, .adc_in, .adc_raise, .adc_next_event0, .adc_next_event1, .port_ext_a,
        .port_ext_e, .port_a_dr, .port_a_io, .port_e_dr, .port_e_io, .port_pfc, .bsc_cost, .bsc_n_refresh, .periph_busy(p_busy),
        .bsc_hold, .bsc_due(), .brf_valid(1'b0), .bq_valid, .bq_addr, .bq_size, .bq_wr, .bq_now(now), .bp_addr(32'h0), .bp_size(3'd4), .bsc_lb(),
        .hw_int, .sched_step, .sched_top, .sched_busy, .sched_event_time,
        .irq_line({6'd0, s4_irq_next[3], |s4_irq_next[1:0]}), .irq_line_en(hw_int ? 8'h03 : 8'h00), .trim()
    );
endmodule
