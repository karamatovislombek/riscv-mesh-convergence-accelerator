// ---------------------------------------------------------------------------
// tb_accel_top -- system-level verification of mce_accel_top.
//
// A behavioral single-cycle read RAM (the dual-port BRAM's port B) is
// preloaded from sim/vectors/accel_ram.hex.  A CSR BFM then:
//
//   1. runs every job in sim/vectors/accel_tests.txt end-to-end through
//      the DMA + L2 engine and bit-compares all result registers,
//   2. replays the first 100 GCI vectors through the CSR interface,
//   3. runs directed error cases (misaligned / out-of-range SRC, N = 0),
//   4. checks CLEAR, IRQ_EN and the ID register.
//
// Per-job cycle counts (CYCLES_L2 CSR) are appended to sim/accel_perf.txt.
// ---------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_accel_top;

    localparam int AW = 15;
    localparam logic [31:0] BASE = 32'h1000_0000;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    // CSR port
    logic        csr_sel, csr_we;
    logic [7:0]  csr_addr;
    logic [31:0] csr_wdata;
    logic [31:0] csr_rdata;

    // RAM port
    wire          ram_en;
    wire [AW-1:0] ram_addr;
    logic [31:0]  ram_rdata;

    wire irq;

    mce_accel_top #(.AW(AW), .DMEM_BASE(BASE), .DMEM_BYTES(131072)) dut (
        .clk(clk), .rst_n(rst_n),
        .csr_sel(csr_sel), .csr_we(csr_we), .csr_addr(csr_addr),
        .csr_wdata(csr_wdata), .csr_rdata(csr_rdata),
        .ram_en(ram_en), .ram_addr(ram_addr), .ram_rdata(ram_rdata),
        .irq(irq)
    );

    // behavioral 32K x 32 single-cycle read RAM
    logic [31:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk)
        if (ram_en) ram_rdata <= mem[ram_addr];

    // ------------------------------------------------------------- BFM tasks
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

    task automatic poll_done(input bit gci_side);
        logic [31:0] st;
        begin
            st = 0;
            while (st[gci_side ? 3 : 2] == 1'b0) rd(8'h04, st);
        end
    endtask

    integer fails;
    task automatic expect32(input [31:0] a, input [31:0] e, input [127:0] tag);
        if (a !== e) begin
            fails = fails + 1;
            if (fails <= 12)
                $display("MISMATCH %-12s a=%h e=%h", tag, a, e);
        end
    endtask

    // ---------------------------------------------------------------- test
    integer fman, fgci, fperf, code;
    integer nt, nwords, t, n, rel, oa, ob;
    logic [63:0] e_ssd, e_sumsq;
    logic [31:0] e_abs, e_norm, e_rel;
    logic [31:0] e_p, e_gci, e_ratio;
    logic [7:0]  e_flags;
    logic [31:0] v, st;
    logic [31:0] v21, v32, vr, vfs, vfn, vpin;
    integer      vfp, ngci_run;

    initial begin
        csr_sel = 0; csr_we = 0; csr_addr = 0; csr_wdata = 0;
        fails = 0;

        fman = $fopen("sim/vectors/accel_tests.txt", "r");
        fperf = $fopen("sim/accel_perf.txt", "w");
        if (fman == 0) begin
            $display("TB_RESULT: FAIL (no manifest)");
            $finish;
        end

        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        // ID register sanity
        rd(8'h60, v);
        expect32(v, 32'h4D43_4531, "ID");

        // ---- 1. DMA-driven L2 jobs
        code = $fscanf(fman, "%h %h\n", nt, nwords);
        $readmemh("sim/vectors/accel_ram.hex", mem, 0, nwords - 1);
        for (t = 0; t < nt; t = t + 1) begin
            code = $fscanf(fman, "%h %h %h %h %h %h %h %h %h %h\n",
                           rel, n, oa, ob, e_ssd, e_sumsq,
                           e_abs, e_norm, e_rel, e_flags);
            wr(8'h08, n[31:0]);
            wr(8'h0C, BASE + (oa * 4));
            wr(8'h10, BASE + (ob * 4));
            wr(8'h00, 32'h0000_0001 | (rel[0] ? 32'h10 : 32'h0));
            poll_done(1'b0);

            rd(8'h3C, v); expect32(v, e_ssd[31:0],  "SSD_LO");
            rd(8'h40, v); expect32(v, e_ssd[63:32], "SSD_HI");
            rd(8'h44, v); expect32(v, e_sumsq[31:0],  "SUMSQ_LO");
            rd(8'h48, v); expect32(v, e_sumsq[63:32], "SUMSQ_HI");
            rd(8'h30, v); expect32(v, e_abs, "L2_ABS");
            if (rel[0]) begin
                rd(8'h34, v); expect32(v, e_norm, "NORM_A");
                rd(8'h38, v); expect32(v, e_rel, "L2_REL");
            end
            rd(8'h04, st);
            expect32({24'd0, st[15:8]}, {24'd0, e_flags}, "FLAGS_L2");
            rd(8'h58, v);
            $fdisplay(fperf, "%0d %0d %0d", t, n, v);
        end
        $fclose(fman);

        // ---- 2. GCI vectors through the CSR interface
        fgci = $fopen("sim/vectors/gci_tests.txt", "r");
        code = $fscanf(fgci, "%h\n", ngci_run);
        if (ngci_run > 100) ngci_run = 100;
        for (t = 0; t < ngci_run; t = t + 1) begin
            code = $fscanf(fgci, "%h %h %h %h %h %h %h %h %h %h %h\n",
                           v21, v32, vr, vfs, vfn, vfp, vpin,
                           e_p, e_gci, e_ratio, e_flags);
            wr(8'h14, v21);
            wr(8'h18, v32);
            wr(8'h1C, vr);
            wr(8'h20, vfs);
            wr(8'h24, vfn);
            wr(8'h28, vpin);
            wr(8'h00, 32'h0000_0002 | (vfp[0] ? 32'h20 : 32'h0));
            poll_done(1'b1);
            rd(8'h4C, v); expect32(v, e_p, "P_OUT");
            rd(8'h50, v); expect32(v, e_gci, "GCI_OUT");
            rd(8'h54, v); expect32(v, e_ratio, "RATIO");
            rd(8'h04, st);
            expect32({24'd0, st[15:8]}, {24'd0, e_flags}, "FLAGS_GCI");
        end
        $fclose(fgci);

        // ---- 3. directed error cases
        wr(8'h00, 32'h0000_0004);              // CLEAR
        wr(8'h08, 32'd16);
        wr(8'h0C, BASE + 32'd2);               // misaligned
        wr(8'h10, BASE);
        wr(8'h00, 32'h0000_0001);
        poll_done(1'b0);
        rd(8'h04, st);
        expect32({24'd0, st[15:8]}, 32'h0000_0080, "ADDRERR_A");

        wr(8'h0C, BASE);
        wr(8'h10, 32'h1002_0000 - 32'd32);     // B ends 8 words past top
        wr(8'h08, 32'd16);
        wr(8'h00, 32'h0000_0001);
        poll_done(1'b0);
        rd(8'h04, st);
        expect32({24'd0, st[15:8]}, 32'h0000_0080, "ADDRERR_B");

        wr(8'h08, 32'd0);                      // N = 0
        wr(8'h0C, BASE);
        wr(8'h10, BASE);
        wr(8'h00, 32'h0000_0001);
        poll_done(1'b0);
        rd(8'h04, st);
        expect32({24'd0, st[15:8]}, 32'h0000_0002, "N0_DIVZERO");

        // ---- 4. CLEAR and IRQ behaviour
        expect32({31'd0, irq}, 32'd0, "IRQ_OFF");
        wr(8'h00, 32'h0000_0008);              // IRQ_EN (done still sticky)
        expect32({31'd0, irq}, 32'd1, "IRQ_ON");
        wr(8'h00, 32'h0000_000C);              // CLEAR + IRQ_EN
        rd(8'h04, st);
        expect32(st & 32'h0001_FF0C, 32'd0, "CLEARED");
        expect32({31'd0, irq}, 32'd0, "IRQ_CLR");

        $fclose(fperf);
        if (fails == 0)
            $display("TB_RESULT: PASS (%0d DMA jobs + %0d GCI jobs + directed)",
                     nt, ngci_run);
        else
            $display("TB_RESULT: FAIL (%0d mismatches)", fails);
        $finish;
    end

    initial begin
        #400_000_000;
        $display("TB_RESULT: FAIL (timeout)");
        $finish;
    end

endmodule

`default_nettype wire
