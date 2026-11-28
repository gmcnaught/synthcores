// SPDX-License-Identifier: GPL-2.0-or-later
// Evaluates srg320's SH-2 decoder (SH2_PKG::Decode, VER = 1) for one input and returns the
// fields the pipeline control uses, packed (sh2_decode_dump.cpp writes the table; layout in
// sh2_pipe_model.h of the reference patch).
module sh2_decode_dump (
    input  logic [15:0] ir,
    input  logic [2:0]  state,
    input  logic        t,
    input  logic        ds,
    input  logic        res,
    output logic [63:0] ctl
);
    import SH2_PKG::*;
    DecInstr_t d;
    always_comb begin
        d = Decode(ir, state, t, ds, res, 1'b0, 1'b0, 1'b0, 1'b1);
        ctl = '0;
        ctl[2:0]   = d.LST;
        ctl[3]     = d.SLP;
        ctl[4]     = d.IID;
        ctl[5]     = d.IBI;
        ctl[6]     = d.VECR;
        ctl[7]     = d.PCW;
        ctl[8]     = d.BR.BI;
        ctl[10:9]  = d.BR.BT;
        ctl[11]    = d.BR.BD;
        ctl[12]    = d.BR.BCV;
        ctl[13]    = d.MEM.R;
        ctl[14]    = d.MEM.W;
        ctl[16:15] = d.MEM.SZ;
        ctl[18:17] = d.MAC.S;
        ctl[19]    = d.MAC.R;
        ctl[20]    = d.MAC.W;
        ctl[24:21] = d.MAC.OP;
        ctl[29:25] = d.RA.N;
        ctl[30]    = d.RA.R;
        ctl[31]    = d.RA.W;
        ctl[36:32] = d.RB.N;
        ctl[37]    = d.RB.R;
        ctl[38]    = d.RB.W;
        ctl[39]    = d.R0R;
        ctl[40]    = d.ILI;
        ctl[41]    = d.MEM.DF;
        ctl[42]    = d.TAS;
        ctl[43]    = d.CTRL.W;
        ctl[45:44] = d.CTRL.S;
        ctl[46]    = d.MEM.ADDS == ALUA ? 1'b1 : 1'b0;   // unused by the model; kept for checks
    end
endmodule
