// ---------------------------------------------------------------------------
// tb_perf -- accelerator throughput measurement.
//
// Fills the RAM procedurally with an xorshift32 stream (replicated exactly
// in tools/check_perf.py), runs one relative-mode L2 job of +N= elements
// (default 32768) and dumps every result register plus the CYCLES_L2
// counter to sim/perf_out.txt.  The checker script verifies the results
// bit-exactly against the model and derives the headline numbers
// (cycles/element, ms at 100 MHz, effective read bandwidth).
// ---------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_perf;

    localparam int AW = 16;   // 256 KiB config: N up to 32768
    localparam logic [31:0] BASE = 32'h1000_0000;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    logic        csr_sel, csr_we;
    logic [7:0]  csr_addr;
    logic [31:0] csr_wdata;
    logic [31:0] csr_rdata;
    wire          ram_en;
    wire [AW-1:0] ram_addr;
    logic [31:0]  ram_rdata;
    wire irq;

    mce_accel_top #(.AW(AW), .DMEM_BASE(BASE), .DMEM_BYTES(262144)) dut (
        .clk(clk), .rst_n(rst_n),
        .csr_sel(csr_sel), .csr_we(csr_we), .csr_addr(csr_addr),
        .csr_wdata(csr_wdata), .csr_rdata(csr_rdata),
        .ram_en(ram_en), .ram_addr(ram_addr), .ram_rdata(ram_rdata),
        .irq(irq)
    );

    logic [31:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk)
        if (ram_en) ram_rdata <= mem[ram_addr];

    task automatic wr(input [7:0] a, input [31:0] d);
        begin
            @(negedge clk);
            csr_sel = 1; csr_we = 1; csr_addr = a; csr_wdata = d;
            @(negedge clk);
            csr_sel = 0; csr_we = 0;
        end
    endtask

    task automatic rd(input [7:0] a, output [31:0] d);
        begin
            @(negedge clk);
            csr_sel = 1; csr_we = 0; csr_addr = a;
            #1 d = csr_rdata;
            @(negedge clk);
            csr_sel = 0;
        end
    endtask

    // xorshift32 -- must match tools/check_perf.py exactly
    function automatic [31:0] xs32(input [31:0] x);
        logic [31:0] y;
        begin
            y = x ^ (x << 13);
            y = y ^ (y >> 17);
            y = y ^ (y << 5);
            xs32 = y;
        end
    endfunction

    integer n, i, fout;
    logic [31:0] seed, st, v;

    initial begin
        csr_sel = 0; csr_we = 0; csr_addr = 0; csr_wdata = 0;
        if (!$value$plusargs("N=%d", n)) n = 32768;
        if (n > 32768) n = 32768;       // A and B must both fit in 64K words
        if (!$value$plusargs("SEED=%h", seed)) seed = 32'hC0FFEE01;

        // sequential fill: draws 0..n-1 -> A, draws n..2n-1 -> B,
        // values constrained to +/-32.0 (Q16.16) so nothing saturates
        for (i = 0; i < 2 * n; i = i + 1) begin
            seed = xs32(seed);
            mem[i] = {{10{seed[21]}}, seed[21:0]};
        end

        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        wr(8'h08, n);
        wr(8'h0C, BASE);
        wr(8'h10, BASE + (n * 4));
        wr(8'h00, 32'h0000_0011);          // START_L2 | MODE_REL
        st = 0;
        while (st[2] == 1'b0) rd(8'h04, st);

        fout = $fopen("sim/perf_out.txt", "w");
        $fwrite(fout, "%0d", n);
        rd(8'h58, v); $fwrite(fout, " %0d", v);
        rd(8'h3C, v); $fwrite(fout, " %h", v);
        rd(8'h40, v); $fwrite(fout, " %h", v);
        rd(8'h44, v); $fwrite(fout, " %h", v);
        rd(8'h48, v); $fwrite(fout, " %h", v);
        rd(8'h30, v); $fwrite(fout, " %h", v);
        rd(8'h34, v); $fwrite(fout, " %h", v);
        rd(8'h38, v); $fwrite(fout, " %h", v);
        rd(8'h04, v); $fwrite(fout, " %h\n", v[15:8]);
        $fclose(fout);
        $display("TB_RESULT: PASS (perf run complete, N=%0d)", n);
        $finish;
    end

    initial begin
        #400_000_000;
        $display("TB_RESULT: FAIL (timeout)");
        $finish;
    end

endmodule

`default_nettype wire
