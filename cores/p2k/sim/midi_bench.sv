// SPDX-License-Identifier: GPL-3.0-or-later
// p2k_midi in front of the MCF5206e UART1 (mcf5206e_periph), for sim/midi_tb.cpp. One clock, ce_sys
// every clock; p2k_midi's CLK_HZ = 1 MHz makes a 31250-baud bit 32 clocks, as UBG = 1 does.
// bypass = 1 connects the line straight to the UART (the wiring before the hold input).
module midi_bench (
    input  logic        clk,
    input  logic        reset,
    input  logic        line,
    input  logic        bypass,
    input  logic        sel,
    input  logic        wr,
    input  logic [9:0]  offs,
    input  logic        uds,
    input  logic        lds,
    input  logic [15:0] din,
    output logic [15:0] dout,
    output logic [15:0] dropped
);
    logic rxd, full;
    p2k_midi #(.CLK_HZ(1_000_000)) midi (
        .clk, .rst(reset), .uart_rxd(line), .hold(full), .cpu_rxd(rxd), .activity(), .dropped);
    mcf5206e_periph per (
        .clk, .ce_sys(1'b1), .reset, .sel, .wr, .offs, .uds, .lds, .din, .dout, .ipl(), .warp_level(3'd0),
        .u1_rxd(bypass ? line : rxd), .u2_rxd(1'b1), .u1_txd(), .u2_txd(), .u1_rx_full(full),
        .pp_in(8'hff), .pp_out(), .pp_ddr());
endmodule
