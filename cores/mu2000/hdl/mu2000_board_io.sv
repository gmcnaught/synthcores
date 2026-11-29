// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 board I/O as the reference models it (S-MU2000 src/mu2000.cpp, BSD-3-Clause, tarboh):
//   - the LCD on port E: an 8-bit HD44780 bus, data in bits 15-8, E bit 4 (latched on its falling
//     edge), RS bit 2 (1 = data), R/W bit 0; reads return the controller's byte in bits 15-8 while
//     E and R/W are high. The controller is synthframe's (modules/synthframe/hdl/panel/
//     synthframe_hd44780.sv, MAME's hd44780 as S-MU2000's is): DDRAM/CGRAM in memory with a
//     render port for the display, cleared an address a clock while busy. Its busy flag counts
//     CPU cycles (BUSY_EXT): 10 or 410 LCD cycles of 270 kHz, S-MU2000's busy until
//     now + n * 28000000 / 270000 (1,037 / 42,518 cycles; the module's flag is set while
//     t - t_set <= n, hence n - 1). 8-bit bus only (the firmware sets DL = 1).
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
    output logic [7:0]  d80,
    // the LCD's render port (synthframe_hd44780): 2 lines x 24 characters
    input  logic        r_line,
    input  logic [4:0]  r_pos,
    input  logic [2:0]  r_row,
    output logic [7:0]  r_code,
    output logic [4:0]  r_cgbits,
    output logic        r_is_cg,
    output logic        r_cursor,
    output logic        lcd_on,
    output logic        lcd_4bit     // a function set chose the 4-bit bus (not built; the firmware never does)
);
    localparam int BUSY10 = 1037, BUSY410 = 42518;   // 10 / 410 LCD cycles in CPU cycles

    logic [15:0] pe;
    logic [7:0]  ledsw1, ledsw2, d80_r;

    // the LCD bus: a write on E's falling edge with R/W = 0; a read while E and R/W are high
    wire lcd_wr = op_valid && op_kind == 2'd0 && pe[4] && !op_data[4] && !op_data[0];
    wire lcd_rd = op_valid && op_kind == 2'd1 && pe[4] && pe[0];
    wire lcd_rs = op_kind == 2'd0 ? op_data[2] : pe[2];
    logic [7:0] lcd_dout;

    // the controller's reset is synchronous: hold it through the first clock after rst_n
    logic lcd_reset;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) lcd_reset <= 1'b1;
        else lcd_reset <= 1'b0;

    synthframe_hd44780 #(.POS_W(5), .BUSY_EXT(1), .BUSY_SHORT(BUSY10 - 1), .BUSY_LONG(BUSY410 - 1)) lcd (
        .clk, .reset(lcd_reset),
        .cs(lcd_wr || lcd_rd), .wr(lcd_wr), .rd(lcd_rd), .rs(lcd_rs), .din(op_data[15:8]), .dout(lcd_dout),
        .busy_t_set(now[31:0]), .busy_t_read(now[31:0]),
        .r_line, .r_pos, .r_row, .r_code, .r_cgbits, .r_is_cg, .r_at_ac(), .r_cursor,
        .display_on(lcd_on), .cursor_on(), .blink_on()
    );

    always_comb begin
        rdata = 16'h0;
        if (op_valid)
            case (op_kind)
                2'd1: if (lcd_rd) rdata = {lcd_dout, 8'h00};
                2'd3: case (op_addr)
                        24'hc80000: begin
                            logic [7:0] r;
                            r = 8'hff;
                            for (int i = 0; i < 6; i++) if (ledsw1[i]) r = r & keys[8 * i +: 8];
                            rdata = {8'h00, r};
                        end
                        24'hd80000: rdata = {8'h00, d80_r};
                        default: rdata = 16'h0;
                    endcase
                default: ;
            endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pe <= 16'h0; ledsw1 <= 8'h0; ledsw2 <= 8'h0; d80_r <= 8'h0; lcd_4bit <= 1'b0;
        end else if (op_valid) begin
            if (lcd_wr && !lcd_rs && op_data[15:13] == 3'b001 && !op_data[12]) lcd_4bit <= 1'b1;
            case (op_kind)
                2'd0: pe <= op_data;
                2'd2: case (op_addr)
                        24'hc80000: ledsw1 <= op_data[7:0];
                        24'he00000: ledsw2 <= op_data[7:0];
                        24'hd80000: d80_r <= op_data[7:0];
                        default: ;
                    endcase
                default: ;
            endcase
        end
    end

    assign leds = {ledsw2, ledsw1};
    assign d80 = d80_r;
endmodule
