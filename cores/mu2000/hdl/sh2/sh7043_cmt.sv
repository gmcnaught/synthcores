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
    output logic [15:0] rdata,      // read value of the last read (valid with rdata_late, and after)
    output logic        rdata_late, // the read value is ready on this clock (clock 1 of a read)
    output logic        busy,       // clocks 1-3 of an operation
    output logic [1:0]  irq,        // CMI0/CMI1 raised by this clock's operation (CMIE set)
    output logic        cu_after,   // the write calls the CPU's internal_update (CMSTR, CMCNT, CMCOR), on its clock 3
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


    // An operation in four clocks (ph 0-3, busy after the first), in the reference's order:
    //   0: catch_up's compare and CMF/CMI, and cnt_update's next event n (a second cnt_update after
    //      catch_up's changes nothing);
    //   1: cnt_update's counter from n (the read value is taken here: rdata_late);
    //   2: the register change; compute_next_event's rounded time and counts;
    //   3: compute_next_event's sum, a stop's clear, ne -> nx when ne lies after now - 1; commit.
    // A read or a catch-up changes no register, so clocks 2 and 3 would change nothing but the
    // anchor: it commits on clock 1 (s1a).
    // The tick advances nx between operations (no operation is ever on a tick clock).
    logic [1:0]  ph;
    st_t         s_r;
    logic [47:0] t_r, tm1_r;
    logic [47:0] n_r [2];
    logic [47:0] tm_r [2];
    logic signed [17:0] counts_r [2];
    logic [1:0]  upd_r, nef_r, start_r, stop_r;
    logic [1:0]  k_kind;
    logic [3:0]  k_off;
    logic [15:0] k_wdata, k_wmask, rd_r;
    logic        cu_r;
    assign busy = ph != 2'd0 || ph3_d;

    // clock 0
    st_t         s0;
    logic [1:0]  ir0, upd0, nef0;
    logic [47:0] n0 [2];
    logic [47:0] t0;
    always_comb begin
        logic [1:0] do_catch, do_cnt;
        s0 = get_st();
        ir0 = 2'b00; do_catch = 2'b00; do_cnt = 2'b00; nef0 = 2'b00; upd0 = 2'b00;
        t0 = (op_kind == 2'd2 && op_at_now) ? now : (now == 48'd0 ? 48'd0 : now - 48'd1);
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
                    4'h4: nef0[0] = 1'b1;
                    4'ha: nef0[1] = 1'b1;
                    4'h6: begin do_cnt[0] = 1'b1; nef0[0] = 1'b1; end
                    4'hc: begin do_cnt[1] = 1'b1; nef0[1] = 1'b1; end
                    default: ;
                endcase
                2'd2: do_catch = 2'b11;
                default: ;
            endcase
        for (int ch = 0; ch < 2; ch++) begin
            logic [47:0] n, x, stp;
            logic fired;
            n = ch ? s0.ne1 : s0.ne0;
            x = ch ? s0.nx1 : s0.nx0;
            fired = do_catch[ch] && n != 48'd0 && t0 >= n;
            if (fired) begin
                if (ch) begin s0.csr1 = s0.csr1 | 16'h0080; if (s0.csr1[6]) ir0[1] = 1'b1; end
                else    begin s0.csr0 = s0.csr0 | 16'h0080; if (s0.csr0[6]) ir0[0] = 1'b1; end
            end
            // cnt_update: the next match after t (nx is the first after now - 1; one more step when t = now)
            stp = shl_cks(48'((ch ? s0.cor1 : s0.cor0) + 17'd1), ch ? s0.csr1[1:0] : s0.csr0[1:0]);
            upd0[ch] = (fired || do_cnt[ch]) && s0.str[ch] && n != 48'd0;
            if (t0 >= n) begin
                n = x;
                if (t0 >= n) n = n + stp;
            end
            n0[ch] = n;
        end
    end
    assign irq = ph == 2'd0 ? ir0 : 2'b00;
    assign rdata = ph == 2'd1 ? rd1 : rd_r;
    assign cu_after = ph == 2'd3 && cu_r;

    // clock 1: cnt_update's counter
    st_t         s1;
    logic [15:0] rd1;
    always_comb begin
        s1 = s_r;
        for (int ch = 0; ch < 2; ch++)
            if (upd_r[ch]) begin
                logic [47:0] d;
                logic [15:0] c;
                d = n_r[ch] - t_r;
                c = ch ? s_r.cor1 : s_r.cor0;
                if (ch) begin s1.ne1 = n_r[ch]; s1.cnt1 = c - shr16_cks(d - 48'd1, s_r.csr1[1:0]); end
                else    begin s1.ne0 = n_r[ch]; s1.cnt0 = c - shr16_cks(d - 48'd1, s_r.csr0[1:0]); end
            end
        case (k_off)
            4'h0: rd1 = s1.str;
            4'h2: rd1 = s1.csr0;
            4'h4: rd1 = s1.cnt0;
            4'h6: rd1 = s1.cor0;
            4'h8: rd1 = s1.csr1;
            4'ha: rd1 = s1.cnt1;
            4'hc: rd1 = s1.cor1;
            default: rd1 = 16'h0;
        endcase
    end
    assign rdata_late = ph == 2'd1 && k_kind == 2'd0;

    // a read or catch-up's commit on clock 1: clock 3's anchor (nothing else of clocks 2-3 applies)
    st_t s1a;
    wire early = k_kind != 2'd1;
    always_comb begin
        s1a = s1;
        if (s1a.ne0 != 48'd0 && s1a.ne0 > tm1_r) s1a.nx0 = s1a.ne0;
        if (s1a.ne1 != 48'd0 && s1a.ne1 > tm1_r) s1a.nx1 = s1a.ne1;
    end

    // clock 2: the register change; compute_next_event's first half
    st_t         s2;
    logic [1:0]  start2, stop2, nefc2;
    logic [47:0] tm2 [2];
    logic signed [17:0] counts2 [2];
    always_comb begin
        s2 = s_r;
        if (k_kind == 2'd1)
            case (k_off)
                4'h0: s2.str = (s2.str & ~k_wmask) | (k_wdata & k_wmask);
                4'h2: s2.csr0 = (s2.csr0 & ~k_wmask) | (k_wdata & k_wmask);
                4'h8: s2.csr1 = (s2.csr1 & ~k_wmask) | (k_wdata & k_wmask);
                4'h4: s2.cnt0 = (s2.cnt0 & ~k_wmask) | (k_wdata & k_wmask);
                4'ha: s2.cnt1 = (s2.cnt1 & ~k_wmask) | (k_wdata & k_wmask);
                4'h6: s2.cor0 = (s2.cor0 & ~k_wmask) | (k_wdata & k_wmask);
                4'hc: s2.cor1 = (s2.cor1 & ~k_wmask) | (k_wdata & k_wmask);
                default: ;
            endcase
        for (int ch = 0; ch < 2; ch++) begin
            logic [47:0] m, tm;
            logic [1:0] kc;
            logic signed [17:0] counts;
            start2[ch] = k_kind == 2'd1 && k_off == 4'h0 && !s_r.str[ch] && s2.str[ch];
            stop2[ch]  = k_kind == 2'd1 && k_off == 4'h0 && !s2.str[ch];
            nefc2[ch]  = start2[ch] || (nef_r[ch] && s2.str[ch]);
            kc = ch ? s2.csr1[1:0] : s2.csr0[1:0];
            m = shl_cks(48'd1, kc) - 48'd1;
            tm = t_r;
            if ((tm & m) != 48'd0) tm = (tm | m) + 48'd1;
            counts = 18'sd1 + $signed({2'b00, ch ? s2.cor1 : s2.cor0}) - $signed({2'b00, ch ? s2.cnt1 : s2.cnt0});
            if (counts < 0) counts = counts + 18'sd65536;
            tm2[ch] = tm;
            counts2[ch] = counts;
        end
    end

    // clock 3: compute_next_event's sum, a stop, the ne -> nx anchor
    st_t s3;
    always_comb begin
        s3 = s_r;
        for (int ch = 0; ch < 2; ch++) begin
            if (nef_r[ch]) begin
                logic [47:0] n;
                n = tm_r[ch] + shl_cks(48'(counts_r[ch]), ch ? s_r.csr1[1:0] : s_r.csr0[1:0]);
                if (ch) begin s3.ne1 = n; s3.nx1 = n; end
                else    begin s3.ne0 = n; s3.nx0 = n; end
            end else if (stop_r[ch]) begin
                if (ch) begin s3.ne1 = 48'd0; s3.nx1 = 48'd0; end
                else    begin s3.ne0 = 48'd0; s3.nx0 = 48'd0; end
            end
        end
        // ne is the anchor of the match times: once it lies after now - 1 it is the next match, and
        // later matches follow it with the (possibly new) step; nx follows from there. Between
        // operations the tick keeps nx there.
        if (s3.ne0 != 48'd0 && s3.ne0 > tm1_r) s3.nx0 = s3.ne0;
        if (s3.ne1 != 48'd0 && s3.ne1 > tm1_r) s3.nx1 = s3.ne1;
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

    // next event for the scheduler: the earliest ne of a running channel with CMIE, registered
    // (busy covers the clock after a commit)
    logic ph3_d;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin next_event <= 48'd0; ph3_d <= 1'b0; end
        else begin
            logic [47:0] e;
            e = 48'd0;
            if (str[0] && csr[0][6] && ne[0] != 48'd0) e = ne[0];
            if (str[1] && csr[1][6] && ne[1] != 48'd0 && (e == 48'd0 || ne[1] < e)) e = ne[1];
            next_event <= e;
            ph3_d <= ph == 2'd3 || (ph == 2'd1 && early);
        end

    task automatic put(input st_t x);
        str <= x.str;
        csr[0] <= x.csr0; csr[1] <= x.csr1;
        cnt[0] <= x.cnt0; cnt[1] <= x.cnt1;
        cor[0] <= x.cor0; cor[1] <= x.cor1;
        ne[0] <= x.ne0; ne[1] <= x.ne1;
        nx[0] <= x.nx0; nx[1] <= x.nx1;
    endtask

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            str <= 16'h0;
            csr[0] <= 16'h0; csr[1] <= 16'h0;
            cnt[0] <= 16'h0; cnt[1] <= 16'h0;
            cor[0] <= 16'hffff; cor[1] <= 16'hffff;
            ne[0] <= 48'd0; ne[1] <= 48'd0;
            nx[0] <= 48'd0; nx[1] <= 48'd0;
            ph <= 2'd0; s_r <= '0; t_r <= '0; tm1_r <= '0; rd_r <= '0; cu_r <= 1'b0;
            upd_r <= '0; nef_r <= '0; start_r <= '0; stop_r <= '0;
            k_kind <= '0; k_off <= '0; k_wdata <= '0; k_wmask <= '0;
            for (int ch = 0; ch < 2; ch++) begin n_r[ch] <= '0; tm_r[ch] <= '0; counts_r[ch] <= '0; end
        end else case (ph)
            2'd0: if (op_valid) begin
                s_r <= s0; t_r <= t0; tm1_r <= (now == 48'd0) ? 48'd0 : now - 48'd1;
                upd_r <= upd0; nef_r <= nef0;
                for (int ch = 0; ch < 2; ch++) n_r[ch] <= n0[ch];
                k_kind <= op_kind; k_off <= op_off; k_wdata <= op_wdata; k_wmask <= op_wmask;
                cu_r <= 1'b0;
                ph <= 2'd1;
            end else if (tick) begin
                // advance nx past now when time moves on (nx stays the first match after now - 1)
                for (int ch = 0; ch < 2; ch++) begin
                    logic [47:0] x, step;
                    x = nx[ch];
                    step = shl_cks(48'(cor[ch] + 17'd1), csr[ch][1:0]);
                    if (x != 48'd0 && x <= now) nx[ch] <= x + step;
                end
            end
            2'd1: begin
                rd_r <= rd1;
                if (early) begin put(s1a); ph <= 2'd0; end
                else begin s_r <= s1; ph <= 2'd2; end
            end
            2'd2: begin
                s_r <= s2;
                start_r <= start2; stop_r <= stop2; nef_r <= nefc2;
                for (int ch = 0; ch < 2; ch++) begin tm_r[ch] <= tm2[ch]; counts_r[ch] <= counts2[ch]; end
                cu_r <= (k_kind == 2'd1 && k_off == 4'h0) || |nefc2;
                ph <= 2'd3;
            end
            default: begin put(s3); ph <= 2'd0; end
        endcase
    end
endmodule
