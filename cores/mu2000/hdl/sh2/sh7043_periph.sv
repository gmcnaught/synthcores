// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the SH7043's on-chip peripherals the firmware uses, behind one operation port, as the
// reference runs them (S-MU2000 src/mame/cpu/sh7042.cpp and sh_*.cpp, BSD-3-Clause, Olivier
// Galibert and tarboh): CMT, INTC, MTU (channels 0, 1, 3), SCI0/SCI1, the die-A A/D pair, ports
// A/E + PFC, BSC and the catch-up scheduler. Every unit is lazy: its state moves on at an
// operation, one per clock (op_valid): 0 register read, 1 register write (16-bit halves with a
// byte mask; op_size8 for the MTU's 8-bit registers), 2 catch-up (op_at_now: at now, else now - 1),
// 3 raise(op_vec), 4 IRQ line op_line = op_state, 5 taken(op_vec), 6 SCI receive line op_line =
// op_state, 7 bus cost of an access starting now (op_wmask[2:0] its size, op_state a write).
// The scheduler takes its own clocks (sched_step) between operations. busy (an SCI recomputing
// its divider phase) holds the next operation and tick; bsc_hold asks for the cost query to be
// kept on (a refresh was made instead). The units' interrupt raises and the IRQ lines in
// irq_line_en go to the INTC on the same edge (hw_int).
module sh7043_periph #(
    parameter logic [2:0] MTU_FULL = 3'b001   // MTU channels 0, 1, 3 in full (else registers only: sh7043_mtu_reg.sv)
) (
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
    output logic [15:0] rdata_q,          // the last read's value, valid once periph_busy is low after it
    output logic [1:0]  cmt_irq,
    output logic        cmt_cu_after,
    output logic [47:0] cmt_next_event,
    output logic [5:0]  mtu_raise0, mtu_raise1, mtu_raise3,
    output logic [47:0] mtu_next_event,
    output logic signed [4:0] intc_level,
    output logic [7:0]  intc_vector,
    output logic signed [4:0] intc_level_r,       // the request registered (for the CPU), and whether it is current
    output logic [7:0]  intc_vector_r,
    output logic        intc_settled,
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
    output logic        bsc_due,         // a refresh is due (registered): an external access's query will hold
    input  logic        brf_valid,       // the BSC makes the refresh that is due
    input  logic        bq_valid,        // the BSC's cost query (its own port; bsc_cost, bsc_hold)
    input  logic [31:0] bq_addr,
    input  logic [2:0]  bq_size,
    input  logic        bq_wr,
    input  logic [47:0] bq_now,
    input  logic [31:0] bp_addr,         // an access starting now: a lower bound of its cost (bsc_lb)
    input  logic [2:0]  bp_size,
    output logic [6:0]  bsc_lb,
    // the scheduler (MU2000_COSIM_SCHED): sched_step clocks carry its catch-ups instead of the
    // reference's (which the harness then does not send)
    input  logic        hw_int,          // the INTC takes the units' raises from the HDL (0: only as operations, for the Y2 check)
    input  logic        sched_step,
    input  logic        sched_top,
    output logic        sched_busy,
    output logic [47:0] sched_event_time,
    // IRQ0-7 from devices outside the chip (the board's SCI4: IRQ0, IRQ1), for the INTC on the
    // same edge as the device's change
    input  logic [7:0]  irq_line,
    input  logic [7:0]  irq_line_en,
    output logic        trim             // a registers-only unit saw an operation it cannot answer
);

    // The operation, registered on entry (an operation takes effect the clock after it is
    // presented; busy covers that clock)
    logic        xr_valid, xr_at_now, xr_size8, xr_state;
    logic [2:0]  xr_kind, xr_line;
    logic [31:0] xr_addr;
    logic [15:0] xr_wdata, xr_wmask;
    logic [7:0]  xr_vec;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            xr_valid <= 1'b0; xr_at_now <= 1'b0; xr_size8 <= 1'b0; xr_state <= 1'b0; xr_kind <= '0; xr_line <= '0;
            xr_addr <= '0; xr_wdata <= '0; xr_wmask <= '0; xr_vec <= '0;
        end else begin
            xr_valid <= x_op_valid;
            if (x_op_valid) begin
                xr_at_now <= x_op_at_now; xr_size8 <= op_size8; xr_state <= op_state; xr_kind <= x_op_kind;
                xr_line <= op_line; xr_addr <= op_addr; xr_wdata <= op_wdata; xr_wmask <= op_wmask; xr_vec <= op_vec;
            end
        end
    // the units' operation: the harness's, or the scheduler's catch-up on a step clock
    logic       sched_cu, sched_cu_at_now;
    wire        op_valid  = sched_step ? sched_cu : xr_valid;
    wire  [2:0] op_kind   = sched_step ? 3'd2 : xr_kind;
    wire        op_at_now = sched_step ? sched_cu_at_now : xr_at_now;
    logic       mtu_req, sci_req0, sci_req1, adc_req0, adc_req1;
    sh7043_sched sched (
        .clk, .rst_n, .now, .step(sched_step), .top(sched_top),
        .req(!sched_step && (cmt_cu_after || mtu_req || sci_req0 || sci_req1 || adc_req0 || adc_req1)),
        .ev_cmt(cmt_next_event), .ev_mtu(mtu_next_event), .ev_sci0(sci_next_event0), .ev_sci1(sci_next_event1),
        .ev_adc0(adc_next_event0), .ev_adc1(adc_next_event1),
        .cu_valid(sched_cu), .cu_at_now(sched_cu_at_now), .busy(sched_busy), .event_time(sched_event_time)
    );
    wire cmt_sel  = xr_addr[31:4] == 28'hffff83d;
    wire intc_sel = xr_addr >= 32'hffff8348 && xr_addr < 32'hffff835c;
    wire mtu_sel  = xr_addr >= 32'hffff8200 && xr_addr < 32'hffff8300;
    logic [15:0] cmt_rd, intc_rd, mtu_rd;
    // SCI0 FFFF81A0-81A5, SCI1 FFFF81B0-81B5: 8-bit registers, byte operations (xr_size8)
    wire sci_sel  = xr_addr[31:5] == 27'h7fffc0d && xr_addr[3:0] < 4'h6;
    logic [7:0] sci_rd0, sci_rd1;
    // A/D (die A): ADDR FFFF8400-840F (unit 0: 8400-8407, unit 1: 8408-840F; 16-bit), ADCSR0/1
    // FFFF8410/8411 and ADCR0/1 8412/8413 (8-bit, byte operations)
    wire adc_sel  = xr_addr[31:5] == 27'h7fffc20 && xr_addr[4:0] < 5'h14;
    wire adc_unit = xr_addr[4] ? xr_addr[0] : xr_addr[3];
    wire [2:0] adc_reg = xr_addr[4] ? (xr_addr[1] ? 3'd5 : 3'd4) : {1'b0, xr_addr[2:1]};
    logic [15:0] adc_rd0, adc_rd1;
    // ports A/E and the PFC: FFFF8380-FFFF83C9
    wire port_sel = xr_addr >= 32'hffff8380 && xr_addr < 32'hffff83ca;
    logic [15:0] port_rd;
    // BSC: FFFF8620-FFFF8631
    wire bsc_sel = xr_addr >= 32'hffff8620 && xr_addr < 32'hffff8632;
    logic [15:0] bsc_rd;
    logic        sci_busy0, sci_busy1;
    logic        mtu_busy, cmt_busy, cmt_rd_late;
    logic        adc_busy0, adc_busy1, bsc_busy;
    assign periph_busy = xr_valid || sci_busy0 || sci_busy1 || mtu_busy || cmt_busy || adc_busy0 || adc_busy1 || bsc_busy;
    // the last read's value, for after the operation's clocks (the CMT gives its own a clock later)
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) rdata_q <= 16'h0;
        else if (cmt_rd_late) rdata_q <= cmt_rd;
        else if (xr_valid && xr_kind == 3'd0) rdata_q <= rdata;
    sh7043_bsc bsc (
        .clk, .rst_n, .now, .op_valid(op_valid && op_kind < 3'd2 && bsc_sel), .op_kind,
        .op_addr(xr_addr), .op_wdata(xr_wdata), .op_wmask(xr_wmask), .op_size(xr_wmask[2:0]), .op_write(xr_state),
        .rdata(bsc_rd), .cost(bsc_cost), .n_refresh(bsc_n_refresh), .hold(bsc_hold), .busy(bsc_busy), .tick, .due_r(bsc_due),
        .rf_valid(brf_valid), .q_valid(bq_valid), .q_addr(bq_addr), .q_size(bq_size), .q_wr(bq_wr), .q_now(bq_now),
        .p_addr(bp_addr), .p_size(bp_size), .cost_lb(bsc_lb)
    );
    sh7043_port port (
        .clk, .rst_n, .op_valid(op_valid && op_kind < 3'd2 && port_sel), .op_kind(op_kind[0]),
        .op_off(8'(xr_addr - 32'hffff8380)), .op_wdata(xr_wdata), .op_wmask(xr_wmask), .ext_a(port_ext_a), .ext_e(port_ext_e),
        .rdata(port_rd), .a_dr(port_a_dr), .a_io(port_a_io), .e_dr(port_e_dr), .e_io(port_e_io), .pfc_ah_al_hi(port_pfc)
    );
    sh7043_adc_ms adc0 (
        .clk, .rst_n, .now,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && adc_sel && !adc_unit))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_reg(adc_reg), .op_wdata(xr_wdata[7:0]), .an(adc_in[39:0]),
        .rdata(adc_rd0), .raise(adc_raise[0]), .next_event(adc_next_event0), .req(adc_req0), .busy(adc_busy0)
    );
    sh7043_adc_ms adc1 (
        .clk, .rst_n, .now,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && adc_sel && adc_unit))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_reg(adc_reg), .op_wdata(xr_wdata[7:0]), .an(adc_in[79:40]),
        .rdata(adc_rd1), .raise(adc_raise[1]), .next_event(adc_next_event1), .req(adc_req1), .busy(adc_busy1)
    );
    sh7043_sci_ch sci0 (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && sci_sel && !xr_addr[4]) || (op_kind == 3'd6 && xr_line == 3'd0))),
        .op_kind, .op_at_now, .op_off(xr_addr[2:0]), .op_wdata(xr_wdata[7:0]), .op_rx(xr_state),
        .rdata(sci_rd0), .raise(sci_raise0), .txd(sci_txd[0]), .next_event(sci_next_event0), .req(sci_req0), .busy(sci_busy0), .dbg(sci_dbg0)
    );
    sh7043_sci_ch sci1 (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && sci_sel && xr_addr[4]) || (op_kind == 3'd6 && xr_line == 3'd1))),
        .op_kind, .op_at_now, .op_off(xr_addr[2:0]), .op_wdata(xr_wdata[7:0]), .op_rx(xr_state),
        .rdata(sci_rd1), .raise(sci_raise1), .txd(sci_txd[1]), .next_event(sci_next_event1), .req(sci_req1), .busy(sci_busy1), .dbg(sci_dbg1)
    );
    sh7043_mtu #(.FULL(MTU_FULL)) mtu (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && mtu_sel))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_size8(xr_size8), .op_addr(xr_addr[11:0]), .op_wdata(xr_wdata), .op_wmask(xr_wmask),
        .rdata(mtu_rd), .raise0(mtu_raise0), .raise1(mtu_raise1), .raise3(mtu_raise3), .next_event(mtu_next_event), .req(mtu_req),
        .busy(mtu_busy), .trim
    );

    sh7043_cmt cmt (
        .clk, .rst_n, .now, .tick,
        .op_valid(op_valid && (op_kind == 3'd2 || (op_kind < 3'd2 && cmt_sel))), .op_kind(op_kind[1:0]), .op_at_now,
        .op_off(xr_addr[3:0]), .op_wdata(xr_wdata), .op_wmask(xr_wmask),
        .rdata(cmt_rd), .rdata_late(cmt_rd_late), .busy(cmt_busy), .irq(cmt_irq), .cu_after(cmt_cu_after),
        .next_event(cmt_next_event)
    );
    // the units' raises by vector (64 + bit): MTU0 88-92, MTU1 96-100, MTU3 112-116, SCI0 128-131,
    // SCI1 132-135, ADI0/1 136/137, CMI0/1 144/148
    logic [95:0] hw_raise;
    always_comb begin
        hw_raise = '0;
        hw_raise[88 - 64 +: 5]  = mtu_raise0[4:0];
        hw_raise[96 - 64 +: 5]  = mtu_raise1[4:0];
        hw_raise[112 - 64 +: 5] = mtu_raise3[4:0];
        hw_raise[128 - 64 +: 4] = sci_raise0;
        hw_raise[132 - 64 +: 4] = sci_raise1;
        hw_raise[136 - 64 +: 2] = adc_raise;
        hw_raise[144 - 64]      = cmt_irq[0];
        hw_raise[148 - 64]      = cmt_irq[1];
    end
    sh7043_intc intc (
        .clk, .rst_n,
        .op_valid(op_valid && (op_kind >= 3'd3 || (op_kind < 3'd2 && intc_sel))), .op_kind,
        .op_off(5'(xr_addr - 32'hffff8348)), .op_wdata(xr_wdata), .op_wmask(xr_wmask), .op_vec(xr_vec), .op_line(xr_line), .op_state(xr_state),
        .hw_raise(hw_int ? hw_raise : 96'd0), .hw_line(irq_line), .hw_line_en(irq_line_en),
        .rdata(intc_rd), .level(intc_level), .vector(intc_vector), .level_r(intc_level_r), .vector_r(intc_vector_r),
        .settled(intc_settled)
    );
    assign rdata = bsc_sel ? bsc_rd : port_sel ? port_rd : adc_sel ? (adc_unit ? adc_rd1 : adc_rd0) : sci_sel ? {8'h00, xr_addr[4] ? sci_rd1 : sci_rd0} : intc_sel ? intc_rd : mtu_sel ? mtu_rd : cmt_rd;
endmodule
