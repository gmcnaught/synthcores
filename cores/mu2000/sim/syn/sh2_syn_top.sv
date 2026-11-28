// SPDX-License-Identifier: GPL-2.0-or-later
// Standalone Quartus check (size and timing) of srg320's SH-2 core (modules/srg320-sh, VER = 1)
// with the SH7604's multiplier, as the MU2000's CPU (milestone Y1/Y3 size table). The bus goes to
// virtual pins; MAC reads take the multiplier's data as the SH7604 does.
module sh2_syn_top (
    input  logic        CLK,
    input  logic        RST_N,
    input  logic        RES_N,
    input  logic        NMI_N,
    output logic [31:0] BUS_A,
    input  logic [31:0] BUS_DI,
    output logic [31:0] BUS_DO,
    output logic        BUS_WR,
    output logic [3:0]  BUS_BA,
    output logic        BUS_REQ,
    output logic        BUS_ID,
    input  logic        BUS_WAIT,
    input  logic [3:0]  INT_LVL,
    input  logic [7:0]  INT_VEC,
    input  logic        INT_REQ,
    output logic [3:0]  INT_MASK,
    output logic        INT_ACK,
    output logic        SLEEP
);
    logic [1:0]  mac_sel;
    logic [3:0]  mac_op;
    logic        mac_s, mac_we, mult_busy, tas, int_acp, vect_req;
    logic [31:0] mult_do, core_di;
    assign core_di = |mac_sel && mac_op == 4'b1110 && !mac_we ? mult_do : BUS_DI;
    SH_core #(.VER(1)) core (
        .CLK(CLK), .RST_N(RST_N), .CE(1'b1), .EN(1'b1), .RES_N(RES_N), .NMI_N(NMI_N),
        .BUS_A(BUS_A), .BUS_DI(core_di), .BUS_DO(BUS_DO), .BUS_WR(BUS_WR), .BUS_BA(BUS_BA),
        .BUS_REQ(BUS_REQ), .BUS_ID(BUS_ID), .BUS_TAS(tas), .BUS_WAIT(BUS_WAIT | mult_busy),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we),
        .INT_LVL(INT_LVL), .INT_VEC(INT_VEC), .INT_REQ(INT_REQ), .INT_MASK(INT_MASK),
        .INT_ACK(INT_ACK), .INT_ACP(int_acp), .VECT_REQ(vect_req), .VECT_WAIT(1'b0), .SLEEP(SLEEP)
    );
    SH7604_MULT mult (
        .CLK(CLK), .RST_N(RST_N), .CE_R(1'b1), .CE_F(1'b1), .EN(1'b1), .RES_N(RES_N),
        .CBUS_A(BUS_A), .CBUS_DI(|mac_sel && mac_op[3:2] == 2'b10 ? BUS_DI : BUS_DO), .CBUS_DO(mult_do), .CBUS_WR(BUS_WR), .CBUS_BA(BUS_BA),
        .CBUS_REQ(BUS_REQ), .CBUS_BUSY(mult_busy),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we)
    );
endmodule
