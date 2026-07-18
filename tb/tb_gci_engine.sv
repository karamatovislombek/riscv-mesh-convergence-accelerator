// ---------------------------------------------------------------------------
// tb_gci_engine -- file-driven verification of the GCI scalar engine.
//
// Reads sim/vectors/gci_tests.txt (tools/gen_vectors.py): one job per line,
//   "<e21> <e32> <r> <fs> <fnorm> <fp> <p_in>  <p> <gci> <ratio> <flags>"
// stimulus first, bit-exact expected results last (all hex).
// Actuals go to sim/gci_act.txt for the float-deviation report.
// ---------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_gci_engine;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    logic         start;
    logic [31:0]  eps21, eps32, r_q16, fs_q16, fnorm, p_in;
    logic         fixed_p;
    logic         busy, done;
    logic [31:0]  p_out, gci, ratio;
    logic         f_divzero, f_osc, f_logdomain, f_nonconv, f_satq, f_rerr;

    gci_engine dut (
        .clk(clk), .rst_n(rst_n), .start(start),
        .eps21(eps21), .eps32(eps32), .r_q16(r_q16), .fs_q16(fs_q16),
        .fnorm(fnorm), .fixed_p(fixed_p), .p_in(p_in),
        .busy(busy), .done(done),
        .p_out(p_out), .gci(gci), .ratio(ratio),
        .f_divzero(f_divzero), .f_osc(f_osc), .f_logdomain(f_logdomain),
        .f_nonconv(f_nonconv), .f_satq(f_satq), .f_rerr(f_rerr)
    );

    integer fin, fout, nt, t, code, fails;
    logic [31:0] v21, v32, vr, vfs, vfn, vpin;
    integer      vfp;
    logic [31:0] e_p, e_gci, e_ratio;
    logic [7:0]  e_flags, a_flags;

    initial begin
        start = 0; eps21 = 0; eps32 = 0; r_q16 = 0; fs_q16 = 0;
        fnorm = 0; fixed_p = 0; p_in = 0; fails = 0;

        fin  = $fopen("sim/vectors/gci_tests.txt", "r");
        fout = $fopen("sim/gci_act.txt", "w");
        if (fin == 0) begin
            $display("TB_RESULT: FAIL (cannot open vector file)");
            $finish;
        end

        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        code = $fscanf(fin, "%h\n", nt);
        for (t = 0; t < nt; t = t + 1) begin
            code = $fscanf(fin, "%h %h %h %h %h %h %h %h %h %h %h\n",
                           v21, v32, vr, vfs, vfn, vfp, vpin,
                           e_p, e_gci, e_ratio, e_flags);
            @(negedge clk);
            eps21 = v21; eps32 = v32; r_q16 = vr; fs_q16 = vfs;
            fnorm = vfn; fixed_p = vfp[0]; p_in = vpin;
            start = 1;
            @(negedge clk);
            start = 0;

            wait (done);
            a_flags = ({7'd0, f_divzero}  << 1)
                    | ({7'd0, f_osc}      << 2)
                    | ({7'd0, f_logdomain}<< 3)
                    | ({7'd0, f_nonconv}  << 4)
                    | ({7'd0, f_satq}     << 5)
                    | ({7'd0, f_rerr}     << 6);

            if (p_out !== e_p || gci !== e_gci || ratio !== e_ratio ||
                a_flags !== e_flags) begin
                fails = fails + 1;
                if (fails <= 10) begin
                    $display("MISMATCH test %0d", t);
                    $display("  in : e21=%h e32=%h r=%h fs=%h fn=%h fp=%0d pin=%h",
                             v21, v32, vr, vfs, vfn, vfp, vpin);
                    $display("  p    a=%h e=%h", p_out, e_p);
                    $display("  gci  a=%h e=%h", gci, e_gci);
                    $display("  rat  a=%h e=%h", ratio, e_ratio);
                    $display("  flag a=%h e=%h", a_flags, e_flags);
                end
            end
            $fdisplay(fout, "%0d %h %h %h %h", t, p_out, gci, ratio, a_flags);
            @(negedge clk);
        end

        $fclose(fin); $fclose(fout);
        if (fails == 0)
            $display("TB_RESULT: PASS (%0d GCI tests bit-exact)", nt);
        else
            $display("TB_RESULT: FAIL (%0d/%0d tests mismatched)", fails, nt);
        $finish;
    end

    initial begin
        #200_000_000;
        $display("TB_RESULT: FAIL (timeout)");
        $finish;
    end

endmodule

`default_nettype wire
