// ---------------------------------------------------------------------------
// tb_l2_engine -- file-driven verification of the streaming L2 engine.
//
// Reads sim/vectors/l2_tests.txt (written by tools/gen_vectors.py):
//   <ntests>
//   per test: "<rel> <n>", n lines "<a> <b>", then the expected line
//   "<ssd> <sumsq> <l2_abs> <norm_a> <l2_rel> <flags>"  (all hex).
//
// Every result register and flag must match the bit-accurate model exactly.
// Actual results are also dumped to sim/l2_act.txt so tools/check_results.py
// can report the deviation of the hardware against the double-precision
// NumPy-style reference.
// ---------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_l2_engine;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    logic         start, mode_rel;
    logic [23:0]  n_elems;
    logic         s_valid;
    logic [31:0]  s_a, s_b;
    logic         s_ready;
    logic         busy, done;
    logic [63:0]  ssd, sumsq_a;
    logic [31:0]  l2_abs, norm_a, l2_rel;
    logic         f_ovf, f_divzero, f_satq;

    l2_engine dut (
        .clk(clk), .rst_n(rst_n),
        .start(start), .n_elems(n_elems), .mode_rel(mode_rel),
        .s_valid(s_valid), .s_a(s_a), .s_b(s_b), .s_ready(s_ready),
        .busy(busy), .done(done),
        .ssd(ssd), .sumsq_a(sumsq_a),
        .l2_abs(l2_abs), .norm_a(norm_a), .l2_rel(l2_rel),
        .f_ovf(f_ovf), .f_divzero(f_divzero), .f_satq(f_satq)
    );

    integer fin, fout, nt, t, n, i, code;
    integer rel;
    integer fails;
    logic [31:0] va, vb;
    logic [63:0] e_ssd, e_sumsq;
    logic [31:0] e_abs, e_norm, e_rel;
    logic [7:0]  e_flags, a_flags;
    integer gap;

    initial begin
        start = 0; s_valid = 0; s_a = 0; s_b = 0;
        n_elems = 0; mode_rel = 0; fails = 0;

        fin  = $fopen("sim/vectors/l2_tests.txt", "r");
        fout = $fopen("sim/l2_act.txt", "w");
        if (fin == 0) begin
            $display("TB_RESULT: FAIL (cannot open vector file)");
            $finish;
        end

        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        code = $fscanf(fin, "%h\n", nt);
        for (t = 0; t < nt; t = t + 1) begin
            code = $fscanf(fin, "%h %h\n", rel, n);

            @(negedge clk);
            n_elems  = n[23:0];
            mode_rel = rel[0];
            start    = 1;
            @(negedge clk);
            start = 0;

            for (i = 0; i < n; i = i + 1) begin
                code = $fscanf(fin, "%h %h\n", va, vb);
                // random bubbles exercise the s_valid backpressure path
                gap = ($urandom_range(0, 9) == 0) ? $urandom_range(1, 3) : 0;
                while (gap > 0) begin
                    s_valid = 0;
                    @(negedge clk);
                    gap = gap - 1;
                end
                s_a = va; s_b = vb; s_valid = 1;
                @(negedge clk);
            end
            s_valid = 0;

            code = $fscanf(fin, "%h %h %h %h %h %h\n",
                           e_ssd, e_sumsq, e_abs, e_norm, e_rel, e_flags);

            wait (done);
            a_flags = ({7'd0, f_ovf} << 0) | ({7'd0, f_divzero} << 1)
                    | ({7'd0, f_satq} << 5);

            if (ssd !== e_ssd || sumsq_a !== e_sumsq || l2_abs !== e_abs ||
                (rel[0] && (norm_a !== e_norm || l2_rel !== e_rel)) ||
                a_flags !== e_flags) begin
                fails = fails + 1;
                if (fails <= 10) begin
                    $display("MISMATCH test %0d (n=%0d rel=%0d)", t, n, rel);
                    $display("  ssd  a=%h e=%h", ssd, e_ssd);
                    $display("  sumsq a=%h e=%h", sumsq_a, e_sumsq);
                    $display("  abs  a=%h e=%h  norm a=%h e=%h  rel a=%h e=%h",
                             l2_abs, e_abs, norm_a, e_norm, l2_rel, e_rel);
                    $display("  flags a=%h e=%h", a_flags, e_flags);
                end
            end
            $fdisplay(fout, "%0d %h %h %h %h", t, l2_abs, norm_a, l2_rel,
                      a_flags);
            @(negedge clk);
        end

        $fclose(fin); $fclose(fout);
        if (fails == 0)
            $display("TB_RESULT: PASS (%0d L2 tests bit-exact)", nt);
        else
            $display("TB_RESULT: FAIL (%0d/%0d tests mismatched)", fails, nt);
        $finish;
    end

    initial begin
        #500_000_000;
        $display("TB_RESULT: FAIL (timeout)");
        $finish;
    end

endmodule

`default_nettype wire
