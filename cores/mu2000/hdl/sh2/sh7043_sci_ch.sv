// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: one channel of the SH7043's serial communication interface (SCI, hardware manual
// section 14) as the reference models it (S-MU2000 src/mame/cpu/sh_sci.cpp, BSD-3-Clause, Olivier
// Galibert and tarboh): lazy. The baud clock is an event every `divider` CPU cycles, aligned to a
// multiple of it when the clock starts, and the state machines step only at catch-up points (the
// CPU's internal_update), 16 events a bit, receive sampling at count 8.
//
// Built for what the MU2000 firmware uses (cut rules, cores/mu2000/docs/plan.md): asynchronous
// mode with the internal clock (SMR.CA = 0, SCR.CKE = 0), 7/8 data bits, parity, 1/2 stop bits.
// Not built: clocked synchronous mode, external clocks, the clock output, multiprocessor bits and
// DMA (the firmware writes SMR 0 and SCR 70). A program that sets CA or CKE gets wrong behaviour.
//
// Operations are applied one per clock with op_valid, in the reference's order (as the CMT):
//   0 register read, 1 register write (both at the CPU's current_cycles(), now - 1),
//   2 catch-up (internal_update) at now when op_at_now, else now - 1,
//   6 a receive line change (do_rx_w) at now - 1.
// The reference calls the CPU's internal_update() itself after clock starts, stops and event
// steps; the harness (or the scheduler) delivers those as their own catch-up operations.
//
// clock_start aligns the baud clock to the next multiple of the divider, (t / step + 1) * step
// in the reference. Here ph holds now mod divider, advanced on each tick; a write to SMR or BRR
// (a new divider) recomputes it from now by a 48-clock restoring division, with busy high
// meanwhile (the system, or the co-simulation harness, holds the next operation and the tick).
module sh7043_sci_ch (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        tick,       // now moves on by one after this clock
    input  logic        op_valid,
    input  logic [2:0]  op_kind,
    input  logic        op_at_now,
    input  logic [2:0]  op_off,     // register offset: 0 SMR, 1 BRR, 2 SCR, 3 TDR, 4 SSR, 5 RDR
    input  logic [7:0]  op_wdata,
    input  logic        op_rx,      // the receive line's new level (op_kind 6)
    output logic [7:0]  rdata,
    output logic [3:0]  raise,      // ERI, RXI, TXI, TEI raised by this clock's operation (bits 0-3)
    output logic        txd,        // the transmit line
    output logic [47:0] next_event, // the baud clock's next event (0: stopped)
    output logic        req,        // a write or receive-line op that called the CPU's internal_update
    output logic        busy,       // the divider phase is being recomputed (after an SMR/BRR write)
    output logic [31:0] dbg         // states, counters, clock state, bits (as the check's log prints the reference's)
);
    localparam logic [2:0] ST_IDLE = 3'd0, ST_START = 3'd1, ST_BIT = 3'd2, ST_PARITY = 3'd3,
                           ST_STOP = 3'd4, ST_LAST_TICK = 3'd5;
    localparam logic [1:0] CLK_TX = 2'd1, CLK_RX = 2'd2;

    typedef struct packed {
        logic [7:0]  smr, brr, scr, ssr, tdr, rdr, rsr, tsr;
        logic [2:0]  tx_state, rx_state;
        logic [3:0]  tx_bit, rx_bit;
        logic [1:0]  clock_state;
        logic        tx_parity, rx_parity;
        logic [3:0]  tx_cnt, rx_cnt;
        logic [47:0] clock_event;
        logic [16:0] clock_step;
        logic        rx_value, txd;
        logic        cu;             // this op called the CPU's internal_update (clock start or stop)
        logic [2:0]  ev_act;         // what the op does to clock_event (made on the next clock): EV_*
    } st_t;
    // clock_event after an operation: unchanged, 0, + step, the aligned start t - t mod step + step,
    // or that + step (a start then a tick in one catch-up)
    localparam logic [2:0] EV_KEEP = 3'd0, EV_ZERO = 3'd1, EV_STEP = 3'd2, EV_START = 3'd3, EV_START2 = 3'd4;

    st_t st, st_next;

    // now mod the divider, and its recomputation after a divider change
    logic [16:0] ph;
    logic [5:0]  dv_n;
    logic [17:0] dv_rem;
    wire  [16:0] stp = 17'((17'd2 << (2 * st.smr[1:0])) * (17'(st.brr) + 17'd1));
    assign busy = dv_n != 6'd0 || ev_pend;
    // the operation's time: now for an event's catch-up, else now - 1
    wire [47:0] op_t = (op_kind == 3'd2 && op_at_now) ? now : (now == 48'd0 ? 48'd0 : now - 48'd1);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ph <= 17'd0;
            dv_n <= 6'd0;
            dv_rem <= 18'd0;
        end else if (op_valid && op_kind == 3'd1 && op_off <= 3'd1) begin
            dv_n <= 6'd48;
            dv_rem <= 18'd0;
        end else if (dv_n != 6'd0) begin
            logic [17:0] r2;
            r2 = {dv_rem[16:0], now[dv_n - 6'd1]};
            if (r2 >= {1'b0, stp}) r2 = r2 - {1'b0, stp};
            dv_rem <= r2;
            dv_n <= dv_n - 6'd1;
            if (dv_n == 6'd1) ph <= r2[16:0];
        end else if (tick)
            ph <= (ph + 17'd1 == stp) ? 17'd0 : ph + 17'd1;
    end

    function automatic logic [16:0] divider(input st_t s);
        return 17'((17'd2 << (2 * s.smr[1:0])) * (17'(s.brr) + 17'd1));
    endfunction
    function automatic logic recv_error(input st_t s);
        return (s.ssr & 8'h38) != 8'h00;   // ORER, FER, PER
    endfunction

    always_comb begin
        st_t s;
        logic [47:0] t;
        logic [3:0] r;
        logic [7:0] rd;
        s = st;
        s.cu = 1'b0;
        s.ev_act = EV_KEEP;
        r = 4'h0;
        rd = 8'h00;
        t = op_t;
        if (op_valid) begin
            case (op_kind)
                3'd0: begin
                    case (op_off)
                        3'd0: rd = s.smr;
                        3'd1: rd = s.brr;
                        3'd2: rd = s.scr;
                        3'd3: rd = s.tdr;
                        3'd4: rd = s.ssr;
                        3'd5: rd = s.rdr;
                        default: rd = 8'h00;
                    endcase
                end
                3'd1: begin
                    case (op_off)
                        3'd0: s.smr = op_wdata;                  // clock_update: the divider follows SMR/BRR
                        3'd1: s.brr = op_wdata;
                        3'd2: scr_w(s, op_wdata, t, r);
                        3'd3: s.tdr = op_wdata;
                        3'd4: ssr_w(s, op_wdata, t, r);
                        default: ;
                    endcase
                end
                3'd2: internal_update(s, t, r);
                3'd6: rx_w(s, op_rx, t);
                default: ;
            endcase
        end
        rdata = rd;
        raise = r;
        req = op_valid && (op_kind == 3'd1 || op_kind == 3'd6) && s.cu;
        st_next = s;
    end

    // ---- the reference's functions, in its order --------------------------------------------

    task automatic clock_start(inout st_t s, input logic [1:0] mode, input logic [47:0] t);
        logic [16:0] step;
        if ((s.clock_state & mode) != 2'b00) return;
        if (mode == CLK_TX) s.tx_cnt = 4'd15;
        else s.rx_cnt = 4'd15;
        s.clock_state = s.clock_state | mode;
        if (s.clock_state != mode) return;
        // INTERNAL_ASYNC
        step = divider(s);
        s.clock_step = step;
        s.ev_act = EV_START;
        s.cu = 1'b1;
    endtask

    // t mod the divider, for t = now or now - 1 (from ph = now mod the divider)
    function automatic logic [16:0] t_mod(input logic [47:0] t);
        if (t == now) return ph;
        return ph == 17'd0 ? stp - 17'd1 : ph - 17'd1;
    endfunction

    task automatic clock_stop(inout st_t s, input logic [1:0] mode);
        s.clock_state = s.clock_state & ~mode;
        if (s.clock_state == 2'b00) begin
            s.ev_act = EV_ZERO;
            s.clock_step = 17'd0;
        end
        s.cu = 1'b1;
    endtask

    task automatic tx_start(inout st_t s, input logic [47:0] t, inout logic [3:0] r);
        s.ssr = s.ssr | 8'h80;                       // TDRE
        s.tsr = s.tdr;
        s.tx_parity = s.smr[4] ? 1'b0 : 1'b1;        // OE
        if (s.scr[7]) r[2] = 1'b1;                   // TIE: TXI
        s.tx_state = ST_START;
        s.tx_bit = 4'd1;
        clock_start(s, CLK_TX, t);
    endtask

    task automatic tx_async_step(inout st_t s, input logic [47:0] t, inout logic [3:0] r);
        case (s.tx_state)
            ST_START: begin
                s.txd = 1'b0;
                s.tx_state = ST_BIT;
                s.tx_bit = s.smr[6] ? 4'd7 : 4'd8;       // CHR
            end
            ST_BIT: begin
                s.tx_parity = s.tx_parity ^ s.tsr[0];
                s.txd = s.tsr[0];
                s.tsr = s.tsr >> 1;
                s.tx_bit = s.tx_bit - 4'd1;
                if (s.tx_bit == 4'd0) begin
                    if (s.smr[5]) begin s.tx_state = ST_PARITY; s.tx_bit = 4'd1; end   // PE
                    else begin s.tx_state = ST_STOP; s.tx_bit = s.smr[3] ? 4'd2 : 4'd1; end
                end
            end
            ST_PARITY: begin
                s.txd = s.tx_parity;
                s.tx_state = ST_STOP;
                s.tx_bit = s.smr[3] ? 4'd2 : 4'd1;
            end
            ST_STOP: begin
                s.txd = 1'b1;
                s.tx_bit = s.tx_bit - 4'd1;
                if (s.tx_bit == 4'd0) begin
                    if (!s.ssr[7]) tx_start(s, t, r);
                    else begin s.tx_state = ST_LAST_TICK; s.tx_bit = 4'd0; end
                end
            end
            ST_LAST_TICK: begin
                s.tx_state = ST_IDLE;
                s.tx_bit = 4'd0;
                clock_stop(s, CLK_TX);
                s.txd = 1'b1;
                s.ssr = s.ssr | 8'h04;                   // TEND
                if (s.scr[2]) r[3] = 1'b1;               // TEIE: TEI
                if (s.scr[5] && !s.ssr[7]) tx_start(s, t, r);
            end
            default: ;
        endcase
    endtask

    task automatic rx_start(inout st_t s, input logic [47:0] t);
        s.rx_parity = s.smr[4] ? 1'b0 : 1'b1;
        s.rsr = 8'h00;
        s.rx_state = ST_START;
        s.rx_bit = 4'd1;
        if (!s.rx_value) clock_start(s, CLK_RX, t);
    endtask

    task automatic rx_done(inout st_t s, input logic [47:0] t, inout logic [3:0] r);
        if (!s.ssr[4]) begin                         // not FER
            if (s.smr[5] && s.rx_parity) s.ssr = s.ssr | 8'h08;           // PER
            else if (s.ssr[6]) s.ssr = s.ssr | 8'h20;                     // ORER
            else begin s.ssr = s.ssr | 8'h40; s.rdr = s.rsr; end          // RDRF
        end
        if (s.scr[6]) begin                          // RIE
            if (recv_error(s)) r[0] = 1'b1;
            else r[1] = 1'b1;
        end
        if (s.scr[4] && !recv_error(s)) rx_start(s, t);
        else begin
            clock_stop(s, CLK_RX);
            s.rx_state = ST_IDLE;
        end
    endtask

    task automatic rx_async_step(inout st_t s, input logic [47:0] t, inout logic [3:0] r);
        case (s.rx_state)
            ST_START: begin
                if (s.rx_value) clock_stop(s, CLK_RX);
                else begin
                    s.rx_state = ST_BIT;
                    s.rx_bit = s.smr[6] ? 4'd7 : 4'd8;
                end
            end
            ST_BIT: begin
                s.rx_parity = s.rx_parity ^ s.rx_value;
                s.rsr = s.rsr >> 1;
                if (s.rx_value) begin
                    s.rx_parity = !s.rx_parity;
                    s.rsr = s.rsr | (s.smr[6] ? 8'h40 : 8'h80);
                end
                s.rx_bit = s.rx_bit - 4'd1;
                if (s.rx_bit == 4'd0) begin
                    if (s.smr[5]) begin s.rx_state = ST_PARITY; s.rx_bit = 4'd1; end
                    else begin s.rx_state = ST_STOP; s.rx_bit = 4'd1; end
                end
            end
            ST_PARITY: begin
                s.rx_parity = s.rx_parity ^ s.rx_value;
                s.rx_state = ST_STOP;
                s.rx_bit = 4'd1;
            end
            ST_STOP: begin
                if (!s.rx_value) s.ssr = s.ssr | 8'h10;                       // FER
                else if (s.smr[5] && s.rx_parity) s.ssr = s.ssr | 8'h08;      // PER
                rx_done(s, t, r);
            end
            default: ;
        endcase
    endtask

    task automatic internal_update(inout st_t s, input logic [47:0] t, inout logic [3:0] r);
        if (s.clock_event == 48'd0 || t < s.clock_event) return;
        if (s.clock_state[0]) begin                 // tx_async_tick
            s.tx_cnt = s.tx_cnt + 4'd1;
            if (s.tx_cnt == 4'd0) tx_async_step(s, t, r);
        end
        if (s.clock_state[1]) begin                 // rx_async_tick
            s.rx_cnt = s.rx_cnt + 4'd1;
            if (s.rx_cnt == 4'd8) rx_async_step(s, t, r);
        end
        if (s.clock_state != 2'b00) begin
            if (s.clock_step != 17'd0) s.ev_act = s.ev_act == EV_START ? EV_START2 : EV_STEP;
            else s.ev_act = EV_ZERO;
        end else
            s.ev_act = EV_ZERO;
    endtask

    task automatic scr_w(inout st_t s, input logic [7:0] d, input logic [47:0] t, inout logic [3:0] r);
        logic [7:0] delta;
        delta = s.scr ^ d;
        s.scr = d;
        if (delta[4] && !s.scr[4]) begin            // RE cleared
            s.rx_state = ST_IDLE;
            clock_stop(s, CLK_RX);
        end
        if (delta[4] && s.scr[4] && s.rx_state == ST_IDLE && !recv_error(s)) rx_start(s, t);
        if (delta[7] && s.scr[7] && s.ssr[7]) r[2] = 1'b1;     // TIE with TDRE
        if (delta[2] && s.scr[2] && s.ssr[2]) r[3] = 1'b1;     // TEIE with TEND
        if (delta[6] && s.scr[6] && s.ssr[6]) r[1] = 1'b1;     // RIE with RDRF
        if (delta[6] && s.scr[6] && recv_error(s)) r[0] = 1'b1;
    endtask

    task automatic ssr_w(inout st_t s, input logic [7:0] din, input logic [47:0] t, inout logic [3:0] r);
        logic [7:0] d;
        d = din;
        if (!s.scr[5]) begin                         // not TE: TDRE stays set
            d = d | 8'h80;
            s.ssr = s.ssr | 8'h80;
        end
        if (s.ssr[7] && !d[7]) s.ssr = s.ssr & ~8'h04;   // TDRE cleared: TEND cleared
        s.ssr = ((s.ssr & ~8'h01) | (d & 8'h01)) & (d | 8'h07);
        if (s.tx_state == ST_IDLE && !s.ssr[7]) tx_start(s, t, r);
        if (s.scr[4] && s.rx_state == ST_IDLE && !recv_error(s)) rx_start(s, t);
    endtask

    task automatic rx_w(inout st_t s, input logic v, input logic [47:0] t);
        if (v != s.rx_value && s.clock_state[1])
            if (s.rx_cnt == 4'd1 || s.rx_cnt == 4'd15) s.rx_cnt = 4'd0;
        s.rx_value = v;
        if (!s.rx_value && !s.clock_state[1] && s.rx_state != ST_IDLE) clock_start(s, CLK_RX, t);
    endtask

    assign txd = st.txd;
    assign next_event = st.clock_event;
    assign dbg = {4'(st.rx_bit), 4'(st.tx_bit), 2'b00, st.clock_state, st.rx_cnt, st.tx_cnt, 1'b0, st.rx_state, 1'b0, st.tx_state};

    // the clock after an operation that changed clock_event: the sum (busy meanwhile)
    logic        ev_pend;
    logic [2:0]  ev_act_r;
    logic [47:0] ev_t_r;
    logic [16:0] ev_mod_r;
    logic [47:0] ev_new;
    always_comb
        case (ev_act_r)
            EV_ZERO:   ev_new = 48'd0;
            EV_STEP:   ev_new = st.clock_event + 48'(st.clock_step);
            EV_START:  ev_new = ev_t_r - 48'(ev_mod_r) + 48'(st.clock_step);
            EV_START2: ev_new = ev_t_r - 48'(ev_mod_r) + 48'({st.clock_step, 1'b0});
            default:   ev_new = st.clock_event;
        endcase
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= '0;
            st.tdr <= 8'hff;
            st.ssr <= 8'h84;
            st.brr <= 8'hff;
            st.tsr <= 8'hff;
            st.rx_value <= 1'b1;
            st.txd <= 1'b1;
            ev_pend <= 1'b0; ev_act_r <= EV_KEEP; ev_t_r <= '0; ev_mod_r <= '0;
        end else begin
            st <= st_next;
            ev_pend <= 1'b0;
            if (op_valid && st_next.ev_act != EV_KEEP) begin
                ev_pend <= 1'b1;
                ev_act_r <= st_next.ev_act;
                ev_t_r <= op_t;
                ev_mod_r <= t_mod(op_t);
            end
            if (ev_pend) st.clock_event <= ev_new;
        end
    end
endmodule
