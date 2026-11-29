// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000: the SH7043's I/O ports A and E and the pin function controller (hardware manual sections
// 18 and 19) as the reference models them (S-MU2000 src/mame/cpu/sh_port.cpp and sh7042.cpp's pcf_*,
// BSD-3-Clause, Olivier Galibert and tarboh): plain registers. A data register reads back its own
// bits where the I/O register selects output and the pins (ext) elsewhere; the pins driven are
// dr & io. Port A's bits 31-24 do not exist (the reference's mask).
//
// Built for what the MU2000 firmware uses: ports A and E and the PFC registers PACRH, PACRL1/2,
// PBCR1/2, PCCR, PECR1/2 and IFCR as plain registers (the pin functions themselves are the board's
// wiring). Not built: ports B, C, D, F and PDCRH/L (never touched).
//
// Operations, one per clock: 0 read, 1 write, 16-bit register halves with a byte mask, as the
// reference's map splits them (op_addr is the 16-bit half's address, FFFF8380-FFFF83C9).
module sh7043_port (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        op_valid,
    input  logic        op_kind,     // 0 read, 1 write
    input  logic [7:0]  op_off,      // address - FFFF8380
    input  logic [15:0] op_wdata,
    input  logic [15:0] op_wmask,
    input  logic [31:0] ext_a,       // port A's pins as the board drives them
    input  logic [15:0] ext_e,       // port E's pins
    output logic [15:0] rdata,
    output logic [31:0] a_dr, a_io,  // the registers (the pins driven: dr & io)
    output logic [15:0] e_dr, e_io,
    output logic [31:0] pfc_ah_al_hi // PACRH (16) and PACRL1 (16), for the check
);
    localparam logic [31:0] A_MASK = 32'hff000000;
    logic [31:0] adr, aio;
    logic [15:0] edr, eio;
    logic [15:0] ah, c, ifr;
    logic [31:0] al, b, e;

    function automatic logic [31:0] a_read(input logic [31:0] dr, input logic [31:0] io, input logic [31:0] x);
        return ((~io & ~A_MASK) != 32'h0) ? ((dr & io) | (x & ~io)) : dr;
    endfunction
    function automatic logic [15:0] e_read(input logic [15:0] dr, input logic [15:0] io, input logic [15:0] x);
        return (~io != 16'h0) ? ((dr & io) | (x & ~io)) : dr;
    endfunction
    function automatic logic [15:0] comb16(input logic [15:0] old, input logic [15:0] d, input logic [15:0] m);
        return (old & ~m) | (d & m);
    endfunction

    always_comb begin
        logic [31:0] ar;
        ar = a_read(adr, aio, ext_a);
        case (op_off)
            8'h00: rdata = ar[31:16];
            8'h02: rdata = ar[15:0];
            8'h04: rdata = aio[31:16];
            8'h06: rdata = aio[15:0];
            8'h08: rdata = ah;
            8'h0c: rdata = al[31:16];
            8'h0e: rdata = al[15:0];
            8'h18: rdata = b[31:16];
            8'h1a: rdata = b[15:0];
            8'h1c: rdata = c;
            8'h30: rdata = e_read(edr, eio, ext_e);
            8'h34: rdata = eio;
            8'h38: rdata = e[31:16];
            8'h3a: rdata = e[15:0];
            8'h48: rdata = ifr;
            default: rdata = 16'h0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            adr <= 32'h0; aio <= 32'h0; edr <= 16'h0; eio <= 16'h0;
            ah <= 16'h0; al <= 32'h0; b <= 32'h0; c <= 16'h0; e <= 32'h0; ifr <= 16'h0;
        end else if (op_valid && op_kind) begin
            case (op_off)
                8'h00: adr[31:16] <= comb16(adr[31:16], op_wdata, op_wmask) & ~A_MASK[31:16];
                8'h02: adr[15:0]  <= comb16(adr[15:0], op_wdata, op_wmask);
                8'h04: aio[31:16] <= comb16(aio[31:16], op_wdata, op_wmask) & ~A_MASK[31:16];
                8'h06: aio[15:0]  <= comb16(aio[15:0], op_wdata, op_wmask);
                8'h08: ah <= comb16(ah, op_wdata, op_wmask);
                8'h0c: al[31:16] <= comb16(al[31:16], op_wdata, op_wmask);
                8'h0e: al[15:0]  <= comb16(al[15:0], op_wdata, op_wmask);
                8'h18: b[31:16] <= comb16(b[31:16], op_wdata, op_wmask);
                8'h1a: b[15:0]  <= comb16(b[15:0], op_wdata, op_wmask);
                8'h1c: c <= comb16(c, op_wdata, op_wmask);
                8'h30: edr <= comb16(edr, op_wdata, op_wmask);
                8'h34: eio <= comb16(eio, op_wdata, op_wmask);
                8'h38: e[31:16] <= comb16(e[31:16], op_wdata, op_wmask);
                8'h3a: e[15:0]  <= comb16(e[15:0], op_wdata, op_wmask);
                8'h48: ifr <= comb16(ifr, op_wdata, op_wmask);
                default: ;
            endcase
        end
    end

    assign a_dr = adr;
    assign a_io = aio;
    assign e_dr = edr;
    assign e_io = eio;
    assign pfc_ah_al_hi = {ah, al[31:16]};
endmodule
