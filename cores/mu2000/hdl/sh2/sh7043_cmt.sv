// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the SH7043's compare match timer (CMT, hardware manual section 17), two channels, as
// the reference models it (S-MU2000 src/mame/cpu/sh_cmt.cpp, BSD-3-Clause, Olivier Galibert and
// tarboh): lazy. The counter and the compare-match flag change only at "catch-up" points: a read
// of CMCSR/CMCNT (at the CPU's time - 1, MAME's current_cycles()), an event tick (at the event's
// time) and the global internal_update() after some register writes (at time - 1). A CMCSR write
// that lands after a match the timer has not caught up with moves past it without setting CMF, as
// in the reference. Real hardware sets CMF at the match (a real-hardware item in the plan).
//
// Operations are applied one per clock with op_valid, in the reference's order; tick advances the
// virtual time (now -> now + 1) and may share a clock with nothing else. The next-match time is
// kept two ways per channel: ne (the reference's m_next_event, advanced only at catch-up points)
// and nx, the first match after now - 1 (ne itself once ne lies after now - 1), advanced on every
// tick, so that a catch-up is a compare and an add, never a loop.
module sh7043_cmt (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,        // virtual time (CPU cycles since reset)
    input  logic        tick,       // now advances by one after this clock
    input  logic        op_valid,
    input  logic [1:0]  op_kind,    // 0 read, 1 write, 2 catch-up of both channels
    input  logic        op_at_now,  // catch-up time is now (an event tick), else now - 1
    input  logic [3:0]  op_off,     // register offset from FFFF83D0 (even)
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    output logic [15:0] rdata,      // read value of this clock's read
    output logic [1:0]  irq,        // CMI0/CMI1 raised by this clock's operation (CMIE set)
    output logic        cu_after,   // the write calls the CPU's internal_update (CMSTR, CMCNT, CMCOR)
    output logic [47:0] next_event  // earliest next event of a channel with CMIE (0: none)
);
    logic [15:0] str;
    logic [15:0] csr [2];
    logic [15:0] cnt [2];
    logic [15:0] cor [2];
    logic [47:0] ne  [2];
    logic [47:0] nx  [2];

    function automatic [4:0] cks_shift(input logic [15:0] c);
        return 5'd3 + 5'(2 * c[1:0]);
    endfunction

    // the state as one record so an operation is a function of it
    typedef struct packed {
        logic [15:0] str;
        logic [15:0] csr0, csr1, cnt0, cnt1, cor0, cor1;
        logic [47:0] ne0, ne1, nx0, nx1;
    } st_t;

    function automatic st_t get_st();
        // field order of st_t (Quartus 17 takes no assignment pattern of variables)
        return st_t'({str, csr[0], csr[1], cnt[0], cnt[1], cor[0], cor[1], ne[0], ne[1], nx[0], nx[1]});
    endfunction

    st_t st_next;

    // One operation a clock, in the reference's order, with each step built once a channel
    // (Quartus makes a copy per call site): catch_up (which ends in cnt_update when it fires),
    // cnt_update (a second one after catch_up's changes nothing), the register change,
    // compute_next_event.
    always_comb begin
        st_t s;
        logic [47:0] t;
        logic [1:0] ir, do_catch, do_cnt, do_nef;
        logic [15:0] rd, old_str;
        logic cu;
        s = get_st();
        ir = 2'b00; rd = 16'h0; cu = 1'b0;
        do_catch = 2'b00; do_cnt = 2'b00; do_nef = 2'b00;
        old_str = s.str;
        t = (op_kind == 2'd2 && op_at_now) ? now : (now == 48'd0 ? 48'd0 : now - 48'd1);
        if (op_valid)
            case (op_kind)
                2'd0: case (op_off)
                    4'h2: do_catch[0] = 1'b1;
                    4'h4: begin do_catch[0] = 1'b1; do_cnt[0] = 1'b1; end
                    4'h8: do_catch[1] = 1'b1;
                    4'ha: begin do_catch[1] = 1'b1; do_cnt[1] = 1'b1; end
                    default: ;
                endcase
                2'd1: case (op_off)
                    4'h0: do_cnt = 2'b11;
                    4'h2: do_cnt[0] = 1'b1;
                    4'h8: do_cnt[1] = 1'b1;
                    4'h4: do_nef[0] = 1'b1;
                    4'ha: do_nef[1] = 1'b1;
                    4'h6: begin do_cnt[0] = 1'b1; do_nef[0] = 1'b1; end
                    4'hc: begin do_cnt[1] = 1'b1; do_nef[1] = 1'b1; end
                    default: ;
                endcase
                2'd2: do_catch = 2'b11;
                default: ;
            endcase
        for (int ch = 0; ch < 2; ch++) begin
            logic [47:0] n;
            logic fired;
            n = ch ? s.ne1 : s.ne0;
            fired = do_catch[ch] && n != 48'd0 && t >= n;
            if (fired) begin
                if (ch) begin s.csr1 = s.csr1 | 16'h0080; if (s.csr1[6]) ir[1] = 1'b1; end
                else    begin s.csr0 = s.csr0 | 16'h0080; if (s.csr0[6]) ir[0] = 1'b1; end
            end
            if (fired || do_cnt[ch]) cnt_update(s, ch, t);
        end
        if (op_valid && op_kind == 2'd1)
            case (op_off)
                4'h0: begin s.str = (s.str & ~op_wmask) | (op_wdata & op_wmask); cu = 1'b1; end
                4'h2: s.csr0 = (s.csr0 & ~op_wmask) | (op_wdata & op_wmask);
                4'h8: s.csr1 = (s.csr1 & ~op_wmask) | (op_wdata & op_wmask);
                4'h4: s.cnt0 = (s.cnt0 & ~op_wmask) | (op_wdata & op_wmask);
                4'ha: s.cnt1 = (s.cnt1 & ~op_wmask) | (op_wdata & op_wmask);
                4'h6: s.cor0 = (s.cor0 & ~op_wmask) | (op_wdata & op_wmask);
                4'hc: s.cor1 = (s.cor1 & ~op_wmask) | (op_wdata & op_wmask);
                default: ;
            endcase
        for (int ch = 0; ch < 2; ch++) begin
            logic start, stop;
            start = op_valid && op_kind == 2'd1 && op_off == 4'h0 && !old_str[ch] && s.str[ch];
            stop  = op_valid && op_kind == 2'd1 && op_off == 4'h0 && !s.str[ch];
            if (start || (do_nef[ch] && s.str[ch])) begin
                next_event_from(s, ch, t);
                cu = 1'b1;
            end else if (stop) begin
                if (ch) begin s.ne1 = 48'd0; s.nx1 = 48'd0; end
                else    begin s.ne0 = 48'd0; s.nx0 = 48'd0; end
            end
        end
        if (op_valid && op_kind == 2'd0)
            case (op_off)
                4'h0: rd = s.str;
                4'h2: rd = s.csr0;
                4'h4: rd = s.cnt0;
                4'h6: rd = s.cor0;
                4'h8: rd = s.csr1;
                4'ha: rd = s.cnt1;
                4'hc: rd = s.cor1;
                default: rd = 16'h0;
            endcase
        // ne is the anchor of the match times: once it lies after now - 1 it is the next match, and
        // later matches follow it with the (possibly new) step; nx follows from there
        begin
            logic [47:0] tm1;
            tm1 = (now == 48'd0) ? 48'd0 : now - 48'd1;
            if (s.ne0 != 48'd0 && s.ne0 > tm1) s.nx0 = s.ne0;
            if (s.ne1 != 48'd0 && s.ne1 > tm1) s.nx1 = s.ne1;
        end
        rdata = rd;
        irq = ir;
        cu_after = cu;
        st_next = s;
    end

    // the reference's catch_up(): a match not yet seen sets CMF (and raises CMI with CMIE)
    task automatic catch_up(inout st_t s, input int ch, input logic [47:0] t, inout logic [1:0] ir);
        logic [47:0] n;
        n = ch ? s.ne1 : s.ne0;
        if (n != 48'd0 && t >= n) begin
            if (ch) begin s.csr1 = s.csr1 | 16'h0080; if (s.csr1[6]) ir[1] = 1'b1; end
            else    begin s.csr0 = s.csr0 | 16'h0080; if (s.csr0[6]) ir[0] = 1'b1; end
            cnt_update(s, ch, t);
        end
    endtask

    // the reference's cnt_update(): next event moved past t, counter from it
    // shifts by the clock select (3, 5, 7 or 9: phi/8 ... phi/512) as 4-way choices
    function automatic logic [47:0] shl_cks(input logic [47:0] v, input logic [1:0] k);
        case (k) 2'd0: return v << 3; 2'd1: return v << 5; 2'd2: return v << 7; default: return v << 9; endcase
    endfunction
    function automatic logic [15:0] shr16_cks(input logic [47:0] v, input logic [1:0] k);
        case (k) 2'd0: return v[18:3]; 2'd1: return v[20:5]; 2'd2: return v[22:7]; default: return v[24:9]; endcase
    endfunction

    task automatic cnt_update(inout st_t s, input int ch, input logic [47:0] t);
        logic [47:0] n, x, step, d;
        logic [15:0] c;
        logic [1:0] k;
        if (!s.str[ch]) return;
        n = ch ? s.ne1 : s.ne0;
        x = ch ? s.nx1 : s.nx0;
        c = ch ? s.cor1 : s.cor0;
        k = ch ? s.csr1[1:0] : s.csr0[1:0];
        step = shl_cks(48'(c + 17'd1), k);
        if (n == 48'd0) return;
        if (t >= n) begin
            // the first match after t: nx is the first after now - 1; one more step when t = now
            n = x;
            if (t >= n) n = n + step;
        end
        d = n - t;
        if (ch) begin s.ne1 = n; s.cnt1 = c - shr16_cks(d - 48'd1, k); end
        else    begin s.ne0 = n; s.cnt0 = c - shr16_cks(d - 48'd1, k); end
    endtask

    // the reference's compute_next_event()
    task automatic next_event_from(inout st_t s, input int ch, input logic [47:0] t);
        logic [47:0] tm, m, n;
        logic [1:0] k;
        logic signed [17:0] counts;
        k = ch ? s.csr1[1:0] : s.csr0[1:0];
        m = shl_cks(48'd1, k) - 48'd1;
        tm = t;
        if ((tm & m) != 48'd0) tm = (tm | m) + 48'd1;
        counts = 18'sd1 + $signed({2'b00, ch ? s.cor1 : s.cor0}) - $signed({2'b00, ch ? s.cnt1 : s.cnt0});
        if (counts < 0) counts = counts + 18'sd65536;
        n = tm + shl_cks(48'(counts), k);
        if (ch) begin s.ne1 = n; s.nx1 = n; end
        else    begin s.ne0 = n; s.nx0 = n; end
    endtask

    // next event for the scheduler: the earliest ne of a running channel with CMIE
    always_comb begin
        next_event = 48'd0;
        if (str[0] && csr[0][6] && ne[0] != 48'd0) next_event = ne[0];
        if (str[1] && csr[1][6] && ne[1] != 48'd0 && (next_event == 48'd0 || ne[1] < next_event)) next_event = ne[1];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            str <= 16'h0;
            csr[0] <= 16'h0; csr[1] <= 16'h0;
            cnt[0] <= 16'h0; cnt[1] <= 16'h0;
            cor[0] <= 16'hffff; cor[1] <= 16'hffff;
            ne[0] <= 48'd0; ne[1] <= 48'd0;
            nx[0] <= 48'd0; nx[1] <= 48'd0;
        end else begin
            str <= st_next.str;
            csr[0] <= st_next.csr0; csr[1] <= st_next.csr1;
            cnt[0] <= st_next.cnt0; cnt[1] <= st_next.cnt1;
            cor[0] <= st_next.cor0; cor[1] <= st_next.cor1;
            ne[0] <= st_next.ne0; ne[1] <= st_next.ne1;
            nx[0] <= st_next.nx0; nx[1] <= st_next.nx1;
            // advance nx past now when time moves on (nx stays the first match after now - 1)
            if (tick) begin
                for (int ch = 0; ch < 2; ch++) begin
                    logic [47:0] x, step;
                    x = ch ? st_next.nx1 : st_next.nx0;
                    step = shl_cks(48'((ch ? st_next.cor1 : st_next.cor0) + 17'd1), ch ? st_next.csr1[1:0] : st_next.csr0[1:0]);
                    if (x != 48'd0 && x <= now) nx[ch] <= x + step;
                end
            end
        end
    end
endmodule
