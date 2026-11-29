// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: one channel of the SH7043's multifunction timer pulse unit (MTU, hardware manual
// section 12) as the reference models it (S-MU2000 src/mame/cpu/sh_mtu.cpp, BSD-3-Clause,
// Olivier Galibert and tarboh): up-counting on an internal clock (phi/1 ... phi/1024, with the
// clock edge phase), clearing on a TGR, compare flags and the overflow flag, lazily updated. The
// counter and TSR change only at the reference's update points (register writes, a TCNT read,
// enable changes, an event of the channel); its events are the next enabled compare match or
// overflow, as recalc_event() computes them. The counter is also stepped eagerly every CPU cycle
// (e: its value at now - 1; u: compare/overflow flags it raised since the last update), so an
// update point is a copy, not the reference's modulo arithmetic. Not modelled (the firmware does
// not use them): external and chained clocks (the reference does not count with them either),
// PWM and phase-counting modes, buffer operation, TCNT down-counting.
//
// An update at now - 1 after one at now in the same cycle (an event, then a CPU access) is a no-op,
// as the reference does with patch 0005 (its unsigned delta wrapped there); a TCNT write or an
// enable in that cycle does not count the cycle again.
//
// The reference's TSR write is tsr = (data & 0x80) | (tsr & ~data & 0x7f): writing 1 clears a
// flag, where the chip clears on writing 0 after reading 1 (a real-hardware item in the plan).
module sh7043_mtu_ch #(
    parameter int TGRS = 4,          // TGRA-D (channels 0, 3, 4) or TGRA-B (1, 2)
    parameter logic [7:0] TIER_MASK = 8'h60,
    parameter logic [7:0] IRQ_BASE = 8'd88,
    // clock per TPSC: 0-11 = phi/1..phi/2048 as log2, 15 = an external or chained clock
    parameter logic [3:0] CT0 = 0, CT1 = 2, CT2 = 4, CT3 = 6, CT4 = 15, CT5 = 15, CT6 = 15, CT7 = 15
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        tick,
    input  logic        op_valid,
    input  logic [3:0]  op_kind,     // 0 read, 1 write, 2 catch-up, 3 enable
    input  logic        op_at_now,   // catch-up at now (an event tick), else now - 1
    input  logic [3:0]  op_reg,      // 0 TCR, 1 TMDR, 2 TIOR, 3 TIER, 4 TSR, 5 TCNT, 8-11 TGRA-D
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    input  logic        op_enable,
    output logic [15:0] rdata,
    output logic [5:0]  raise,       // this op raised: TGIA-D, TCIV (bit 4)
    output logic [47:0] event_time,
    output logic        busy,        // the recalc clocks after a write, a catch-up or an enable change
    output logic        req          // the op calls the CPU's internal_update (recalc_event from a write: active, event changed)
);
    typedef struct packed {
        logic [7:0]  tcr, tmdr, tior, tier, tsr;
        logic [15:0] tcnt;
        logic [15:0] tgr0, tgr1, tgr2, tgr3;
        logic        clock_ok;       // an internal clock (the reference's clock_type DIV_1)
        logic [3:0]  div;
        logic [15:0] phase;
        logic [2:0]  clr;            // 0-3 TGR clearing, 4 none, 5 external
        logic [16:0] cc;             // the reference's m_counter_cycle
        logic [47:0] ev;
        logic        active;
        logic [15:0] e;              // eager counter at now - 1
        logic [4:0]  u;              // eager flags since the last update (A-D, V)
        logic        skip;           // updated at now: the next tick does not step again
    } st_t;

    st_t st, st_next;

    function automatic logic [15:0] tgr_of(input st_t s, input int i);
        case (i) 0: return s.tgr0; 1: return s.tgr1; 2: return s.tgr2; default: return s.tgr3; endcase
    endfunction
    function automatic logic irq_ok(input int i);   // the reference's m_interrupt[i] != -1
        if (i == 2) return !TIER_MASK[2];
        if (i == 3) return !TIER_MASK[3];
        return 1'b1;
    endfunction
    function automatic logic [3:0] ct_of(input logic [2:0] tpsc);
        case (tpsc) 0: return CT0; 1: return CT1; 2: return CT2; 3: return CT3;
                    4: return CT4; 5: return CT5; 6: return CT6; default: return CT7; endcase
    endfunction

    // one count step from v (the reference's update_counter with delta = 1)
    task automatic step(input st_t s, inout logic [15:0] v, inout logic [4:0] fl);
        logic [16:0] tt;
        logic [15:0] prev, nv;
        prev = v;
        tt = {1'b0, v} + 17'd1;
        if ({1'b0, prev} >= s.cc) nv = (tt >= 17'h10000) ? 16'h0 : tt[15:0];
        else nv = (tt == s.cc) ? 16'h0 : tt[15:0];
        for (int i = 0; i < TGRS; i++) begin
            logic [15:0] cmp;
            logic m;
            cmp = tgr_of(s, i) + 16'd1;
            m = (nv == cmp) || (tt == {1'b0, cmp} && tt == s.cc);
            if (!m) begin
                if ({1'b0, prev} >= s.cc)
                    m = (cmp > prev && tt >= {1'b0, cmp}) ||
                        ({1'b0, cmp} <= s.cc && {1'b0, nv} < s.cc && prev == 16'hffff && cmp == 16'h0);
                else if ({1'b0, cmp} <= s.cc)
                    m = s.cc == 17'd1 || (prev < cmp && tt >= {1'b0, cmp}) || (nv <= prev && nv >= cmp);
            end
            if (m) fl[i] = 1'b1;
        end
        if (tt >= 17'h10000 && (s.cc == 17'h10000 || {1'b0, prev} >= s.cc)) fl[4] = 1'b1;
        v = nv;
    endtask

    // does the eager counter step at now (the scaled time changes from now - 1 to now)
    // ((now - 1 + phase) >> div) != ((now + phase) >> div): the low div bits of now + phase are 0
    // (div <= 11, phase < 2^div, so 16 bits of now suffice)
    function automatic logic steps_at_now(input st_t s);
        logic [15:0] x, m;
        if (!s.active || !s.clock_ok || now == 48'd0) return 1'b0;
        x = now[15:0] + s.phase;
        m = (16'd1 << s.div) - 16'd1;
        return (x & m) == 16'd0;
    endfunction

    // the reference's update_counter(x), x = now - 1 or now
    task automatic update(inout st_t s, input logic at_now, inout logic [5:0] rs);
        logic [15:0] v;
        logic [4:0] fl;
        if (!s.clock_ok || !s.active) return;
        v = s.e; fl = s.u;
        if (at_now && !s.skip && steps_at_now(s)) step(s, v, fl);
        s.tcnt = v;
        s.tsr = s.tsr | {3'b000, fl};
        for (int i = 0; i < TGRS; i++)
            if (fl[i] && s.tier[i] && irq_ok(i)) rs[i] = 1'b1;
        if (fl[4] && s.tier[4]) rs[4] = 1'b1;
        s.e = v; s.u = 5'b0;
        if (at_now) s.skip = 1'b1;
    endtask

    // the reference's recalc_event(cur), in three clocks after the operation (rec_*): the clear
    // compare and the delay to the next enabled match or overflow; then
    // ((((cur + 2^div - phase) >> div) + delay - 1) << div) + phase in two clocks without 48-bit
    // shifters. NO_EV: no event (stopped, an external clock, or nothing enabled).
    localparam logic [31:0] NO_EV = 32'hffffffff;
    // the delays to the overflow (index 4) and to each compare (0-3), NO_EV when not enabled; the
    // delay is their minimum (taken a clock later)
    task automatic rec_delay(inout st_t s, output logic [4:0][31:0] nd);
        for (int i = 0; i < 5; i++) nd[i] = NO_EV;
        if (!s.active || !s.clock_ok) return;
        s.cc = s.clr < 3'd4 ? {1'b0, tgr_of(s, int'(s.clr))} + 17'd1 : 17'h10000;
        if (s.tier[4] && (s.cc == 17'h10000 || {1'b0, s.tcnt} >= s.cc))
            nd[4] = 32'h10000 - {16'h0, s.tcnt};
        for (int i = 0; i < TGRS; i++)
            if (s.tier[i] && irq_ok(i)) begin
                logic [15:0] cmp;
                cmp = tgr_of(s, i) + 16'd1;
                if (cmp > s.tcnt) begin
                    if ({1'b0, s.tcnt} >= s.cc || {1'b0, cmp} <= s.cc) nd[i] = {16'h0, cmp} - {16'h0, s.tcnt};
                end else if ({1'b0, cmp} <= s.cc) begin
                    if ({1'b0, s.tcnt} < s.cc) nd[i] = ({15'h0, s.cc} - {16'h0, s.tcnt}) + {16'h0, cmp};
                    else nd[i] = (32'h10000 - {16'h0, s.tcnt}) + {16'h0, cmp};
                end
            end
    endtask

    // One operation a clock, in the reference's order: the update (update_counter) if the
    // operation makes one, then the register change, then recalc_event if it makes one. Each of
    // the three is built once (Quartus makes a copy per call site).
    logic [2:0]  ph;                 // 0: idle or a one-clock operation; 1-4: the recalc clocks
    st_t         s_r;
    logic [47:0] cur_r, x_r, dsh_r;
    logic [31:0] delay_r;
    logic        req_k;               // the operation was a write or an enable change (req)
    logic        do_rec_c;
    logic [47:0] rec_cur_c;
    assign busy = ph != 3'd0;
    logic [4:0][31:0] nd_r;

    always_comb begin
        st_t s;
        logic [5:0] rs;
        logic [15:0] rd;
        logic [47:0] tm1, rec_cur;
        logic do_upd, upd_now, do_rec, due;
        s = st; rs = 6'b0; rd = 16'h0;
        tm1 = (now == 48'd0) ? 48'd0 : now - 48'd1;
        due = s.ev != 48'd0 && (op_at_now ? now : tm1) >= s.ev;
        do_upd = 1'b0; upd_now = 1'b0; do_rec = 1'b0; rec_cur = tm1;
        if (op_valid)
            case (op_kind)
                4'd0: do_upd = op_reg == 4'd5;
                4'd1: begin
                    do_upd = op_reg == 4'd0 || (op_reg >= 4'd3 && op_reg <= 4'd5) || (op_reg >= 4'd8 && op_reg <= 4'd11);
                    do_rec = do_upd;
                end
                4'd2: begin do_upd = due; upd_now = s.ev == now; do_rec = due; rec_cur = s.ev; end
                4'd3: begin do_upd = 1'b1; do_rec = 1'b1; end
                default: ;
            endcase
        if (do_upd) update(s, upd_now, rs);
        if (op_valid) begin
            case (op_kind)
                4'd0: case (op_reg)
                    4'd0: rd = {8'h0, s.tcr};
                    4'd1: rd = {8'h0, s.tmdr};
                    4'd2: rd = {8'h0, s.tior};
                    4'd3: rd = {8'h0, s.tier};
                    4'd4: rd = {8'h0, s.tsr};
                    4'd5: rd = (s.tmdr[3:0] != 4'h0) ? 16'h0 : s.tcnt;
                    4'd8: rd = s.tgr0;
                    4'd9: rd = s.tgr1;
                    4'd10: rd = s.tgr2;
                    4'd11: rd = s.tgr3;
                    default: rd = 16'h0;
                endcase
                4'd1: case (op_reg)
                    4'd0: begin
                        logic [3:0] ct;
                        s.tcr = op_wdata[7:0];
                        case (s.tcr[6:5])
                            2'b00: s.clr = 3'd4;
                            2'b01, 2'b10: s.clr = 3'((s.tcr[5] ? 0 : 1) + ((TGRS > 2 && s.tcr[7]) ? 2 : 0));
                            default: s.clr = 3'd5;
                        endcase
                        ct = ct_of(s.tcr[2:0]);
                        if (ct != 4'd15) begin
                            s.clock_ok = 1'b1;
                            s.div = ct;
                            if (ct == 4'd0) s.phase = 16'd0;
                            else case (s.tcr[4:3])
                                2'b00: s.phase = 16'd0;
                                2'b01: s.phase = 16'd1 << (ct - 4'd1);
                                default: begin s.phase = 16'd0; s.div = ct - 4'd1; end
                            endcase
                        end else begin
                            s.clock_ok = 1'b0; s.div = 4'd0; s.phase = 16'd0;
                        end
                    end
                    4'd1: s.tmdr = op_wdata[7:0];
                    4'd2: s.tior = op_wdata[7:0];
                    4'd3: s.tier = op_wdata[7:0];
                    4'd4: s.tsr = (op_wdata[7:0] & 8'h80) | (s.tsr & ~op_wdata[7:0] & 8'h7f);
                    4'd5: begin s.tcnt = (s.tcnt & ~op_wmask) | (op_wdata & op_wmask); s.e = s.tcnt; s.u = 5'b0; end
                    4'd8: s.tgr0 = (s.tgr0 & ~op_wmask) | (op_wdata & op_wmask);
                    4'd9: s.tgr1 = (s.tgr1 & ~op_wmask) | (op_wdata & op_wmask);
                    4'd10: s.tgr2 = (s.tgr2 & ~op_wmask) | (op_wdata & op_wmask);
                    4'd11: s.tgr3 = (s.tgr3 & ~op_wmask) | (op_wdata & op_wmask);
                    default: ;
                endcase
                4'd3: begin
                    if (op_enable != s.active) begin s.e = s.tcnt; s.u = 5'b0; end
                    s.active = op_enable;
                end
                default: ;
            endcase
        end
        rdata = rd;
        raise = rs;
        do_rec_c = do_rec;
        rec_cur_c = rec_cur;
        st_next = s;
    end

    // the recalc clocks
    logic [47:0] m_r, ev_new;
    logic [4:0][31:0] nd_c;
    logic [31:0] delay_c;
    st_t         s_d;
    always_comb begin
        s_d = s_r;
        rec_delay(s_d, nd_c);
        // the minimum as a tree on 18 bits (a delay is at most 2^17; NO_EV maps to all ones)
        begin
            logic [17:0] d [5];
            logic [17:0] m01, m23, m4;
            for (int i = 0; i < 5; i++) d[i] = nd_r[i] == NO_EV ? 18'h3ffff : nd_r[i][17:0];
            m01 = d[0] < d[1] ? d[0] : d[1];
            m23 = d[2] < d[3] ? d[2] : d[3];
            m4 = m01 < m23 ? m01 : m23;
            m4 = m4 < d[4] ? m4 : d[4];
            delay_c = m4 == 18'h3ffff ? NO_EV : {14'h0, m4};
        end
        m_r = 48'((16'd1 << s_r.div) - 16'd1);
        ev_new = delay_r == NO_EV ? 48'd0 : (x_r & ~m_r) + dsh_r + 48'(s_r.phase);
    end
    assign req = ph == 3'd4 && req_k && s_r.active && ev_new != st.ev;

    assign event_time = st.ev;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= '0;
            st.tmdr <= 8'hc0;
            st.tier <= 8'h40 & TIER_MASK;
            st.tsr <= 8'hc0;
            st.tgr0 <= 16'hffff; st.tgr1 <= 16'hffff; st.tgr2 <= 16'hffff; st.tgr3 <= 16'hffff;
            st.clock_ok <= 1'b1;
            st.clr <= 3'd4;
            st.cc <= 17'd1;
            ph <= 3'd0; s_r <= '0; for (int i = 0; i < 5; i++) nd_r[i] <= '0; cur_r <= '0; x_r <= '0; dsh_r <= '0; delay_r <= '0; req_k <= 1'b0;
        end else begin
            case (ph)
                3'd0: if (op_valid) begin
                    if (do_rec_c) begin
                        s_r <= st_next; cur_r <= rec_cur_c; ph <= 3'd1;
                        req_k <= op_kind == 4'd1 || op_kind == 4'd3;
                    end else
                        st <= st_next;
                end else if (tick) begin
                    // the eager counter moves to now (unless an update at now already did); no
                    // operation is ever on a tick clock
                    if (st.skip) st.skip <= 1'b0;
                    else if (steps_at_now(st)) begin
                        logic [15:0] v;
                        logic [4:0] fl;
                        v = st.e; fl = st.u;
                        step(st, v, fl);
                        st.e <= v; st.u <= fl;
                    end
                end
                3'd1: begin s_r <= s_d; for (int i = 0; i < 5; i++) nd_r[i] <= nd_c[i]; ph <= 3'd2; end
                3'd2: begin delay_r <= delay_c; ph <= 3'd3; end
                3'd3: begin
                    x_r <= cur_r + m_r + 48'd1 - 48'(s_r.phase);
                    dsh_r <= 48'(delay_r - 32'd1) << s_r.div;
                    ph <= 3'd4;
                end
                default: begin
                    st <= s_r;
                    st.ev <= (!s_r.active || !s_r.clock_ok) ? 48'd0 : ev_new;
                    ph <= 3'd0;
                end
            endcase
        end
    end
endmodule
