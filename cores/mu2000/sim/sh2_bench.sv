// SPDX-License-Identifier: GPL-2.0-or-later
// MU2000 Y1 bench: srg320's SH_core (VER = 1, SH-2) with the SH-2 multiplier (SH7604_MULT),
// wired as modules/srg320-sh/SH7604/SH7604.sv does, on a memory model in C++ (DPI) with a
// configurable number of wait states. Simulation only.
//
// The core has no point where one instruction's whole state is visible (registers are written
// at WB, SR/GBR/VBR at EX, MACH/MACL in the multiplier, memory at MA). This bench follows each
// instruction down the pipeline with a sequence number (tag_ex/ma/wb), advanced on exactly the
// core's own stage-advance conditions (read through hierarchical references), and reports each
// state change to C++ with the sequence number of the instruction that made it. sh2_bench.cpp
// rebuilds the state after every instruction in program order.
module sh2_bench (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        res_n,
    input  logic        ce,          // clock enable: high on every other clock, as the Saturn's CE_R
    input  logic [31:0] cycle,
    input  logic        dbg
);
    import "DPI-C" function int unsigned mem_read(input int unsigned addr, input bit inst);
    import "DPI-C" function void mem_write(input int unsigned seq, input int unsigned addr,
                                           input int unsigned data, input int unsigned ba);
    import "DPI-C" function int mem_waits(input int unsigned addr, input bit write, input bit inst);
    import "DPI-C" function void ev_reg(input int unsigned seq, input int unsigned n, input int unsigned v);
    import "DPI-C" function void ev_ctrl(input int unsigned seq, input int unsigned which, input int unsigned v);
    import "DPI-C" function void ev_mac(input int unsigned seq, input int unsigned mach, input int unsigned macl);
    import "DPI-C" function void ev_retire(input int unsigned seq, input int unsigned pc, input int unsigned ir,
                                           input int unsigned cycle);
    import "DPI-C" function void ev_issue(input int unsigned seq, input int unsigned pc, input int unsigned ir,
                                          input int unsigned state, input int unsigned cycle);

    logic [31:0] bus_a, bus_di, bus_do;
    logic        bus_wr, bus_req, bus_id, bus_tas, bus_wait;
    logic [3:0]  bus_ba;
    logic [1:0]  mac_sel;
    logic [3:0]  mac_op;
    logic        mac_s, mac_we;
    logic [31:0] mult_do;
    logic        mult_busy;
    logic        mem_wait;

    SH_core #(.VER(1)) core (
        .CLK(clk), .RST_N(rst_n), .CE(ce), .EN(1'b1),
        .RES_N(res_n), .NMI_N(1'b1),
        .BUS_A(bus_a), .BUS_DI(bus_di), .BUS_DO(bus_do), .BUS_WR(bus_wr), .BUS_BA(bus_ba),
        .BUS_REQ(bus_req), .BUS_ID(bus_id), .BUS_TAS(bus_tas), .BUS_WAIT(bus_wait),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we),
        .INT_LVL(4'd0), .INT_VEC(8'd0), .INT_REQ(1'b0), .INT_MASK(), .INT_ACK(), .INT_ACP(),
        .VECT_REQ(), .VECT_WAIT(1'b0), .SLEEP()
    );

    // Memory: read data for the current request (combinational, as the SH7604 cache gives it
    // on a hit); MAC reads (STS MACx) come from the multiplier, as in SH7604.sv.
    logic [31:0] mem_rdata;
    always_comb begin
        mem_rdata = 32'h0;
        if (bus_req && !bus_wr)
            mem_rdata = mem_read(bus_a, bus_id);
    end
    assign bus_di = (|mac_sel && mac_op == 4'b1100 && !mac_we) ? mult_do : mem_rdata;
    wire [31:0] mult_di = (|mac_sel && mac_op[3:2] == 2'b10) ? mem_rdata : bus_do;
    wire [31:0] wr_data = (|mac_sel && mac_op == 4'b1110 && !mac_we) ? mult_do : bus_do;

    SH7604_MULT mult (
        .CLK(clk), .RST_N(rst_n), .CE_R(ce), .CE_F(!ce), .EN(1'b1), .RES_N(res_n),
        .CBUS_A(bus_a), .CBUS_DI(mult_di), .CBUS_DO(mult_do), .CBUS_WR(bus_wr), .CBUS_BA(bus_ba),
        .CBUS_REQ(bus_req), .CBUS_BUSY(mult_busy),
        .MAC_SEL(mac_sel), .MAC_OP(mac_op), .MAC_S(mac_s), .MAC_WE(mac_we)
    );

    // Wait states: a request is held for mem_waits() cycles before it completes. A new request
    // is one whose address/kind differs from the last completed one or follows a completed one.
    int          wcount;
    logic        in_access;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wcount <= 0; in_access <= 0;
        end else if (ce) begin
            if (bus_req && !mult_busy) begin
                if (!in_access) begin
                    if (mem_waits(bus_a, bus_wr, bus_id) > 0) begin
                        wcount <= mem_waits(bus_a, bus_wr, bus_id) - 1;
                        in_access <= 1;
                    end
                end else if (wcount > 0) begin
                    wcount <= wcount - 1;
                end else begin
                    in_access <= 0;
                end
            end else begin
                in_access <= 0;
            end
        end
    end
    assign mem_wait = bus_req && !mult_busy &&
                      ((!in_access && mem_waits(bus_a, bus_wr, bus_id) > 0) || (in_access && wcount > 0));
    assign bus_wait = mult_busy | mem_wait;

    // ---- Sequence tags, advanced on the core's own conditions -------------------------------
    typedef struct packed {
        logic        real_;    // a program instruction (not an exception step or a squashed slot)
        logic        last;     // its last state
        logic [31:0] seq;
    } tag_t;
    tag_t tag_ex, tag_ma, tag_wb;
    logic [31:0] seq_ctr, seq_cur, retired;

    wire id_stall  = core.ID_STALL;
    wire ex_stall  = core.EX_STALL;
    wire ma_stall  = core.MA_STALL;
    wire wb_stall  = core.WB_STALL;
    wire inst_split = core.INST_SPLIT;
    wire mawb_stall = core.MAWB_STALL;
    wire if_active = core.IF_ACTIVE;
    wire squash    = core.ID_DELAY_SLOT && !core.PIPE.EX.DI.BR.BD;
    wire exc       = core.RES_EXP || core.INT_EXP;
    wire is_real   = !exc && !squash;
    wire [2:0] state = core.STATE;
    wire [2:0] lst   = core.ID_DECI.LST;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tag_ex <= '0; tag_ma <= '0; tag_wb <= '0;
            seq_ctr <= 0; seq_cur <= 0; retired <= 0;
        end else if (!res_n) begin
            tag_ex <= '0; tag_ma <= '0; tag_wb <= '0;
        end else if (ce) begin
            // ID -> EX
            if (!id_stall) begin
                logic [31:0] s;
                s = seq_cur;
                if (is_real && state == 3'd0) begin
                    s = seq_ctr + 1;
                    seq_ctr <= seq_ctr + 1;
                    seq_cur <= seq_ctr + 1;
                    ev_issue(seq_ctr + 1, core.PIPE.ID.PC, {16'h0, core.DEC_IR}, 0, cycle);
                end
                tag_ex <= '{real_: is_real, last: state == lst, seq: s};
            end
            // EX -> MA; SR/GBR/VBR are written at EX
            if (!ex_stall) begin
                tag_ma <= tag_ex;
                if (core.PIPE.EX.DI.CTRL.W) begin
                    case (core.PIPE.EX.DI.CTRL.S)
                        2'd0: ev_ctrl(tag_ex.seq, 0, core.SR_NEW & 32'h000003F3);
                        2'd1: ev_ctrl(tag_ex.seq, 1, core.ALU_RES);
                        2'd2: ev_ctrl(tag_ex.seq, 2, core.ALU_RES);
                        default: ;
                    endcase
                end
            end
            // memory writes at MA
            if (bus_req && bus_wr && !bus_wait && tag_ma.real_)
                mem_write(tag_ma.seq, bus_a, wr_data, {28'h0, bus_ba});
            // MA -> WB
            if (!ma_stall && !inst_split)
                tag_wb <= tag_ma;
            else if (!(if_active && bus_wait) && mawb_stall)
                tag_wb <= tag_ma;
            // WB: register file writes, then the retire point
            // (exception steps write registers too: the reset's R15, an interrupt's pushes)
            if (core.REGS_WAE) ev_reg(tag_wb.seq, {27'h0, core.REGS_WAN}, core.REGS_WAD);
            if (core.REGS_WBE) ev_reg(tag_wb.seq, {27'h0, core.REGS_WBN}, core.REGS_WBD);
            if (tag_wb.real_ && tag_wb.last && !wb_stall && tag_wb.seq != retired) begin
                retired <= tag_wb.seq;
                ev_retire(tag_wb.seq, core.PIPE.WB.PC, {16'h0, core.PIPE.WB.IR}, cycle);
            end
        end
    end

    // MACH/MACL: a change is the result of the last multiplier write (serialised by MULT_BUSY)
    logic [31:0] mac_seq;
    logic [63:0] mac_prev;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mac_seq <= 0; mac_prev <= '0;
        end else begin
            // the writes that change MACH/MACL (LDS, CLRMAC) or start a multiply; a first
            // operand (MAC_SEL = 10 of a two-operand op) is accepted while the multiplier is busy
            if (ce && mac_we && tag_ma.real_ &&
                (mac_op == 4'b0100 || mac_op == 4'b1000 || mac_op == 4'b1111 ||
                 ((mac_op[3:2] == 2'b00 || mac_op == 4'b1001 || mac_op == 4'b1011) && mac_sel[0]) ||
                 (mac_op[3:1] == 3'b011 && mac_sel[1])))
                mac_seq <= tag_ma.seq;
            if ({mult.MACH, mult.MACL} != mac_prev) begin
                mac_prev <= {mult.MACH, mult.MACL};
                ev_mac(mac_seq, mult.MACH, mult.MACL);
            end
        end
    end
    always_ff @(posedge clk) if (dbg && ce)
        $display("c%0d PC=%h ID=%h EX=%h/%0d MA=%h WB=%h st=%0d/%0d idS=%b exS=%b maS=%b split=%b mawb=%b req=%b wr=%b a=%h wait=%b mbusy=%b macsel=%b op=%b we=%b ifa=%b maa=%b",
            cycle, core.PC, core.PIPE.ID.IR, core.PIPE.EX.IR, tag_ex.seq, core.PIPE.MA.IR, core.PIPE.WB.IR, state, lst,
            id_stall, ex_stall, ma_stall, inst_split, mawb_stall, bus_req, bus_wr, bus_a, bus_wait, mult_busy,
            mac_sel, mac_op, mac_we, if_active, core.MA_ACTIVE);
endmodule
