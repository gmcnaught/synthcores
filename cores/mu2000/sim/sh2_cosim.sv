// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y2 co-simulation CPU: srg320's SH_core (VER = 1, SH-2) and the SH-2 multiplier
// (SH7604_MULT), wired as modules/srg320-sh/SH7604/SH7604.sv and the Y1 bench do, with the bus,
// the interrupt request and the wait input left to C++ (ref/sh2_cosim.cpp). The reference
// (S-MU2000) runs this instead of its interpreter, so its peripherals, the SWP30 sample boundary
// and the bus timing all see the core's own cycles. Simulation only.
//
// One CPU cycle is two clocks, CE on the first (as the Saturn drives CE_R and the Y1 bench does).
// mem_wait holds the current request (the C++ bus-timing model decides for how long); the read
// data is sampled on the cycle the request completes (mem_wait low).
module sh2_cosim (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        res_n,
    input  logic        ce,
    // bus
    output logic [31:0] bus_a,
    output logic [31:0] bus_wdata,   // write data (the multiplier's for STS.L MACx,@-Rn)
    output logic        bus_wr,
    output logic [3:0]  bus_ba,
    output logic        bus_req,     // a memory request (not a multiplier-only access)
    output logic        bus_id,      // instruction fetch
    output logic        mult_busy,   // the multiplier holds the pipeline this cycle
    input  logic [31:0] mem_rdata,
    input  logic        mem_wait,
    // interrupts (S-MU2000's INTC chooses the source; the core compares with its mask)
    input  logic [3:0]  int_lvl,
    input  logic [7:0]  int_vec,
    input  logic        int_req,
    output logic [3:0]  int_mask,
    output logic        int_ack,     // the vector-read step reached MA: the source is taken
    output logic        sleep,
    // lockstep check (MU2000_COSIM_CHECK): the instruction in MA, for the data access completing now
    output logic        bus_ma,       // the request is MA's data access (not an instruction fetch)
    output logic        tag_ma_real,  // a program instruction (not an exception step or a squashed slot)
    output logic        tag_ma_exc,   // an exception step (reset, interrupt)
    output logic [31:0] tag_ma_seq,
    output logic [3:0]  int_lvl_latch // the level of the interrupt the core has accepted
);
    import "DPI-C" function void cosim_ev_reg(input int unsigned n, input int unsigned v);
    import "DPI-C" function void cosim_ev_ctrl(input int unsigned seq, input bit exc, input int unsigned which,
                                               input int unsigned v);
    import "DPI-C" function void cosim_ev_retire(input int unsigned seq, input int unsigned pc, input int unsigned ir);
    import "DPI-C" function bit cosim_check_on();
    logic [31:0] core_do, core_di;
    logic [1:0]  mac_sel;
    logic [3:0]  mac_op;
    logic        mac_s, mac_we;
    logic [31:0] mult_do;
    logic        core_req, core_wr;
    logic        bus_wait;

    SH_core #(.VER(1)) core (
        .CLK(clk), .RST_N(rst_n), .CE(ce), .EN(1'b1),
        .RES_N(res_n), .NMI_N(1'b1),
        .BUS_A(bus_a), .BUS_DI(core_di), .BUS_DO(core_do), .BUS_WR(core_wr), .BUS_BA(bus_ba),
        .BUS_REQ(core_req), .BUS_ID(bus_id), .BUS_TAS(), .BUS_WAIT(bus_wait),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we),
        .INT_LVL(int_lvl), .INT_VEC(int_vec), .INT_REQ(int_req), .INT_MASK(int_mask),
        .INT_ACK(int_ack), .INT_ACP(),
        .VECT_REQ(), .VECT_WAIT(1'b0), .SLEEP(sleep)
    );

    // STS MACx reads come from the multiplier; MAC operands and LDS go to it (SH7604.sv)
    assign core_di = (|mac_sel && mac_op == 4'b1100 && !mac_we) ? mult_do : mem_rdata;
    wire [31:0] mult_di = (|mac_sel && mac_op[3:2] == 2'b10) ? mem_rdata : core_do;
    assign bus_wdata = (|mac_sel && mac_op == 4'b1110 && !mac_we) ? mult_do : core_do;

    SH7604_MULT mult (
        .CLK(clk), .RST_N(rst_n), .CE_R(ce), .CE_F(!ce), .EN(1'b1), .RES_N(res_n),
        .CBUS_A(bus_a), .CBUS_DI(mult_di), .CBUS_DO(mult_do), .CBUS_WR(core_wr), .CBUS_BA(bus_ba),
        .CBUS_REQ(core_req), .CBUS_BUSY(mult_busy),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we)
    );

    // ---- Sequence tags (the Y1 bench's, sim/sh2_bench.sv), advanced on the core's own conditions,
    // with an exception flag; only when the lockstep check is on
    typedef struct packed {
        logic        real_;
        logic        exc;
        logic        last;
        logic [31:0] seq;
    } tag_t;
    tag_t tag_ex, tag_ma, tag_wb;
    logic [31:0] seq_ctr, seq_cur, retired;
    wire squash = core.ID_DELAY_SLOT && !core.PIPE.EX.DI.BR.BD;
    wire exc    = core.RES_EXP || core.INT_EXP;
    wire is_real = !exc && !squash;
    bit check;
    initial check = cosim_check_on();
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tag_ex <= '0; tag_ma <= '0; tag_wb <= '0;
            seq_ctr <= 0; seq_cur <= 0; retired <= 0;
        end else if (!res_n) begin
            tag_ex <= '0; tag_ma <= '0; tag_wb <= '0;
        end else if (ce && check) begin
            if (!core.ID_STALL) begin
                logic [31:0] s;
                s = seq_cur;
                if (is_real && core.STATE == 3'd0) begin
                    s = seq_ctr + 1;
                    seq_ctr <= seq_ctr + 1;
                    seq_cur <= seq_ctr + 1;
                end
                tag_ex <= '{real_: is_real, exc: exc, last: core.STATE == core.ID_DECI.LST, seq: s};
            end
            if (!core.EX_STALL) begin
                tag_ma <= tag_ex;
                if (core.PIPE.EX.DI.CTRL.W) begin
                    case (core.PIPE.EX.DI.CTRL.S)
                        2'd0: cosim_ev_ctrl(tag_ex.seq, tag_ex.exc, 0, core.SR_NEW & 32'h000003F3);
                        2'd1: cosim_ev_ctrl(tag_ex.seq, tag_ex.exc, 1, core.ALU_RES);
                        2'd2: cosim_ev_ctrl(tag_ex.seq, tag_ex.exc, 2, core.ALU_RES);
                        default: ;
                    endcase
                end
            end
            if (!core.MA_STALL && !core.INST_SPLIT)
                tag_wb <= tag_ma;
            else if (!(core.IF_ACTIVE && bus_wait) && core.MAWB_STALL)
                tag_wb <= tag_ma;
            if (core.REGS_WAE) cosim_ev_reg({27'h0, core.REGS_WAN}, core.REGS_WAD);
            if (core.REGS_WBE) cosim_ev_reg({27'h0, core.REGS_WBN}, core.REGS_WBD);
            if (tag_wb.real_ && tag_wb.last && !core.WB_STALL && tag_wb.seq != retired) begin
                retired <= tag_wb.seq;
                cosim_ev_retire(tag_wb.seq, core.PIPE.WB.PC, {16'h0, core.PIPE.WB.IR});
            end
        end
    end
    assign bus_ma = (core.PIPE.MA.DI.MEM.R | core.PIPE.MA.DI.MEM.W) & core.MA_ACTIVE & ~core.MAWB_STALL;
    assign tag_ma_real = tag_ma.real_;
    assign tag_ma_exc = tag_ma.exc;
    assign tag_ma_seq = tag_ma.seq;
    assign int_lvl_latch = core.INT_LVL_LATCH;

    assign bus_req = core_req && !mult_busy;
    assign bus_wr = core_wr;
    assign bus_wait = mult_busy | (bus_req && mem_wait);
endmodule
