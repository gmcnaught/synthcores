// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 board I/O as the reference models it (S-MU2000 src/mu2000.cpp and
// src/mame/video/hd44780.cpp, BSD-3-Clause, tarboh, Sandro Ronco and Olivier Galibert):
//   - the LCD on port E: an 8-bit HD44780 bus, data in bits 15-8, E bit 4 (latched on its falling
//     edge), RS bit 2 (1 = data), R/W bit 0; reads return the controller's byte in bits 15-8 while
//     E and R/W are high. The HD44780 is S-MU2000's model: DDRAM/CGRAM, address counter with the
//     one- and two-line wrap, entry mode, display shift, the busy flag for 10 or 410 LCD cycles
//     of 270 kHz counted in 28 MHz CPU cycles (busy until now + n * 28000000 / 270000).
//     S-MU2000's "owned" cells (a GUI overlay) are off on the firmware path and not built.
//   - C80000: LED latch 1 / key-row select (write); read: the selected rows' keys ANDed (0 =
//     pressed); E00000: LED latch 2; D80000: a read/write latch (contrast and levels).
//
// Operations, one per clock: 0 port E written (op_data = dr & io, as the port drives it),
// 1 port E read (returns the pins' value), 2 a CS3 byte write (op_addr, op_data[7:0]),
// 3 a CS3 byte read (op_addr). now is the CPU's total_cycles() at the operation.
module mu2000_board_io (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [47:0] now,
    input  logic        op_valid,
    input  logic [1:0]  op_kind,
    input  logic [23:0] op_addr,
    input  logic [15:0] op_data,
    input  logic [47:0] keys,        // the six key rows, 0 = pressed (row i in bits 8i+7..8i)
    output logic [15:0] rdata,
    output logic [15:0] leds,        // {LED latch 2, LED latch 1}
    output logic [7:0]  d80
);
    localparam int BUSY10 = 1037, BUSY410 = 42518;   // 10 / 410 LCD cycles in CPU cycles

    logic [7:0] ddram [128];
    logic [7:0] cgram [64];

    typedef struct packed {
        logic signed [8:0] ac;
        logic        cg;              // active RAM: CGRAM
        logic signed [1:0] direction; // +1 / -1
        logic [6:0]  disp_shift;
        logic [1:0]  num_line;
        logic [4:0]  char_size;
        logic [3:0]  data_len;
        logic        shift_on, display_on, cursor_on, blink_on;
        logic [7:0]  ir, dr;
        logic [47:0] busy_until;
        logic [15:0] pe;
        logic [7:0]  ledsw1, ledsw2, d80;
    } st_t;

    st_t st, st_next;
    logic        ram_we, ram_cg;
    logic [6:0]  ram_a;
    logic [7:0]  ram_d;
    logic        clear_dd;

    function automatic logic signed [8:0] correct_ac(input st_t s, input logic signed [8:0] a);
        logic signed [8:0] max_ac;
        if (!s.cg) begin
            max_ac = (s.num_line == 2'd1) ? 9'sh4f : 9'sh67;
            if (a > max_ac) return a - (max_ac + 9'sd1);
            if (a < 0) return max_ac;
            if (s.num_line == 2'd2 && a > 9'sh27 && a < 9'sh40) return 9'sh40 + (a - 9'sh28);
            return a;
        end
        return a & 9'sh3f;
    endfunction

    task automatic update_ac(inout st_t s, input logic signed [1:0] dir);
        if (!s.cg && s.num_line == 2'd2 && dir == -2'sd1 && s.ac == 9'sh40) s.ac = 9'sh27;
        else s.ac = s.ac + 9'(dir);
        s.ac = correct_ac(s, s.ac);
    endtask

    task automatic shift_display(inout st_t s, input logic signed [1:0] dir);
        logic signed [7:0] d;
        d = $signed({1'b0, s.disp_shift}) + 8'(dir);
        if (d == 8'sh50) s.disp_shift = 7'd0;
        else if (d == -8'sd1) s.disp_shift = 7'h4f;
        else s.disp_shift = d[6:0];
    endtask

    always_comb begin
        st_t s;
        logic [15:0] rd;
        logic we, cgw, clr;
        logic [6:0] wa;
        logic [7:0] wd;
        s = st;
        rd = 16'h0;
        we = 1'b0; cgw = 1'b0; wa = 7'h0; wd = 8'h0; clr = 1'b0;
        if (op_valid) begin
            case (op_kind)
                2'd0: begin                                        // port E written
                    if (s.pe[4] && !op_data[4] && !op_data[0]) begin   // E falls with R/W = 0
                        if (op_data[2]) begin                      // data_w
                            if (s.data_len == 4'd4) s.dr = s.dr | {4'h0, op_data[15:12]};
                            else s.dr = op_data[15:8];
                            we = 1'b1; cgw = s.cg; wa = 7'(s.ac); wd = s.dr;
                            s.busy_until = now + 48'(BUSY10);
                            update_ac(s, s.direction);
                            if (s.shift_on) shift_display(s, s.direction);
                        end else begin                             // control_w
                            if (s.data_len == 4'd4) s.ir = s.ir | {4'h0, op_data[15:12]};
                            else s.ir = op_data[15:8];
                            if (s.ir[7]) begin
                                s.cg = 1'b0; s.ac = 9'(s.ir[6:0]); s.ac = correct_ac(s, s.ac);
                                s.busy_until = now + 48'(BUSY10);
                            end else if (s.ir[6]) begin
                                s.cg = 1'b1; s.ac = 9'(s.ir[5:0]);
                                s.busy_until = now + 48'(BUSY10);
                            end else if (s.ir[5]) begin
                                s.char_size = s.ir[3] ? 5'd8 : (s.ir[2] ? 5'd10 : 5'd8);
                                s.data_len = s.ir[4] ? 4'd8 : 4'd4;
                                s.num_line = {1'b0, s.ir[3]} + 2'd1;
                                s.ac = correct_ac(s, s.ac);
                                s.busy_until = now + 48'(BUSY10);
                            end else if (s.ir[4]) begin
                                if (s.ir[3]) shift_display(s, s.ir[2] ? 2'sd1 : -2'sd1);
                                else update_ac(s, s.ir[2] ? 2'sd1 : -2'sd1);
                                s.busy_until = now + 48'(BUSY10);
                            end else if (s.ir[3]) begin
                                s.display_on = s.ir[2]; s.cursor_on = s.ir[1]; s.blink_on = s.ir[0];
                                s.busy_until = now + 48'(BUSY10);
                            end else if (s.ir[2]) begin
                                s.direction = s.ir[1] ? 2'sd1 : -2'sd1; s.shift_on = s.ir[0];
                                s.busy_until = now + 48'(BUSY10);
                            end else if (s.ir[1]) begin
                                s.ac = 9'sd0; s.cg = 1'b0; s.direction = 2'sd1; s.disp_shift = 7'd0;
                                s.busy_until = now + 48'(BUSY410);
                            end else if (s.ir[0]) begin
                                s.ac = 9'sd0; s.cg = 1'b0; s.direction = 2'sd1; s.disp_shift = 7'd0;
                                clr = 1'b1;
                                s.busy_until = now + 48'(BUSY410);
                            end
                        end
                    end
                    s.pe = op_data;
                end
                2'd1: begin                                        // port E read
                    if (s.pe[4] && s.pe[0]) begin
                        if (s.pe[2]) begin                         // data_r
                            logic [7:0] d;
                            d = s.cg ? cgram[6'(s.ac)] : ddram[7'(s.ac)];
                            if (s.data_len == 4'd4) d = {d[3:0], 4'h0};
                            rd = {d, 8'h00};
                            s.busy_until = now + 48'(BUSY10);
                            update_ac(s, s.direction);
                        end else begin                             // control_r
                            if (s.data_len == 4'd4) rd = {s.ac[3:0], 4'h0, 8'h00};
                            else rd = {(now < s.busy_until) ? 1'b1 : 1'b0, s.ac[6:0], 8'h00};
                        end
                    end
                end
                2'd2: case (op_addr)
                        24'hc80000: s.ledsw1 = op_data[7:0];
                        24'he00000: s.ledsw2 = op_data[7:0];
                        24'hd80000: s.d80 = op_data[7:0];
                        default: ;
                    endcase
                2'd3: case (op_addr)
                        24'hc80000: begin
                            logic [7:0] r;
                            r = 8'hff;
                            for (int i = 0; i < 6; i++) if (s.ledsw1[i]) r = r & keys[8 * i +: 8];
                            rd = {8'h00, r};
                        end
                        24'hd80000: rd = {8'h00, s.d80};
                        default: rd = 16'h0;
                    endcase
                default: ;
            endcase
        end
        rdata = rd;
        st_next = s;
        ram_we = we; ram_cg = cgw; ram_a = wa; ram_d = wd; clear_dd = clr;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= '0;
            st.direction <= 2'sd1;
            st.num_line <= 2'd1;
            st.char_size <= 5'd8;
            st.data_len <= 4'd8;
            st.busy_until <= 48'(BUSY410);
            for (int i = 0; i < 128; i++) ddram[i] <= 8'h20;
            for (int i = 0; i < 64; i++) cgram[i] <= 8'h00;
        end else begin
            st <= st_next;
            if (clear_dd) for (int i = 0; i < 128; i++) ddram[i] <= 8'h20;
            else if (ram_we) begin
                if (ram_cg) cgram[ram_a[5:0]] <= ram_d;
                else ddram[ram_a] <= ram_d;
            end
        end
    end

    assign leds = {st.ledsw2, st.ledsw1};
    assign d80 = st.d80;
endmodule
