// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the SH7043's bus state controller (hardware manual section 10): its registers, as
// S-MU2000 keeps them (src/mame/cpu/sh_bsc.cpp: plain registers; RTCNT does not count), and the
// access costs the reference co-simulation charges (cores/mu2000/ref/sh2_cosim.cpp, bus_timing,
// from the manual and the BSC settings): on-chip RAM 1 cycle; on-chip peripherals 2 or 3 per
// bus-width access (table 10.6; the SCI is 8-bit); CS0-CS3 n x (2 + Wn + 2 SWn) for n bus cycles of
// the area's width (CS0 32-bit by the mode pins), IW3 idle cycles after a CS3 read before an access
// to another area or a write; DRAM Tp(+Tpw) + Tr(+Trw) + column on a row miss, the column alone on a
// page hit (RAS down keeps the row across other areas); CBR refresh every CKS divisor x (RTCOR + 1)
// cycles from the last refresh-timer write, 4 + TRAS cycles that take the external bus and close
// the DRAM row. An access that finds the bus busy starts when it is free.
//
// Refreshes: the reference makes those due by now in a loop at the start of the next external
// access (and a refresh-timer write in between drops them). Here a cost query for an external
// access with a refresh due makes one refresh on that clock instead of answering, and raises hold:
// the requester keeps the query on until hold is low, which answers it.
//
// Operations, one per clock: 0 register read, 1 register write (16-bit halves with a byte mask;
// a write to RTCSR/RTCNT/RTCOR restarts the refresh schedule at now + 1), 7 a cost query for an
// access (op_addr, op_size, op_write) that starts at now; it returns the cycles from now to the
// end of the access (1 = no wait) and advances the bus state.
module sh7043_bsc (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        op_valid,
    input  logic [2:0]  op_kind,
    input  logic [31:0] op_addr,
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    input  logic [2:0]  op_size,     // query: 1, 2 or 4 bytes
    input  logic        op_write,    // query: a write
    output logic [15:0] rdata,
    output logic [31:0] cost,        // the query's cost, on the clock after it (from its registers)
    output logic [31:0] n_refresh,
    output logic        hold,        // a query made a refresh instead: keep it on
    output logic        busy,        // the clock after a register write (due_r catches up)
    // the cost query (its own port): an access of q_size bytes at q_addr starting at cycle q_now
    input  logic        rf_valid,    // make the refresh that is due (an external access is waiting for it)
    input  logic        q_valid,
    input  logic [31:0] q_addr,
    input  logic [2:0]  q_size,
    input  logic        q_wr,
    input  logic [47:0] q_now,
    // a lower bound for an access the CPU is starting (p_addr, p_size): its cost is 3 or more
    input  logic [31:0] p_addr,
    input  logic [2:0]  p_size,
    output logic [6:0]  cost_lb,     // its cost is at least this (from the area and the wait settings)
    input  logic        tick,        // now moves on by one after this clock
    output logic        due_r        // a refresh is due (registered from the next state and time): an
                                     // external query will hold
);
    typedef struct packed {
        logic [15:0] bcr1, bcr2, wcr1, wcr2, dcr, rtcsr, rtcnt, rtcor;
        logic [47:0] bus_free, next_refresh;   // cycles (the reference's u64; 2^48 cycles is 116 days)
        logic        last_cs3_read, row_open;
        logic [31:0] row;
        logic [31:0] n_refresh;
    } st_t;

    st_t st, st_next;

    function automatic logic [12:0] cks_div(input logic [15:0] csr);
        case (csr[4:2])
            3'd1: return 13'd2;
            3'd2: return 13'd8;
            3'd3: return 13'd32;
            3'd4: return 13'd128;
            3'd5: return 13'd512;
            3'd6: return 13'd2048;
            3'd7: return 13'd4096;
            default: return 13'd0;
        endcase
    endfunction

    function automatic logic [3:0] area(input logic [31:0] a);
        if (a >= 32'hfffff000) return 4'd10;                          // on-chip RAM
        if (a >= 32'hffff8000 && a < 32'hffff8800) return 4'd11;       // on-chip peripherals
        if (a[31:24] == 8'h01) return 4'd4;                            // DRAM
        if (a < 32'h01000000) return {2'b00, a[23:22]};                // CS0-CS3
        return 4'd12;
    endfunction

    function automatic logic [1:0] periph_cycles(input logic [31:0] a);
        logic [11:0] o;
        o = a[11:0];
        if ((o >= 12'h1a0 && o < 12'h1c0) || (o >= 12'h200 && o < 12'h2c0) || (o >= 12'h340 && o < 12'h360) ||
            (o >= 12'h380 && o < 12'h420))
            return 2'd2;
        return 2'd3;
    endfunction

    task automatic timer_reprogrammed(inout st_t s, input logic [47:0] t);
        logic [12:0] d;
        d = cks_div(s.rtcsr);
        if (d == 13'd0 || !s.rtcsr[1] || s.rtcsr[0]) s.next_refresh = '1;
        else s.next_refresh = t + 48'(d) * 48'($signed({1'b0, s.rtcor}) + 18'sd1 - $signed({1'b0, s.rtcnt}));
    endtask

    // one CBR refresh, the earliest due (one iteration of the reference's bus_start loop)
    task automatic refresh_one(inout st_t s);
        logic [47:0] r;
        r = (s.next_refresh > s.bus_free) ? s.next_refresh : s.bus_free;
        s.bus_free = r + 48'd4 + 48'(s.dcr[13:12]);
        s.row_open = 1'b0;
        s.last_cs3_read = 1'b0;
        s.next_refresh = s.next_refresh + 48'(cks_div(s.rtcsr)) * (48'(s.rtcor) + 48'd1);
        s.n_refresh = s.n_refresh + 32'd1;
    endtask

    // the first cycle the bus is free at or after q (the refreshes due by q are already made)
    task automatic bus_start(inout st_t s, input logic [47:0] q, output logic [47:0] start);
        start = (q > s.bus_free) ? q : s.bus_free;
    endtask

    // n x the bus cycles of an access of `size` bytes on a bus `width` bytes wide (1, 2 or 4)
    function automatic logic [2:0] ncyc(input logic [2:0] size, input logic [2:0] width);
        return size > width ? (width == 3'd1 ? size : width == 3'd2 ? size >> 1 : 3'd1) : 3'd1;
    endfunction
    function automatic logic [31:0] times_n(input logic [31:0] v, input logic [2:0] n);   // n = 1, 2 or 4
        return n == 3'd4 ? v << 2 : n == 3'd2 ? v << 1 : v;
    endfunction

    // the query's first clock: the cycle the bus is free for the access (sstart), its cycles (c),
    // and the row / CS3-read state; ext: it takes the external bus (the second clock moves bus_free)
    task automatic query1(inout st_t s, input logic [31:0] a, input logic [2:0] size, input logic wr, input logic [47:0] qt,
                          output logic [47:0] sstart_o, output logic [31:0] c_o, output logic ext_o);
        logic [3:0] ar;
        logic [47:0] q, sstart, idle_end;
        logic [31:0] c;
        logic [2:0] width;
        logic [2:0] n;
        ar = area(a);
        q = qt;
        sstart_o = q; c_o = 32'd1; ext_o = 1'b0;
        if (ar == 4'd10 || ar == 4'd12) return;
        if (ar == 4'd11) begin
            width = (a[11:0] >= 12'h1a0 && a[11:0] < 12'h1c0) ? 3'd1 : 3'd2;
            n = ncyc(size, width);
            c_o = 32'(n) * 32'(periph_cycles(a));
            return;
        end
        bus_start(s, q, sstart);
        idle_end = s.bus_free + 48'(s.bcr2[15:14]);          // IW3 idle cycles after a CS3 read
        if (ar == 4'd4) begin
            // DRAM: the first bus cycle hits the open row or not; the rest of the access stays in
            // its row (a hit with burst mode, else a full cycle each) -- the reference's loop
            logic [31:0] col, full, r;
            logic burst, rasd, hit0;
            n = ncyc(size, s.dcr[3] ? 3'd4 : s.dcr[2] ? 3'd2 : 3'd1);
            col = 32'd2 + 32'(wr ? s.dcr[11:10] : s.dcr[9:8]);
            full = (32'd1 + 32'(s.dcr[15])) + (32'd1 + 32'(s.dcr[14])) + col;
            case (s.dcr[1:0])
                2'd0: r = {8'h00, a[23:0]} >> 9;
                2'd1: r = {8'h00, a[23:0]} >> 10;
                2'd2: r = {8'h00, a[23:0]} >> 11;
                default: r = {8'h00, a[23:0]} >> 12;
            endcase
            burst = s.dcr[5];
            rasd = s.dcr[4];
            hit0 = burst && s.row_open && s.row == r;
            c = (hit0 ? col : full) + (n == 3'd1 ? 32'd0 : times_n(burst ? col : full, n) - (burst ? col : full));
            s.row = r;
            s.row_open = burst && rasd;
            if (s.last_cs3_read && sstart < idle_end) sstart = idle_end;
            s.last_cs3_read = 1'b0;
        end else begin
            logic [3:0] w;
            logic [31:0] ext;
            if (ar == 4'd0) width = 3'd4;
            else if (s.bcr1[4 + ar[1:0]]) width = 3'd4;
            else width = s.bcr1[ar[1:0]] ? 3'd2 : 3'd1;
            n = ncyc(size, width);
            w = s.wcr1[4 * ar[1:0] +: 4];
            ext = s.bcr2[ar[1:0]] ? 32'd2 : 32'd0;
            c = times_n(32'd2 + 32'(w) + ext, n);
            if (s.last_cs3_read && (ar != 4'd3 || wr) && sstart < idle_end) sstart = idle_end;
            s.last_cs3_read = ar == 4'd3 && !wr;
        end
        sstart_o = sstart; c_o = c; ext_o = 1'b1;
    endtask

    function automatic logic refresh_due(input st_t s, input logic [47:0] t);
        return cks_div(s.rtcsr) != 13'd0 && s.next_refresh <= t;
    endfunction

    // cost >= 3 for certain (from the area and the wait settings alone; DRAM and single cycles
    // of a two-cycle area are left to the query)
    always_comb begin
        logic [3:0] ar;
        logic [2:0] width, n;
        ar = area(p_addr);
        cost_lb = 7'd1;
        if (ar == 4'd11) begin
            width = (p_addr[11:0] >= 12'h1a0 && p_addr[11:0] < 12'h1c0) ? 3'd1 : 3'd2;
            cost_lb = 7'(ncyc(p_size, width)) * 7'(periph_cycles(p_addr));
        end else if (ar == 4'd4)
            cost_lb = 7'd2;                                       // a DRAM page hit: the column cycle
        else if (ar <= 4'd3) begin
            if (ar == 4'd0) width = 3'd4;
            else if (st.bcr1[4 + ar[1:0]]) width = 3'd4;
            else width = st.bcr1[ar[1:0]] ? 3'd2 : 3'd1;
            cost_lb = 7'(times_n(32'd2 + 32'(st.wcr1[4 * ar[1:0] +: 4]) + (st.bcr2[ar[1:0]] ? 32'd2 : 32'd0), ncyc(p_size, width)));
        end
    end

    // the query's second clock: cost and bus_free from the first's registers
    logic        q1_valid, q1_ext;
    logic [47:0] q1_sstart, q1_q;
    logic [31:0] q1_c;
    logic [47:0] q1_sstart_n;
    logic [31:0] q1_c_n;
    logic        q1_ext_n;
    assign cost = q1_valid ? 32'(q1_sstart - q1_q) + q1_c : 32'd0;

    function automatic logic external(input logic [31:0] a);
        logic [3:0] ar;
        ar = area(a);
        return ar != 4'd10 && ar != 4'd11 && ar != 4'd12;
    endfunction

    always_comb begin
        st_t s;
        logic [31:0] c;
        logic [15:0] rd;
        s = st;
        c = 32'd0;
        rd = 16'h0;
        hold = 1'b0;
        q1_sstart_n = '0; q1_c_n = '0; q1_ext_n = 1'b0;
        if (rf_valid && refresh_due(s, now)) begin
            refresh_one(s);
            hold = 1'b1;
        end else if (q_valid && external(q_addr) && refresh_due(s, q_now)) begin
            refresh_one(s);
            hold = 1'b1;
        end else if (q_valid)
            query1(s, q_addr, q_size, q_wr, q_now, q1_sstart_n, q1_c_n, q1_ext_n);
        else if (op_valid) begin
            case (op_kind)
                3'd0: case (op_addr[4:0])
                        5'h00: rd = s.bcr1;
                        5'h02: rd = s.bcr2;
                        5'h04: rd = s.wcr1;
                        5'h06: rd = s.wcr2;
                        5'h0a: rd = s.dcr;
                        5'h0c: rd = s.rtcsr;
                        5'h0e: rd = s.rtcnt;
                        5'h10: rd = s.rtcor;
                        default: rd = 16'h0;
                    endcase
                3'd1: begin
                    case (op_addr[4:0])
                        5'h00: s.bcr1 = (s.bcr1 & ~op_wmask) | (op_wdata & op_wmask);
                        5'h02: s.bcr2 = (s.bcr2 & ~op_wmask) | (op_wdata & op_wmask);
                        5'h04: s.wcr1 = (s.wcr1 & ~op_wmask) | (op_wdata & op_wmask);
                        5'h06: s.wcr2 = (s.wcr2 & ~op_wmask) | (op_wdata & op_wmask);
                        5'h0a: s.dcr = (s.dcr & ~op_wmask) | (op_wdata & op_wmask);
                        5'h0c: s.rtcsr = (s.rtcsr & ~op_wmask) | (op_wdata & op_wmask);
                        5'h0e: s.rtcnt = (s.rtcnt & ~op_wmask) | (op_wdata & op_wmask);
                        5'h10: s.rtcor = (s.rtcor & ~op_wmask) | (op_wdata & op_wmask);
                        default: ;
                    endcase
                    if (op_addr[4:0] >= 5'h0c && op_addr[4:0] <= 5'h12) timer_reprogrammed(s, now + 48'd1);
                end
                default: ;
            endcase
        end
        if (q1_valid && q1_ext) s.bus_free = q1_sstart + 48'(q1_c);
        rdata = rd;
        st_next = s;
    end

    assign n_refresh = st.n_refresh;

    // both cases (time stays, time moves on) from the registered state, picked by the registered
    // tick. A clock behind a change of the state: busy covers a register write; after a refresh a
    // stale flag only costs a clock (the BSC checks again before making one)
    logic [1:0] due2;
    logic       tick_r, wr_d;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin due2 <= 2'b00; tick_r <= 1'b0; wr_d <= 1'b0; end
        else begin
            tick_r <= tick;
            due2[0] <= cks_div(st.rtcsr) != 13'd0 && st.next_refresh <= now;
            due2[1] <= cks_div(st.rtcsr) != 13'd0 && st.next_refresh <= now + 48'd1;
            wr_d <= op_valid && op_kind == 3'd1;
        end
    assign due_r = tick_r ? due2[1] : due2[0];
    assign busy = wr_d;

    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            q1_valid <= 1'b0; q1_ext <= 1'b0; q1_sstart <= '0; q1_q <= '0; q1_c <= '0;
        end else begin
            q1_valid <= q_valid && !hold;
            if (q_valid && !hold) begin
                q1_ext <= q1_ext_n; q1_sstart <= q1_sstart_n; q1_q <= q_now; q1_c <= q1_c_n;
            end
        end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= '0;
            st.bcr1 <= 16'h200f;
            st.bcr2 <= 16'hffff;
            st.wcr1 <= 16'hffff;
            st.wcr2 <= 16'h000f;
            st.next_refresh <= '1;
        end else
            st <= st_next;
    end
endmodule
