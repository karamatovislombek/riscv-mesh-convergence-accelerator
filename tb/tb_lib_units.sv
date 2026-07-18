// ---------------------------------------------------------------------------
// tb_lib_units -- randomized + directed verification of the arithmetic
// library blocks: divu_seq (64/32), sqrt64_seq, log2_u32, pow2_q16.
//
// Each DUT is driven with directed corner cases followed by NVEC random
// vectors (+NVEC=<n> plusarg, default 2000).  Every (stimulus, response)
// pair is written to sim/<block>_act.txt; tools/check_lib.py re-runs the
// bit-accurate Python model on the same stimulus and requires an exact match.
// ---------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_lib_units;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;              // 100 MHz

    integer nvec;
    integer fd_div, fd_sqrt, fd_log, fd_pow;
    integer errors = 0;

    // ------------------------------------------------------------------ DUTs
    logic         div_start;
    logic [63:0]  div_num;
    logic [31:0]  div_den;
    logic         div_busy, div_done, div_dbz;
    logic [63:0]  div_quo;
    logic [31:0]  div_rem;

    divu_seq #(.NW(64)) u_div (
        .clk(clk), .rst_n(rst_n), .start(div_start),
        .num(div_num), .den(div_den),
        .busy(div_busy), .done(div_done), .dbz(div_dbz),
        .quo(div_quo), .rem(div_rem)
    );

    logic         sq_start;
    logic [63:0]  sq_x;
    logic         sq_busy, sq_done;
    logic [31:0]  sq_root;

    sqrt64_seq u_sqrt (
        .clk(clk), .rst_n(rst_n), .start(sq_start), .x(sq_x),
        .busy(sq_busy), .done(sq_done), .root(sq_root)
    );

    logic         lg_start;
    logic [31:0]  lg_u;
    logic         lg_busy, lg_done, lg_err;
    logic [31:0]  lg_q16;

    log2_u32 u_log (
        .clk(clk), .rst_n(rst_n), .start(lg_start), .u(lg_u),
        .busy(lg_busy), .done(lg_done), .err(lg_err), .q16(lg_q16)
    );

    logic         pw_start;
    logic [31:0]  pw_y;
    logic         pw_busy, pw_done, pw_ovf;
    logic [31:0]  pw_res;

    pow2_q16 u_pow (
        .clk(clk), .rst_n(rst_n), .start(pw_start), .y(pw_y),
        .busy(pw_busy), .done(pw_done), .ovf(pw_ovf), .res(pw_res)
    );

    // ----------------------------------------------------------------- tasks
    task automatic run_div(input [63:0] n, input [31:0] d);
        begin
            @(negedge clk);
            div_num = n; div_den = d; div_start = 1;
            @(negedge clk);
            div_start = 0;
            wait (div_done);
            $fdisplay(fd_div, "%h %h %h %h %b", n, d, div_quo, div_rem, div_dbz);
            @(negedge clk);
        end
    endtask

    task automatic run_sqrt(input [63:0] x);
        begin
            @(negedge clk);
            sq_x = x; sq_start = 1;
            @(negedge clk);
            sq_start = 0;
            wait (sq_done);
            $fdisplay(fd_sqrt, "%h %h", x, sq_root);
            @(negedge clk);
        end
    endtask

    task automatic run_log(input [31:0] u);
        begin
            @(negedge clk);
            lg_u = u; lg_start = 1;
            @(negedge clk);
            lg_start = 0;
            wait (lg_done);
            $fdisplay(fd_log, "%h %h %b", u, lg_q16, lg_err);
            @(negedge clk);
        end
    endtask

    task automatic run_pow(input [31:0] y);
        begin
            @(negedge clk);
            pw_y = y; pw_start = 1;
            @(negedge clk);
            pw_start = 0;
            wait (pw_done);
            $fdisplay(fd_pow, "%h %h %b", y, pw_res, pw_ovf);
            @(negedge clk);
        end
    endtask

    // ------------------------------------------------------------- stimulus
    integer i;
    integer ptmp;
    logic [63:0] rn;
    initial begin
        if (!$value$plusargs("NVEC=%d", nvec)) nvec = 2000;
        fd_div  = $fopen("sim/div_act.txt",  "w");
        fd_sqrt = $fopen("sim/sqrt_act.txt", "w");
        fd_log  = $fopen("sim/log_act.txt",  "w");
        fd_pow  = $fopen("sim/pow_act.txt",  "w");

        div_start = 0; sq_start = 0; lg_start = 0; pw_start = 0;
        div_num = 0; div_den = 0; sq_x = 0; lg_u = 0; pw_y = 0;

        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        // ---- directed corner cases
        run_div(64'd0, 32'd1);
        run_div(64'hFFFF_FFFF_FFFF_FFFF, 32'd1);
        run_div(64'hFFFF_FFFF_FFFF_FFFF, 32'hFFFF_FFFF);
        run_div(64'd12345, 32'd0);                  // divide by zero
        run_div(64'd1, 32'hFFFF_FFFF);
        run_div(64'h8000_0000_0000_0000, 32'h8000_0000);

        run_sqrt(64'd0);
        run_sqrt(64'd1);
        run_sqrt(64'd2);
        run_sqrt(64'd25);
        run_sqrt(64'hFFFF_FFFF_FFFF_FFFF);
        run_sqrt(64'h4000_0000_0000_0000);          // exact power of two

        run_log(32'd0);                             // error path
        run_log(32'd1);
        run_log(32'h0001_0000);                     // 1.0 in Q16.16 -> 16.0
        run_log(32'h0002_0000);                     // 2.0 -> 17.0
        run_log(32'hFFFF_FFFF);

        run_pow(32'h0000_0000);                     // 2^0 = 1
        run_pow(32'h0000_8000);                     // 2^0.5
        run_pow(32'h000E_0000);                     // 2^14 (max before sat)
        run_pow(32'h000F_0000);                     // saturate
        run_pow(32'hFFF0_0000);                     // 2^-16 -> underflow-ish
        run_pow(32'h8000_0000);                     // very negative -> 0

        // ---- randomized
        for (i = 0; i < nvec; i = i + 1) begin
            rn = {$urandom(), $urandom()};
            case ($urandom_range(0, 2))
                0: run_div(rn, $urandom());
                1: run_div(rn >> $urandom_range(0, 48), $urandom());
                default: run_div(rn, $urandom_range(1, 1000));
            endcase
        end
        for (i = 0; i < nvec; i = i + 1) begin
            rn = {$urandom(), $urandom()};
            run_sqrt(rn >> $urandom_range(0, 40));
        end
        for (i = 0; i < nvec; i = i + 1)
            run_log($urandom());
        for (i = 0; i < nvec; i = i + 1) begin
            // keep exponents inside the meaningful range [-20, +16)
            ptmp = $urandom_range(0, 36 * 65536) - 20 * 65536;
            run_pow(ptmp);
        end

        $fclose(fd_div); $fclose(fd_sqrt); $fclose(fd_log); $fclose(fd_pow);
        $display("tb_lib_units: wrote %0d random vectors per block", nvec);
        $finish;
    end

endmodule

`default_nettype wire
