// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: one of the SH7043A's two mid-speed A/D converters (hardware manual section 16, "A mask":
// 4 channels each, AN0-AN3 and AN4-AN7) as the reference models it (S-MU2000
// src/mame/cpu/sh_adc.cpp, BSD-3-Clause, Olivier Galibert and tarboh, with S-MU2000's SCAN fix,
// doc/upstream.md #28): ADCSR bit 4 SCAN runs AN0..CH while ADST stays set; a conversion is an
// event conv_time cycles later; ADDR holds the 10-bit result in bits 15-6. S-MU2000's shortcut
// for a scan with ADIE off: no events at all, ADDR read straight from the input when read, ADF
// read as set ("free running").
//
// Built for the mid-speed unit only: the high-speed unit's modes (buffering, dual, counted, the
// trigger select and analog power control) are never entered by it and are not built; the
// reference never sets HALTED (its suspend-on-interrupt is always off).
//
// Operations as the CMT's: 0 read, 1 write (at the CPU's time), 2 catch-up (internal_update at
// now when op_at_now, else now - 1). op_reg: 0-3 ADDRA-D, 4 ADCSR, 5 ADCR.
module sh7043_adc_ms (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        op_valid,
    input  logic [1:0]  op_kind,
    input  logic        op_at_now,
    input  logic [2:0]  op_reg,
    input  logic [7:0]  op_wdata,
    input  logic [39:0] an,          // the unit's four analog inputs, 10 bits each (channel 0 in bits 9-0)
    output logic [15:0] rdata,
    output logic        raise,       // ADI raised by this clock's operation
    output logic [47:0] next_event,
    output logic        req,
    output logic        busy         // the clock after an operation that moved next_event
);
    localparam logic [2:0] M_ACTIVE = 3'b001, M_REPEAT = 3'b010, M_ROTATE = 3'b100;

    typedef struct packed {
        logic [39:0] addr;           // ADDRA-D, 10 bits each
        logic [9:0]  buf0;
        logic [7:0]  adcsr, adcr;
        logic [2:0]  mode;           // 0 idle
        logic [1:0]  channel;
        logic [47:0] next_event;
        logic        cu;             // conversion_wait from a write called the CPU's internal_update
        // what the operation does to next_event (the sum is made on the next clock): keep, zero, or
        // set to (now, or the operation's time t) + ne_tm
        logic [1:0]  ne_act;
        logic        ne_now;
        logic [6:0]  ne_tm;
    } st_t;
    localparam logic [1:0] NE_KEEP = 2'd0, NE_ZERO = 2'd1, NE_SET = 2'd2;
    // next_event is 0 after the operation so far
    function automatic logic ne_zero(input st_t s);
        return s.ne_act == NE_ZERO || (s.ne_act == NE_KEEP && s.next_event == 48'd0);
    endfunction

    st_t st, st_next;
    // the operation's time: now for an event's catch-up, else now - 1
    wire [47:0] op_t = (op_kind == 2'd2 && op_at_now) ? now : (now == 48'd0 ? 48'd0 : now - 48'd1);

    function automatic logic [9:0] an_of(input logic [39:0] a, input logic [1:0] ch);
        return a[10 * ch +: 10];
    endfunction
    function automatic logic free_running(input st_t s);
        return s.mode[1] && s.adcsr[5] && !s.adcsr[6] && ne_zero(s);
    endfunction
    // the reference's start mode and channels (mode_update): SCAN runs AN0..CH, else CH once
    function automatic logic [2:0] start_mode(input st_t s);
        return s.adcsr[4] ? (M_ACTIVE | M_REPEAT | M_ROTATE) : M_ACTIVE;
    endfunction
    function automatic logic [1:0] start_channel(input st_t s);
        return s.adcsr[4] ? 2'd0 : s.adcsr[1:0];
    endfunction
    function automatic logic [47:0] conv_time(input st_t s, input logic first);
        logic [47:0] tm;
        tm = s.adcsr[4] ? 48'd44 : 48'd24;
        if (first) tm = tm + (s.adcsr[4] ? 48'd20 : 48'd10);
        return tm;
    endfunction

    always_comb begin
        st_t s;
        logic [47:0] t;
        logic r;
        logic [15:0] rd;
        s = st;
        s.cu = 1'b0;
        s.ne_act = NE_KEEP; s.ne_now = 1'b0; s.ne_tm = 7'd0;
        r = 1'b0;
        rd = 16'h0;
        t = op_t;
        if (op_valid) begin
            case (op_kind)
                2'd0: begin
                    case (op_reg)
                        3'd0, 3'd1, 3'd2, 3'd3: begin
                            if (free_running(s) && op_reg[1:0] >= start_channel(s) && op_reg[1:0] <= s.adcsr[1:0])
                                s.addr[10 * op_reg[1:0] +: 10] = an_of(an, op_reg[1:0]);
                            rd = {s.addr[10 * op_reg[1:0] +: 10], 6'b0};
                        end
                        3'd4: rd = {8'h00, free_running(s) ? (s.adcsr | 8'h80) : s.adcsr};
                        3'd5: rd = {8'h00, s.adcr};
                        default: rd = 16'h0;
                    endcase
                end
                2'd1: begin
                    if (op_reg == 3'd4) adcsr_w(s, op_wdata);
                    else if (op_reg == 3'd5) s.adcr = op_wdata;
                end
                2'd2: if (s.next_event != 48'd0 && s.next_event <= t) begin
                    s.ne_act = NE_ZERO;
                    timeout(s, t, r);
                end
                default: ;
            endcase
        end
        rdata = rd;
        raise = r;
        req = op_valid && op_kind == 2'd1 && s.cu;
        st_next = s;
    end

    task automatic done(inout st_t s);
        s.mode = 3'd0;
        s.adcsr = s.adcsr & ~8'h20;
    endtask

    // the conversion's result is due conv_time after t (from a write: the CPU's total_cycles, now)
    task automatic conversion_wait(inout st_t s, input logic first, input logic from_now);
        s.ne_act = NE_SET; s.ne_now = from_now; s.ne_tm = 7'(conv_time(s, first));
        s.cu = 1'b1;                                 // only a write's call asks (a catch-up's is ignored: req)
    endtask

    task automatic start_conversion(inout st_t s);
        s.mode = start_mode(s);
        s.channel = start_channel(s);
        if (free_running(s)) begin
            s.adcsr = s.adcsr | 8'h80;
            return;
        end
        s.buf0 = an_of(an, s.channel);              // sampling
        conversion_wait(s, 1'b1, 1'b1);
    endtask

    task automatic adcsr_w(inout st_t s, input logic [7:0] d);
        logic [7:0] prev;
        prev = s.adcsr;
        s.adcsr = (d & 8'h73) | (s.adcsr & d & 8'h80);
        if (s.mode[1] && ne_zero(s)) begin
            if (!s.adcsr[5]) done(s);
            else if (s.adcsr[6]) conversion_wait(s, 1'b0, 1'b1);
        end
        if (!prev[5] && s.adcsr[5]) start_conversion(s);
    endtask

    task automatic timeout(inout st_t s, input logic [47:0] t, inout logic r);
        s.addr[10 * s.channel +: 10] = s.buf0;     // commit_value
        if (s.mode[2]) begin
            if (s.channel != s.adcsr[1:0]) begin
                s.channel = s.channel + 2'd1;
                s.buf0 = an_of(an, s.channel);
                conversion_wait(s, 1'b0, 1'b0);
                return;
            end
            s.channel = start_channel(s);
        end
        s.adcsr = s.adcsr | 8'h80;
        if (s.adcsr[6]) r = 1'b1;
        if (s.mode[1]) begin
            if (!s.adcsr[5]) begin done(s); return; end
            s.channel = start_channel(s);
            s.buf0 = an_of(an, s.channel);
            conversion_wait(s, 1'b0, t);
            return;
        end
        done(s);
    endtask

    assign next_event = st.next_event;

    // the clock after an operation that changed next_event: the sum (busy meanwhile)
    logic        ne_pend;
    logic [1:0]  ne_act_r;
    logic [47:0] ne_base_r;
    logic [6:0]  ne_tm_r;
    assign busy = ne_pend;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= '0;
            ne_pend <= 1'b0; ne_act_r <= NE_KEEP; ne_base_r <= '0; ne_tm_r <= '0;
        end else begin
            st <= st_next;
            ne_pend <= 1'b0;
            if (op_valid && st_next.ne_act != NE_KEEP) begin
                ne_pend <= 1'b1;
                ne_act_r <= st_next.ne_act;
                ne_base_r <= st_next.ne_now ? now : op_t;
                ne_tm_r <= st_next.ne_tm;
            end
            if (ne_pend) st.next_event <= ne_act_r == NE_ZERO ? 48'd0 : ne_base_r + 48'(ne_tm_r);
        end
    end
endmodule
