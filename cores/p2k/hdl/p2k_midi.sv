// SPDX-License-Identifier: GPL-3.0-or-later
// MIDI in for the Proteus 2000: the MiSTer UART line (MidiLink) is received by synthframe_midi_rx,
// which takes 31250 or 9600 baud (some MiSTer kernels leave ttyS1 at 9600), and every byte is sent
// again at 31250 baud, 8N1, to the CPU's UART1 receive pin, as the OS programs it (UBG 33 at 33 MHz).
// A byte is started only while `hold` is low (UART1's 3-character receive FIFO is not full), so a
// CPU that is held up (a flash write waiting for the flash save, a flash erase inside one bus cycle)
// never loses a byte to a UART overrun: the bytes wait here instead. The queue holds 1024 bytes
// (one M10K, 328 ms of a full-rate stream); a byte that arrives with it full is dropped and counted
// in `dropped`.
module p2k_midi #(
    parameter longint CLK_HZ = 88_200_000
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        uart_rxd,
    input  logic        hold,              // UART1 receive FIFO full (clk domain): start no byte
    output logic        cpu_rxd,
    output logic        activity,          // a byte arrived (one clock)
    output logic [15:0] dropped            // bytes lost to a full queue (saturates)
);
    logic       bv;
    logic [7:0] bd;
    synthframe_midi_rx #(.CLK_HZ(CLK_HZ)) rx (
        .clk, .rst, .rxd(uart_rxd), .byte_valid(bv), .byte_data(bd), .frame_err(), .alt());
    assign activity = bv;

    logic [7:0]  q [1024];
    logic [10:0] wp, rp;
    wire         q_empty = wp == rp;
    wire         q_full  = wp[9:0] == rp[9:0] && wp[10] != rp[10];
    logic [7:0]  q_out;
    always_ff @(posedge clk) begin           // block RAM: registered read, write port
        q_out <= q[rp[9:0]];
        if (bv && !q_full) q[wp[9:0]] <= bd;
    end

    logic [31:0] acc;               // bit timing: CLK_HZ / 31250 clocks a bit, fractional
    logic [3:0]  bit_n;             // 0 idle, 1 start, 2-9 data, 10 stop
    logic [7:0]  sh;
    logic        rd_pend;           // q_out holds the next byte from the next clock
    wire         bit_end = acc + 32'd31_250 >= 32'(CLK_HZ);
    always_ff @(posedge clk) begin
        if (rst) begin
            wp <= '0; rp <= '0; bit_n <= '0; acc <= '0; cpu_rxd <= 1'b1; rd_pend <= 1'b0; dropped <= '0;
        end else begin
            if (bv) begin
                if (!q_full) wp <= wp + 11'd1;
                else if (dropped != 16'hFFFF) dropped <= dropped + 16'd1;
            end
            if (bit_n == 4'd0) begin
                cpu_rxd <= 1'b1;
                if (rd_pend) begin
                    rd_pend <= 1'b0;
                    sh <= q_out;
                    rp <= rp + 11'd1;
                    bit_n <= 4'd1;
                    acc <= '0;
                    cpu_rxd <= 1'b0;                     // start bit
                end else if (!q_empty && !hold)
                    rd_pend <= 1'b1;
            end else begin
                acc <= bit_end ? acc + 32'd31_250 - 32'(CLK_HZ) : acc + 32'd31_250;
                if (bit_end) begin
                    if (bit_n == 4'd10) begin
                        bit_n <= 4'd0;                   // stop bit done
                    end else begin
                        bit_n <= bit_n + 4'd1;
                        if (bit_n == 4'd9) cpu_rxd <= 1'b1;   // stop bit
                        else begin
                            cpu_rxd <= sh[0];
                            sh <= {1'b0, sh[7:1]};
                        end
                    end
                end
            end
        end
    end
endmodule
