// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the CPU side. srg320's SH-2 core (VER = 1) and the SH-2 multiplier, the SH7043's
// on-chip peripherals (hdl/sh2/sh7043_periph.sv), its 4 KB on-chip RAM, and the board devices on
// the CPU's bus that are not memory or sound: the SCI4 (F00000) and the board I/O (the LCD on
// port E, the LED/key latches at C80000/E00000/D80000).
//
// Virtual time (now) counts 28 MHz CPU cycles. Each cycle is one clock with the core's CE (the
// MU2000's register file, hdl/sh2/sh2_regfile_1ce.sv, takes CE on every clock), plus clocks
// with CE low for the work the reference does inside that cycle, in its order
// (cores/mu2000/ref/sh2_cosim.cpp, cosim_run and periph_check):
//   1. top of the cycle (S_TOP): the SCI4's due timers, then the scheduler's due events
//      (catch-ups at now), then a MIDI-in line change (an SCI receive-line operation);
//   2. the cycle (S_CYC): the INTC's request to the core; a new bus access asks the BSC for its
//      cost (on the CE clock itself, so most cycles take one clock) and holds the core for
//      cost - 1 cycles; at the last cycle the device is read or written (S_DEV: the peripheral
//      register operations, the SCI4 or board operation); then the CE clock, now + 1;
//   3. an interrupt the core accepted on that clock is taken (S_POST).
// After every peripheral operation the scheduler makes the catch-ups it owes (S_PUMP).
// A write to the master SWP30 (except the control registers 0E/0F of channels other than
// 11, 12 and 26) holds the CPU for 440 cycles while time runs (S-MU2000's SWP_WRITE_CYCLES).
//
// Memory (CS0 program ROM, CS1 work RAM, CS2 the SWP30s, DRAM, other CS3) is on mem_*: a request
// held until mem_ack, one at a time. Reads of memory start when the access starts (so the
// wait states hide the latency); SWP30 reads and all writes are made at the access's last cycle
// (mem_cycle says which; writes do not hold the core). run lets the next cycle start (the
// sample pacer outside).
module mu2000_cpu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        run,
    output logic [47:0] now,
    // memory and the sound chips
    output logic        mem_req,
    output logic [31:0] mem_addr,     // byte address of the access (lanes as the core's BA)
    output logic [2:0]  mem_size,     // 1, 2 or 4
    output logic        mem_wr,
    output logic [31:0] mem_wdata,    // the core's data bus (the bytes in their lanes)
    output logic [47:0] mem_cycle,    // the cycle the access completes in (SWP30 reads, writes)
    input  logic        mem_ack,
    input  logic [31:0] mem_rdata,    // the bytes in their lanes
    // MIDI (SCI0: MIDI IN A and OUT; SCI1: MIDI IN B); 1 = idle
    input  logic [1:0]  midi_in,
    output logic        midi_out,
    // panel
    input  logic [47:0] keys,         // six key rows, 0 = pressed
    input  logic [31:0] port_a_pins,  // port A as the board drives it (dial phases in bits 16/17)
    input  logic [79:0] adc_in,       // AN0-AN7, 10 bits each
    output logic [15:0] leds,
    // the LCD's render port (2 lines x 24 characters; hdl/mu2000_board_io.sv)
    input  logic        lcd_r_line,
    input  logic [4:0]  lcd_r_pos,
    input  logic [2:0]  lcd_r_row,
    output logic [7:0]  lcd_r_code,
    output logic [4:0]  lcd_r_cgbits,
    output logic        lcd_r_is_cg,
    output logic        lcd_r_cursor,
    output logic        lcd_on,
    // debug: an access to an on-chip register the HDL does not have, or to CS3 outside the
    // board's devices (none in the firmware so far)
    output logic        unknown_access
);
    // ---- the core and the multiplier (as sim/sh2_cosim.sv) ------------------------------------
    logic [31:0] bus_a, core_do, core_di, mult_do, bus_wdata;
    logic        core_req, core_wr, bus_id, mult_busy, core_wait, int_ack, sleep;
    logic [3:0]  bus_ba, int_mask;
    logic [1:0]  mac_sel;
    logic [3:0]  mac_op;
    logic        mac_s, mac_we;
    logic        ce;
    // the core's reset input: low for 8 clocks after rst_n, CE on every other one (as the
    // co-simulation resets it); the sequencer starts after
    logic [3:0]  res_cnt;
    wire         res_n = res_cnt[3];
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) res_cnt <= 4'd0;
        else if (!res_cnt[3]) res_cnt <= res_cnt + 4'd1;
    logic [31:0] cpu_rdata;
    logic        mem_wait_c;
    logic [3:0]  int_lvl;
    logic [7:0]  int_vec;
    logic        int_req;

    SH_core #(.VER(1)) core (
        .CLK(clk), .RST_N(rst_n), .CE(ce), .EN(1'b1),
        .RES_N(res_n), .NMI_N(1'b1),
        .BUS_A(bus_a), .BUS_DI(core_di), .BUS_DO(core_do), .BUS_WR(core_wr), .BUS_BA(bus_ba),
        .BUS_REQ(core_req), .BUS_ID(bus_id), .BUS_TAS(), .BUS_WAIT(core_wait),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we),
        .INT_LVL(int_lvl), .INT_VEC(int_vec), .INT_REQ(int_req), .INT_MASK(int_mask),
        .INT_ACK(int_ack), .INT_ACP(),
        .VECT_REQ(), .VECT_WAIT(1'b0), .SLEEP(sleep)
    );
    assign core_di = (|mac_sel && mac_op == 4'b1100 && !mac_we) ? mult_do : cpu_rdata;
    wire [31:0] mult_di = (|mac_sel && mac_op[3:2] == 2'b10) ? cpu_rdata : core_do;
    assign bus_wdata = (|mac_sel && mac_op == 4'b1110 && !mac_we) ? mult_do : core_do;
    SH7604_MULT mult (
        .CLK(clk), .RST_N(rst_n), .CE_R(ce), .CE_F(1'b0), .EN(1'b1), .RES_N(res_n),
        .CBUS_A(bus_a), .CBUS_DI(mult_di), .CBUS_DO(mult_do), .CBUS_WR(core_wr), .CBUS_BA(bus_ba),
        .CBUS_REQ(core_req), .CBUS_BUSY(mult_busy),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we)
    );
    wire bus_req = core_req && !mult_busy;
    assign core_wait = mult_busy | (bus_req && mem_wait_c);

    // ---- the access the core asks for: byte lanes (the harness's lanes()) ----------------------
    logic [31:0] acc_addr;
    logic [2:0]  acc_size;
    logic [4:0]  acc_shift;
    always_comb begin
        acc_addr = {bus_a[31:2], 2'b00}; acc_size = 3'd4; acc_shift = 5'd0;
        case (bus_ba)
            4'hc: begin acc_size = 3'd2; acc_shift = 5'd16; end
            4'h3: begin acc_addr[1:0] = 2'd2; acc_size = 3'd2; end
            4'h8: begin acc_size = 3'd1; acc_shift = 5'd24; end
            4'h4: begin acc_addr[1:0] = 2'd1; acc_size = 3'd1; acc_shift = 5'd16; end
            4'h2: begin acc_addr[1:0] = 2'd2; acc_size = 3'd1; acc_shift = 5'd8; end
            4'h1: begin acc_addr[1:0] = 2'd3; acc_size = 3'd1; end
            default: ;
        endcase
    end
    // the value written, right-aligned (u8/u16(d >> shift) in the harness)
    wire [31:0] acc_wval = acc_size == 3'd4 ? bus_wdata : acc_size == 3'd2 ? {16'h0, 16'(bus_wdata >> acc_shift)}
                                                                         : {24'h0, 8'(bus_wdata >> acc_shift)};

    // areas
    wire a_onram  = acc_addr >= 32'hfffff000;
    wire a_periph = acc_addr >= 32'hffff8000 && acc_addr < 32'hffff8800;
    wire a_sci4   = acc_size == 3'd1 && acc_addr >= 32'h00f00000 && acc_addr < 32'h00f00040;
    wire a_latch  = acc_size == 3'd1 && (acc_addr == 32'h00c80000 || acc_addr == 32'h00e00000 || acc_addr == 32'h00d80000);
    wire a_swp    = acc_addr >= 32'h00800000 && acc_addr < 32'h00804000;
    wire a_mem    = !a_onram && !a_periph && !a_sci4 && !a_latch && !a_swp;   // ROM, RAM, DRAM, other CS3
    // the BSC's areas: an external access (CS0-CS3, DRAM) may find a refresh due; an access costs
    // one cycle only on-chip RAM and outside every area (the CE decision needs only these)
    wire a_ext    = acc_addr < 32'h02000000;
    wire a_cost1  = a_onram || !(a_periph || a_ext);

    function automatic logic checked_periph(input logic [31:0] a);
        return (a >= 32'hffff83d0 && a < 32'hffff83e0) || (a >= 32'hffff8348 && a < 32'hffff835c) ||
               (a >= 32'hffff8200 && a < 32'hffff8300) || (a >= 32'hffff81a0 && a < 32'hffff81a6) ||
               (a >= 32'hffff81b0 && a < 32'hffff81b6) || (a >= 32'hffff8400 && a < 32'hffff8414) ||
               (a >= 32'hffff8380 && a < 32'hffff8390) || (a >= 32'hffff8398 && a < 32'hffff839e) ||
               (a >= 32'hffff83b0 && a < 32'hffff83b2) || (a >= 32'hffff83b4 && a < 32'hffff83bc) ||
               (a >= 32'hffff83c8 && a < 32'hffff83ca) || (a >= 32'hffff8620 && a < 32'hffff8632);
    endfunction
    // the 8-bit registers the reference's map calls a byte handler for (SCI, ADCSR/ADCR, MTU)
    function automatic logic reg8(input logic [31:0] a);
        logic [11:0] o;
        o = a[11:0];
        if ((a >= 32'hffff81a0 && a < 32'hffff81a6) || (a >= 32'hffff81b0 && a < 32'hffff81b6)) return 1'b1;
        if (a >= 32'hffff8410 && a < 32'hffff8414) return 1'b1;
        if (a < 32'hffff8200 || a >= 32'hffff8300) return 1'b0;
        if (o >= 12'h200 && o <= 12'h20d) return 1'b1;
        if (o == 12'h22c || o == 12'h22d || o == 12'h240 || o == 12'h241) return 1'b1;
        if (o[11:4] == 8'h26 || o[11:4] == 8'h28 || o[11:4] == 8'h2a) return o[3:0] <= 4'd5;
        return 1'b0;
    endfunction

    // ---- the peripherals, the SCI4 and the board ----------------------------------------------
    logic        x_valid, x_at_now, x_size8, x_state;
    logic [2:0]  x_kind, x_line;
    logic [31:0] x_addr;
    logic [15:0] x_wdata, x_wmask, p_rdata;
    logic [7:0]  x_vec;
    logic        tick, sched_step, sched_top;
    logic        periph_busy, bsc_hold, bsc_due, sched_busy;
    logic [31:0] bsc_cost;
    logic signed [4:0] intc_level;
    logic        intc_settled;
    logic [7:0]  intc_vector;
    logic [1:0]  sci_txd;
    logic [15:0] port_e_dr, port_e_io, ext_e;
    logic [3:0]  s4_irq, s4_irq_next;
    logic        s4_valid, s4_due, s4_busy, p_busy, p_trim;
    logic [1:0]  s4_kind, b_kind;
    logic [7:0]  s4_rdata;
    logic        b_valid, lcd_4bit;
    logic [23:0] b_addr;
    logic [15:0] b_data, b_rdata;

    wire unit_busy = periph_busy || s4_busy;
    sh7043_periph periph (
        .clk, .rst_n, .now, .tick, .x_op_valid(x_valid), .x_op_kind(x_kind), .x_op_at_now(x_at_now),
        .op_addr(x_addr), .op_size8(x_size8), .op_wdata(x_wdata), .op_wmask(x_wmask), .op_vec(x_vec),
        .op_line(x_line), .op_state(x_state), .rdata(), .rdata_q(p_rdata),
        .cmt_irq(), .cmt_cu_after(), .cmt_next_event(), .mtu_raise0(), .mtu_raise1(), .mtu_raise3(), .mtu_next_event(),
        .intc_level(), .intc_vector(), .intc_level_r(intc_level), .intc_vector_r(intc_vector), .intc_settled,
        .sci_raise0(), .sci_raise1(), .sci_txd, .sci_next_event0(), .sci_next_event1(),
        .sci_dbg0(), .sci_dbg1(), .adc_in, .adc_raise(), .adc_next_event0(), .adc_next_event1(),
        .port_ext_a(port_a_pins), .port_ext_e(ext_e), .port_a_dr(), .port_a_io(), .port_e_dr, .port_e_io, .port_pfc(),
        .bsc_cost, .bsc_n_refresh(), .periph_busy, .bsc_hold, .bsc_due, .hw_int(1'b1),
        .brf_valid(rf_go), .bq_valid(q_pend), .bq_addr(q_addr), .bq_size(q_size), .bq_wr(q_wr), .bq_now(q_now),
        .bp_addr(acc_addr), .bp_size(acc_size), .bsc_lb,
        .sched_step, .sched_top, .sched_busy, .sched_event_time(),
        .irq_line({6'd0, s4_irq_next[3], |s4_irq_next[1:0]}), .irq_line_en(8'h03), .trim(p_trim)
    );
    mu2000_sci4 sci4 (
        .clk, .rst_n, .op_valid(s4_valid), .op_kind(s4_kind), .op_off(x_addr[5:0]), .op_data(x_wdata[7:0]),
        .rdata(s4_rdata), .irq(s4_irq), .irq_next(s4_irq_next), .tick, .timers_due(s4_due), .busy(s4_busy)
    );
    mu2000_board_io board (
        .clk, .rst_n, .now, .op_valid(b_valid), .op_kind(b_kind), .op_addr(b_addr), .op_data(b_data),
        .keys, .rdata(b_rdata), .leds, .d80(),
        .r_line(lcd_r_line), .r_pos(lcd_r_pos), .r_row(lcd_r_row), .r_code(lcd_r_code), .r_cgbits(lcd_r_cgbits),
        .r_is_cg(lcd_r_is_cg), .r_cursor(lcd_r_cursor), .lcd_on, .lcd_4bit
    );
    assign midi_out = sci_txd[0];

    // ---- on-chip RAM (4 KB at FFFFF000), read when the access starts ---------------------------
    // four byte lanes, one block RAM each (lane i: bits 8i+7..8i, BA bit i)
    logic [31:0] onram_q;
    logic        onram_we;
    logic [3:0]  onram_be;
    genvar gl;
    generate
    for (gl = 0; gl < 4; gl++) begin : onram_lane
        logic [7:0] mem [1024];
        always_ff @(posedge clk) begin
            if (onram_we && onram_be[gl]) mem[bus_a[11:2]] <= bus_wdata[8 * gl +: 8];
            onram_q[8 * gl +: 8] <= mem[bus_a[11:2]];
        end
    end
    endgenerate

    // ---- the sequencer -------------------------------------------------------------------------
    typedef enum logic [2:0] { S_TOP, S_PUMP, S_CYC, S_DEV, S_POST } state_t;
    state_t      st, ret;
    logic        in_acc, queried, dev_done, rd_have, mem_busy, mem_is_rd;
    // the BSC's cost query, answered on the clock after the access starts
    logic        q_pend, q2, c_known, q_wr;
    logic [6:0]  r_lb, kc;            // the cost's lower bound; the access's cycles so far
    logic [31:0] q_addr;
    logic [2:0]  q_size;
    logic [47:0] q_now;
    logic [6:0]  bsc_lb;
    logic        rf_go;           // a new external access waits for the refresh that is due: make it
    logic [31:0] key_a;
    logic [3:0]  key_ba;
    logic        key_wr, key_id;
    logic [31:0] remaining;
    logic [31:0] rd_val;              // the value read, in lanes (memory, or assembled from operations)
    logic [9:0]  skip;                // cycles the CPU is held after a master SWP30 write
    logic [1:0]  rx_seen;
    logic [7:0]  taken_vec;
    // device operations of the current access (S_DEV)
    logic [2:0]  d_n, d_i;
    logic [31:0] d_acc;               // read results, assembled
    logic        d_board_pending;     // port E: the board's operation after a write / before a read
    logic        d_cap;               // the last operation's read value is to be taken (after its clocks)
    logic        s4_issued;           // the SCI4 operation of this access is out

    wire top_pending = s4_due || sched_busy || midi_in != rx_seen;
    // the access, latched when it starts (its device operations and its last cycle use these)
    logic [31:0] r_addr, r_wval;
    logic [2:0]  r_size;
    logic [4:0]  r_shift;
    logic        r_wr, r_periph, r_sci4, r_latch, r_swp, r_mem, r_onram;
    // An access lasts from its first cycle to its last (our mem_wait low) or until the request drops
    // (the multiplier busy): the core holds its request while it waits, so no compare is needed.
    // Simulation checks that the request did not change.
    wire same_key = in_acc;
    // synopsys translate_off
    always @(posedge clk)
        if (res_n && bus_req && in_acc && (bus_a != key_a || bus_ba != key_ba || core_wr != key_wr || bus_id != key_id))
            $display("mu2000_cpu: the core changed its request during an access (%08x -> %08x)", key_a, bus_a);
    // synopsys translate_on
    wire new_acc  = bus_req && !same_key;

    // the INTC's request
    assign int_lvl = intc_level > 5'sd0 ? intc_level[3:0] : 4'd0;
    assign int_vec = intc_vector;
    assign int_req = intc_level > 5'sd0 && intc_level[3:0] > int_mask;

    // the master SWP30 write hold (S-MU2000's hold(reg): reg = (a - 800000) >> 1)
    wire [11:0] swp_reg = r_addr[12:1];
    wire        swp_hold = r_addr < 32'h00802000 &&
                           (!(swp_reg[5:0] == 6'h0e || swp_reg[5:0] == 6'h0f) ||
                            swp_reg[11:6] == 6'h11 || swp_reg[11:6] == 6'h12 || swp_reg[11:6] == 6'h26);

    // ---- one device operation of an access: the harness's w16/r16 splitting -------------------
    // ops: for a 16-bit register half at a2, one 16-bit op; for a pair of 8-bit registers, two byte
    // ops (high first); a byte access to an 8-bit register is one byte op
    typedef struct packed {
        logic [31:0] addr;
        logic        size8;
        logic [15:0] wdata, wmask;
        logic [1:0]  pos;             // read: 16-bit result to half pos[0] (0: bits 31-16), or byte pos (0: 31-24)
    } dop_t;
    dop_t dops [4];
    function automatic dop_t mk(input logic [31:0] addr, input logic size8, input logic [15:0] wdata,
                                input logic [15:0] wmask, input logic [1:0] pos);
        return dop_t'({addr, size8, wdata, wmask, pos});   // Quartus 17 takes no assignment pattern of variables
    endfunction
    logic [2:0] dops_n;
    always_comb begin
        logic [31:0] a, a2;
        logic [15:0] hi16, lo16, v;
        a = r_addr; a2 = a; v = 16'h0;
        dops_n = 3'd0;
        for (int i = 0; i < 4; i++) dops[i] = '0;
        hi16 = r_wval[31:16]; lo16 = r_wval[15:0];
        if (r_size == 3'd4) begin
            // two halves: a, a + 2
            for (int h = 0; h < 2; h++) begin
                a2 = a + 32'(2 * h);
                v = h == 0 ? hi16 : lo16;
                if (reg8(a2)) begin
                    dops[dops_n] = mk(a2, 1'b1, {8'h0, v[15:8]}, 16'h00ff, 2'(2 * h));
                    dops[dops_n + 1] = mk(a2 + 32'd1, 1'b1, {8'h0, v[7:0]}, 16'h00ff, 2'(2 * h + 1));
                    dops_n = dops_n + 3'd2;
                end else begin
                    dops[dops_n] = mk(a2, 1'b0, v, 16'hffff, 2'(h));
                    dops_n = dops_n + 3'd1;
                end
            end
        end else if (r_size == 3'd2) begin
            if (reg8(a)) begin
                dops[0] = mk(a, 1'b1, {8'h0, lo16[15:8]}, 16'h00ff, 2'd2);
                dops[1] = mk(a + 32'd1, 1'b1, {8'h0, lo16[7:0]}, 16'h00ff, 2'd3);
                dops_n = 3'd2;
            end else begin
                dops[0] = mk(a, 1'b0, lo16, 16'hffff, 2'd1);
                dops_n = 3'd1;
            end
        end else begin
            if (reg8(a)) dops[0] = mk(a, 1'b1, {8'h0, lo16[7:0]}, 16'h00ff, 2'd3);
            else dops[0] = mk({a[31:1], 1'b0}, 1'b0, a[0] ? {8'h0, lo16[7:0]} : {lo16[7:0], 8'h0}, a[0] ? 16'h00ff : 16'hff00, 2'd1);
            dops_n = 3'd1;
        end
    end
    // the read value of the operations, in lanes
    logic [31:0] d_val;
    always_comb begin
        logic [31:0] v;
        if (r_size == 3'd4) v = d_acc;
        else if (r_size == 3'd2) v = {16'h0, d_acc[15:0]};
        else if (reg8(r_addr) || r_addr[0]) v = {24'h0, d_acc[7:0]};
        else v = {24'h0, d_acc[15:8]};
        d_val = v << r_shift;
    end

    // port E DR (FFFF83B0) and IOR (FFFF83B4): the board sees the port's pins
    wire pe_dr  = r_addr[31:1] == 31'h7fffc1d8;               // FFFF83B0/1
    wire pe_ior = r_addr[31:1] == 31'h7fffc1da;               // FFFF83B4/5

    always_comb begin
        // defaults: no operation, no CE
        x_valid = 1'b0; x_kind = 3'd0; x_at_now = 1'b0; x_addr = acc_addr; x_size8 = 1'b0;
        x_wdata = 16'h0; x_wmask = 16'h0; x_vec = taken_vec; x_line = 3'd0; x_state = 1'b0;
        sched_step = 1'b0; sched_top = st == S_TOP;   // events may fire only at the top of a cycle
        s4_valid = 1'b0; s4_kind = 2'd0;
        b_valid = 1'b0; b_kind = 2'd0; b_addr = r_addr[23:0]; b_data = 16'h0;
        ce = !res_n && res_cnt[0]; tick = 1'b0; mem_wait_c = 1'b1; rf_go = 1'b0;
        if (res_n) case (st)
            S_TOP, S_CYC: if (st == S_TOP && (unit_busy || top_pending)) begin
                if (unit_busy) ;
                else if (s4_due) begin s4_valid = 1'b1; s4_kind = 2'd2; end
                else if (sched_busy) sched_step = 1'b1;
                else if (midi_in[0] != rx_seen[0] || midi_in[1] != rx_seen[1]) begin
                    x_valid = 1'b1; x_kind = 3'd6;
                    x_line = (midi_in[0] != rx_seen[0]) ? 3'd0 : 3'd1;
                    x_state = (midi_in[0] != rx_seen[0]) ? midi_in[0] : midi_in[1];
                end
            end else if (run && !unit_busy && intc_settled) begin
                // the cycle (the top's work done, on this clock or before)
                    if (skip != 10'd0) tick = 1'b1;                   // the CPU held, time runs
                    else if (new_acc && (core_wr || !a_mem || !m_req)) begin
                        // a new access: its first cycle is a wait unless it costs one cycle (the BSC
                        // answers its cost on the next clock); a refresh due holds it here (a memory
                        // read starts now, so waits for the previous request to finish)
                        if (a_ext && bsc_due) rf_go = !q_pend;
                        else if (!a_cost1) begin
                            ce = 1'b1; tick = 1'b1;
                        end
                    end else if (bus_req && same_key && !c_known) begin
                        // the cost is still being worked out: a wait cycle if the lower bound says so,
                        // else wait a clock for it
                        if (kc + 7'd1 < r_lb) begin ce = 1'b1; tick = 1'b1; end
                    end else if (bus_req && same_key && remaining != 32'd0) begin
                        ce = 1'b1; tick = 1'b1;                       // a wait cycle
                    end else if (bus_req && same_key) begin
                        // the last cycle: the device first, then the data
                        if (dev_done && rd_have && !(r_wr && mem_busy && !r_onram && !r_periph && !r_sci4 && !r_latch)) begin
                            ce = 1'b1; tick = 1'b1; mem_wait_c = 1'b0;
                        end
                    end else if (!bus_req) begin
                        ce = 1'b1; tick = 1'b1;                       // no access (or the multiplier busy)
                    end
            end
            S_PUMP: if (!unit_busy && sched_busy) sched_step = 1'b1;
            S_POST: if (!unit_busy) begin x_valid = 1'b1; x_kind = 3'd5; x_vec = taken_vec; end
            S_DEV: if (!unit_busy) begin
                if (r_periph) begin
                    if (d_board_pending) begin
                        // the board's LCD bus: before a port E DR read (pins as inputs), after a
                        // port E DR or IOR write (the port drives dr & io)
                        b_valid = 1'b1;
                        b_kind = r_wr ? 2'd0 : 2'd1;
                        b_data = port_e_dr & port_e_io;
                    end else if (!d_cap && d_i < dops_n) begin
                        x_valid = 1'b1; x_kind = r_wr ? 3'd1 : 3'd0;
                        x_addr = dops[d_i].addr; x_size8 = dops[d_i].size8;
                        x_wdata = dops[d_i].wdata; x_wmask = dops[d_i].wmask;
                    end
                end else if (r_sci4) begin
                    s4_valid = !s4_issued; s4_kind = r_wr ? 2'd1 : 2'd0;
                    x_addr = {26'h0, r_addr[5:0]}; x_wdata = {8'h0, r_wval[7:0]};   // F00000 is aligned
                end else begin   // a latch
                    b_valid = 1'b1; b_kind = r_wr ? 2'd2 : 2'd3; b_data = {8'h0, r_wval[7:0]};
                end
            end
            default: ;
        endcase
    end

    // the data the core reads on its last cycle
    assign cpu_rdata = rd_val;

    // on-chip RAM write on the CE clock of the last cycle
    always_comb begin
        onram_we = res_n && ce && bus_req && !mem_wait_c && r_onram && r_wr;
        onram_be = bus_ba;
    end

    // memory requests
    logic        m_req;
    logic [31:0] m_addr;
    logic [2:0]  m_size;
    logic        m_wr;
    logic [31:0] m_wdata;
    logic [47:0] m_cycle;
    assign mem_req = m_req;
    assign mem_addr = m_addr;
    assign mem_size = m_size;
    assign mem_wr = m_wr;
    assign mem_wdata = m_wdata;
    assign mem_cycle = m_cycle;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_TOP; ret <= S_TOP;
            now <= 48'd0;
            in_acc <= 1'b0; queried <= 1'b0; dev_done <= 1'b0; rd_have <= 1'b0;
            key_a <= '0; key_ba <= '0; key_wr <= 1'b0; key_id <= 1'b0;
            remaining <= '0; rd_val <= '0; skip <= '0; rx_seen <= 2'b11; taken_vec <= '0;
            d_i <= '0; d_n <= '0; d_acc <= '0; d_board_pending <= 1'b0; d_cap <= 1'b0; s4_issued <= 1'b0;
            m_req <= 1'b0; m_addr <= '0; m_size <= '0; m_wr <= 1'b0; m_wdata <= '0; m_cycle <= '0;
            mem_busy <= 1'b0; mem_is_rd <= 1'b0; ext_e <= 16'hffff;
            unknown_access <= 1'b0;
            q_pend <= 1'b0; q2 <= 1'b0; c_known <= 1'b0; r_lb <= '0; kc <= '0; q_addr <= '0; q_size <= '0; q_wr <= 1'b0; q_now <= '0;
            r_addr <= '0; r_wval <= '0; r_size <= '0; r_shift <= '0;
            r_wr <= 1'b0; r_periph <= 1'b0; r_sci4 <= 1'b0; r_latch <= 1'b0; r_swp <= 1'b0; r_mem <= 1'b0; r_onram <= 1'b0;
        end else if (res_n) begin
            if (tick) now <= now + 48'd1;
            if (lcd_4bit || p_trim) unknown_access <= 1'b1;
            // a memory request completes
            if (m_req && mem_ack) begin
                m_req <= 1'b0;
                mem_busy <= 1'b0;
                if (mem_is_rd && in_acc) begin rd_val <= mem_rdata; rd_have <= 1'b1; end
            end
            case (st)
                S_TOP, S_CYC: if (st == S_TOP && (unit_busy || top_pending)) begin
                    if (!unit_busy && !s4_due && !sched_busy) begin
                        if (midi_in[0] != rx_seen[0]) rx_seen[0] <= midi_in[0];
                        else rx_seen[1] <= midi_in[1];
                        st <= S_PUMP; ret <= S_TOP;
                    end
                end else if (run && !unit_busy && intc_settled) begin
                        if (skip != 10'd0) begin
                            skip <= skip - 10'd1;
                            st <= S_TOP;
                        end else if (new_acc) begin
                            if (!(a_ext && bsc_due) && (core_wr || !a_mem || !m_req)) begin
                                in_acc <= 1'b1;
                                key_a <= bus_a; key_ba <= bus_ba; key_wr <= core_wr; key_id <= bus_id;
                                r_addr <= acc_addr; r_wval <= acc_wval; r_size <= acc_size; r_shift <= acc_shift;
                                r_wr <= core_wr; r_periph <= a_periph; r_sci4 <= a_sci4; r_latch <= a_latch;
                                r_swp <= a_swp; r_mem <= a_mem; r_onram <= a_onram;
                                dev_done <= !(a_periph || a_sci4 || a_latch);
                                rd_have <= core_wr;
                                d_i <= '0; d_n <= '0; d_acc <= '0; d_board_pending <= 1'b0; d_cap <= 1'b0; s4_issued <= 1'b0;
                                if (a_periph && !checked_periph(acc_addr)) unknown_access <= 1'b1;
                                if (a_mem && acc_addr >= 32'h00c00000 && acc_addr < 32'h01000000) unknown_access <= 1'b1;
                                // memory reads start now; on-chip RAM is read on this clock
                                if (!core_wr && a_mem) begin
                                    m_req <= 1'b1; m_addr <= acc_addr; m_size <= acc_size; m_wr <= 1'b0; m_cycle <= now;
                                    mem_busy <= 1'b1; mem_is_rd <= 1'b1;
                                end
                                remaining <= 32'd0;
                                if (a_periph) begin
                                    // an on-chip peripheral: no external bus and no refresh, so the
                                    // cost is the lower bound (2 or 3 a bus cycle, as the BSC's query
                                    // gives without changing its state); this clock was its first cycle
                                    c_known <= 1'b1; remaining <= 32'(bsc_lb) - 32'd2;
                                    if (int_ack) begin taken_vec <= int_vec; st <= S_POST; end
                                    else st <= S_TOP;
                                end else if (!a_cost1) begin
                                    // this clock was the first wait cycle; the BSC answers next clock
                                    q_pend <= 1'b1; c_known <= 1'b0; r_lb <= bsc_lb; kc <= 7'd1;
                                    q_addr <= acc_addr; q_size <= acc_size; q_wr <= core_wr; q_now <= now;
                                    if (int_ack) begin taken_vec <= int_vec; st <= S_POST; end
                                    else st <= S_TOP;
                                end else
                                    c_known <= 1'b1;                          // the last cycle is this one
                            end
                        end else if (bus_req && same_key && !c_known) begin
                            if (kc + 7'd1 < r_lb) begin
                                kc <= kc + 7'd1;
                                if (int_ack) begin taken_vec <= int_vec; st <= S_POST; end
                                else st <= S_TOP;
                            end
                        end else if (bus_req && same_key && remaining != 32'd0) begin
                            remaining <= remaining - 32'd1;
                            if (int_ack) begin taken_vec <= int_vec; st <= S_POST; end
                            else st <= S_TOP;
                        end else if (bus_req && same_key) begin
                            if (!dev_done) begin
                                // the board's LCD bus read comes before a port E DR read with input pins
                                d_board_pending <= r_periph && !r_wr && pe_dr && port_e_io != 16'hffff;
                                st <= S_DEV;
                            end else if (!rd_have) begin
                                // on-chip RAM (read since the access started), or an SWP30 read now
                                if (r_onram) begin rd_val <= onram_q; rd_have <= 1'b1; end
                                else if (r_swp && !m_req && !mem_busy) begin
                                    m_req <= 1'b1; m_addr <= r_addr; m_size <= r_size; m_wr <= 1'b0; m_cycle <= now;
                                    mem_busy <= 1'b1; mem_is_rd <= 1'b1;
                                end
                            end else if (r_wr && mem_busy && !r_onram && !r_periph && !r_sci4 && !r_latch) begin
                                ;   // the previous write is still out
                            end else begin
                                // the CE clock of the last cycle
                                if (r_wr && (r_mem || r_swp)) begin
                                    m_req <= 1'b1; m_addr <= r_addr; m_size <= r_size; m_wr <= 1'b1; m_wdata <= bus_wdata;
                                    m_cycle <= now; mem_busy <= 1'b1; mem_is_rd <= 1'b0;
                                    if (r_swp && swp_hold) skip <= 10'd440;
                                end
                                in_acc <= 1'b0; queried <= 1'b0;
                                if (int_ack) begin taken_vec <= int_vec; st <= S_POST; end
                                else st <= S_TOP;
                            end
                        end else if (!bus_req) begin
                            in_acc <= 1'b0; queried <= 1'b0;
                            if (int_ack) begin taken_vec <= int_vec; st <= S_POST; end
                            else st <= S_TOP;
                        end
                end
                S_PUMP: if (!unit_busy && !sched_busy) st <= ret;
                S_POST: if (!unit_busy) begin st <= S_PUMP; ret <= S_TOP; end
                S_DEV: if (!unit_busy) begin
                    if (r_periph) begin
                        if (d_board_pending) begin
                            d_board_pending <= 1'b0;
                            if (!r_wr) ext_e <= b_rdata;
                            else begin dev_done <= 1'b1; st <= S_CYC; end
                        end else if (d_cap) begin
                            // the read value, after the operation's clocks (rdata_q)
                            if (dops[d_i - 3'd1].size8) d_acc[8 * (3 - dops[d_i - 3'd1].pos) +: 8] <= p_rdata[7:0];
                            else d_acc[16 * (1 - dops[d_i - 3'd1].pos[0]) +: 16] <= p_rdata;
                            d_cap <= 1'b0;
                        end else if (d_i < dops_n) begin
                            d_cap <= !r_wr;
                            d_i <= d_i + 3'd1;
                            st <= S_PUMP; ret <= S_DEV;
                        end else if (r_wr && (pe_dr || pe_ior) && port_e_io != 16'h0 && !d_board_pending && d_n == 3'd0) begin
                            d_board_pending <= 1'b1; d_n <= 3'd1;           // once, after the port's write
                        end else begin
                            if (!r_wr) begin rd_val <= d_val; rd_have <= 1'b1; end
                            dev_done <= 1'b1; st <= S_CYC;
                        end
                    end else if (r_sci4 && !s4_issued)
                        s4_issued <= 1'b1;                      // the SCI4 answers after its clocks (busy)
                    else begin
                        if (!r_wr) begin
                            rd_val <= (r_sci4 ? {24'h0, s4_rdata} : {24'h0, b_rdata[7:0]}) << r_shift;
                            rd_have <= 1'b1;
                        end
                        dev_done <= 1'b1; st <= S_CYC;
                    end
                end
                default: ;
            endcase
            // the BSC answers in two clocks (q_pend, q2); then the wait cycles left before the
            // access's last cycle: cost - 1 - the cycles so far (kc, one more if this clock was one)
            q2 <= q_pend && !bsc_hold;
            if (q_pend && !bsc_hold) q_pend <= 1'b0;
            if (q2) begin
                c_known <= 1'b1;
                remaining <= bsc_cost - 32'd1 - 32'(kc) - (ce ? 32'd1 : 32'd0);
            end
        end
    end
endmodule
