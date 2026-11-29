// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the catch-up scheduler of the SH7043's peripherals, as the reference runs them
// (S-MU2000 src/mame/cpu/sh7042.cpp internal_update / recompute_timer / event_tick and
// src/mu2000.cpp run_cycles; BSD-3-Clause, Olivier Galibert and tarboh). The peripherals are lazy:
// their state moves on only at a catch-up, internal_update(t), which every unit applies at once
// (operation kind 2). There are two kinds:
//   - an event: at the top of the first cycle at or after the event time (the earliest next event
//     of the units, as it stood after the last catch-up; the reference recomputes it only there),
//     at t = now, before the CPU's own access in that cycle. An event time set during a cycle at
//     or before that cycle (an SCI clock started at now - 1 aligns to now) fires at the top of the
//     next cycle, as the reference's run_cycles loop checks events only there;
//   - a request: after a register write (or a receive-line change) that calls the CPU's
//     internal_update(), at t = now - 1.
// Requests made inside a catch-up (an SCI tick starting or stopping its clock) are at the same t
// and change nothing (every unit's catch-up at a t it has already seen is a no-op), so they are
// not repeated.
//
// The scheduler takes a clock of its own (step) between operations: a step either issues a
// pending catch-up (cu_valid for that clock, the units apply it), or, on the step after a
// catch-up, latches the new event time from the units' next events. busy says a step has work.
module sh7043_sched (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        step,          // a scheduler clock: no other operation on this clock
    input  logic        top,           // the step is at the top of the cycle (events may fire)
    input  logic        req,           // this clock's operation asked for internal_update
    input  logic [47:0] ev_cmt, ev_mtu, ev_sci0, ev_sci1, ev_adc0, ev_adc1,
    output logic        cu_valid,      // issue a catch-up on this (step) clock
    output logic        cu_at_now,     // at now (an event) or now - 1 (a request)
    output logic        busy,
    output logic [47:0] event_time
);
    logic pending_req, recompute, recompute2;
    logic [47:0] evt, m01, m23, m45;

    function automatic logic [47:0] earliest(input logic [47:0] a, input logic [47:0] b);
        if (a == 48'd0) return b;
        if (b == 48'd0) return a;
        return a < b ? a : b;
    endfunction

    // the units' earliest next event, in two steps (three pairs, then the three)
    wire due = top && evt != 48'd0 && now >= evt;

    assign busy = recompute || recompute2 || pending_req || due;
    assign cu_valid = step && !recompute && !recompute2 && (due || pending_req);
    assign cu_at_now = due;
    assign event_time = evt;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pending_req <= 1'b0;
            recompute <= 1'b0;
            recompute2 <= 1'b0;
            evt <= 48'd0;
            m01 <= 48'd0; m23 <= 48'd0; m45 <= 48'd0;
        end else if (step) begin
            if (recompute) begin
                m01 <= earliest(ev_adc0, ev_adc1);
                m23 <= earliest(ev_cmt, ev_mtu);
                m45 <= earliest(ev_sci0, ev_sci1);
                recompute <= 1'b0;
                recompute2 <= 1'b1;
            end else if (recompute2) begin
                evt <= earliest(earliest(m01, m23), m45);
                recompute2 <= 1'b0;
            end else if (due || pending_req) begin
                // an event first (the reference fires it at the top of the cycle); a request
                // pending with it is the same catch-up's work
                if (!due) pending_req <= 1'b0;
                recompute <= 1'b1;
            end
        end else if (req)
            pending_req <= 1'b1;
    end
endmodule
