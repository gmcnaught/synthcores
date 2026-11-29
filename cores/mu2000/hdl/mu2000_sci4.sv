// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the Yamaha SCI4 quad-serial gate array for the PLG slots (F00000-F0003F) as the
// reference models it (S-MU2000 src/mame/machine/sci4.cpp, BSD-3-Clause, Olivier Galibert): per
// channel (registers at 8 x chan + 0 data, 1 enable, 2 status, 3 data mode, 5 reset on read;
// F00020 the target select) a transmitter that sends a byte as 9 steps of 16 x div clocks of
// 8 MHz (div 0 = 256), the steps timed in CPU cycles as the reference converts them
// (u64(16 div / 8 MHz x 28 MHz), which is 56 div except for nine divisors that round down), an
// interrupt line per channel (status 2: transmit empty, 4: received, 6: overrun).
//
// Built for what the MU2000 does with no PLG board: the receive lines stay high, so the receiver
// (rx_changed, rx_tick, the target's receive merge) never runs and is not built; a FIFO read
// returns the (never written) receive register. The transmit lines go to the empty slots and are
// not outputs here.
//
// Timers fire as the reference's machine timers do (with its co-simulation fix: an SCI4 access
// counts from the CPU's cycle and ends the CPU's timeslice): at the top of the first cycle at or
// after the expiry, earliest first, a step's next wait counted from its own expiry.
//
// Operations, one per clock: 0 read (op_off), 1 write (op_off, op_data), 2 run the timers due by
// now (one timer per clock; repeat while timers_due).
module mu2000_sci4 (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        op_valid,
    input  logic [1:0]  op_kind,
    input  logic [5:0]  op_off,
    input  logic [7:0]  op_data,
    output logic [7:0]  rdata,
    output logic [3:0]  irq,          // the channels' interrupt lines (0/1: IRQ0, 3: IRQ1 on the board)
    output logic [3:0]  irq_next,     // the lines after this clock's operation (the INTC takes them on the same edge)
    input  logic        tick,         // now moves on by one after this clock
    output logic        timers_due    // a timer is due by now (registered: computed from the next state and time)
);
    localparam logic [47:0] NEVER = '1;

    typedef struct packed {
        logic [7:0]  enable, status, datamode, div, tdr, tsr, rdr;
        logic        tdr_full, tx_active, rdr_full, irq;
        logic [3:0]  tx_step;
        logic [47:0] expire;
    } ch_t;

    ch_t ch [4];
    ch_t nx [4];
    logic [7:0] targets, targets_n;

    // CPU cycles of 16 x div SCI4 clocks (the reference's double conversion, truncated)
    function automatic logic [47:0] full_wait(input logic [7:0] div);
        logic [8:0] d;
        logic [47:0] c;
        d = div == 8'd0 ? 9'd256 : {1'b0, div};
        c = 48'(d) * 48'd56;
        case (d)
            9'd35, 9'd65, 9'd70, 9'd129, 9'd130, 9'd139, 9'd140, 9'd249, 9'd251: c = c - 48'd1;
            default: ;
        endcase
        return c;
    endfunction

    task automatic tx_start(inout ch_t c, input logic [47:0] base);
        c.tx_active = 1'b1;
        c.tsr = c.tdr;
        c.tdr_full = 1'b0;
        c.status = c.status | 8'h02;
        c.irq = 1'b1;
        c.tx_step = 4'd0;
        c.expire = base + full_wait(c.div);
    endtask

    // the earliest due timer (the reference's run_timers picks the earliest expiry first)
    logic [1:0] due_ch;
    logic       any_due;
    always_comb begin
        logic [47:0] best;
        any_due = 1'b0; due_ch = 2'd0; best = NEVER;
        for (int i = 0; i < 4; i++)
            if (ch[i].expire != NEVER && ch[i].expire <= now && ch[i].expire < best) begin
                best = ch[i].expire; due_ch = 2'(i); any_due = 1'b1;
            end
    end
    // timers_due a clock ahead, from the state and the time after this clock
    logic due_r;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) due_r <= 1'b0;
        else begin
            logic [47:0] tn;
            logic d;
            tn = tick ? now + 48'd1 : now;
            d = 1'b0;
            for (int i = 0; i < 4; i++) if (nx[i].expire != NEVER && nx[i].expire <= tn) d = 1'b1;
            due_r <= d;
        end
    assign timers_due = due_r;

    always_comb begin
        logic [7:0] rd;
        logic [1:0] c;
        for (int i = 0; i < 4; i++) nx[i] = ch[i];
        targets_n = targets;
        rd = 8'h00;
        c = op_off[4:3];
        if (op_valid) begin
            case (op_kind)
                2'd0: if (op_off < 6'h20) begin
                    case (op_off[2:0])
                        3'd0: begin
                            if (nx[c].datamode == 8'h80) rd = nx[c].div;
                            else if (nx[c].datamode[0]) begin          // fifo_r
                                nx[c].rdr_full = 1'b0;
                                if (nx[c].status == 8'd4) begin nx[c].status = 8'd0; nx[c].irq = 1'b0; end
                                rd = nx[c].rdr;
                            end
                        end
                        3'd1: rd = nx[c].enable;
                        3'd2: rd = nx[c].status;
                        3'd3: rd = nx[c].datamode;
                        3'd5: begin                                    // reset_r
                            nx[c].status = 8'd0;
                            nx[c].expire = NEVER;
                            nx[c].tx_active = 1'b0;
                            nx[c].tdr_full = 1'b0;
                            nx[c].irq = 1'b0;
                        end
                        default: ;
                    endcase
                end
                2'd1: begin
                    if (op_off == 6'h20) targets_n = op_data;
                    else if (op_off < 6'h20) begin
                        case (op_off[2:0])
                            3'd0: begin
                                if (nx[c].datamode == 8'h80) nx[c].div = op_data;
                                else if (nx[c].datamode[1]) begin      // fifo_w
                                    if (nx[c].tdr_full && nx[c].enable[2]) begin
                                        nx[c].status = 8'd6; nx[c].irq = 1'b1;
                                    end else begin
                                        nx[c].tdr = op_data;
                                        nx[c].tdr_full = 1'b1;
                                        if (nx[c].status == 8'd2) begin nx[c].status = 8'd0; nx[c].irq = 1'b0; end
                                        if (!nx[c].tx_active && nx[c].enable[1]) tx_start(nx[c], now);
                                    end
                                end
                            end
                            3'd1: begin                                // enable_w
                                logic [7:0] old;
                                old = nx[c].enable;
                                nx[c].enable = op_data;
                                if (op_data[1] && !old[1]) begin       // tx_enabled
                                    if (nx[c].tdr_full) tx_start(nx[c], now);
                                    else begin nx[c].status = nx[c].status | 8'h02; nx[c].irq = 1'b1; end
                                end else if (!op_data[1] && old[1]) begin
                                    if (nx[c].status == 8'd2) begin nx[c].status = 8'd0; nx[c].irq = 1'b0; end
                                end
                            end
                            3'd3: nx[c].datamode = op_data;
                            default: ;
                        endcase
                    end
                end
                2'd2: if (any_due) begin                              // tx_tick of the earliest due channel
                    logic [47:0] base;
                    logic [3:0] step;
                    base = ch[due_ch].expire;
                    nx[due_ch].expire = NEVER;
                    step = nx[due_ch].tx_step;
                    nx[due_ch].tx_step = step + 4'd1;
                    if (step < 4'd9) nx[due_ch].expire = base + full_wait(nx[due_ch].div);
                    else if (nx[due_ch].enable[1] && nx[due_ch].tdr_full) tx_start(nx[due_ch], base);
                    else nx[due_ch].tx_active = 1'b0;
                end
                default: ;
            endcase
        end
        rdata = rd;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < 4; i++) begin
                ch[i] <= '0;
                ch[i].expire <= NEVER;
            end
            targets <= 8'h00;
        end else begin
            for (int i = 0; i < 4; i++) ch[i] <= nx[i];
            targets <= targets_n;
        end
    end

    always_comb for (int i = 0; i < 4; i++) begin
        irq[i] = ch[i].irq;
        irq_next[i] = nx[i].irq;
    end
endmodule
