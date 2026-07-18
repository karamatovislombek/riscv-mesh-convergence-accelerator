// ---------------------------------------------------------------------------
// tb_soc -- top-level SoC simulation harness.
//
// Loads instruction/data images selected by plusargs and runs the core to
// completion (ECALL) or timeout:
//
//   +IMEM=<path>   instruction image   (default fw/build/demo_imem.hex)
//   +DMEM=<path>   data image          (default fw/build/demo_dmem.hex)
//   +EXPECT=<hex>  optional exit-code check (pass magic 0x600D0000)
//   +NAME=<str>    label for the run banner
//
// Console writes (sysio +0x0) are printed as they happen; the exit word
// (sysio +0x4) ends the run.  A match against +EXPECT (when supplied)
// decides PASS/FAIL; otherwise the exit code is just reported (used by the
// SW baseline, whose exit word is an elapsed-cycle count).
// ---------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_soc;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    string imem_path, dmem_path, run_name;
    logic [31:0] expect_code;
    logic        have_expect;

    wire         halted;
    wire         io_char_valid;
    wire [7:0]   io_char;
    wire         io_exit_valid;
    wire [31:0]  io_exit_code;
    wire         accel_irq;

    // DUT parameters can't take runtime strings, so the images are loaded
    // into the memories by hierarchical reference below.
    soc_top #(.IMEM_HEX(""), .DMEM_HEX("")) dut (
        .clk(clk), .rst_n(rst_n),
        .halted(halted),
        .io_char_valid(io_char_valid), .io_char(io_char),
        .io_exit_valid(io_exit_valid), .io_exit_code(io_exit_code),
        .accel_irq(accel_irq)
    );

    integer cyc;

    initial begin
        if (!$value$plusargs("IMEM=%s", imem_path))
            imem_path = "fw/build/demo_imem.hex";
        if (!$value$plusargs("DMEM=%s", dmem_path))
            dmem_path = "fw/build/demo_dmem.hex";
        if (!$value$plusargs("NAME=%s", run_name))
            run_name = "demo";
        have_expect = $value$plusargs("EXPECT=%h", expect_code);

        $readmemh(imem_path, dut.imem);
        $readmemh(dmem_path, dut.dmem);

        $display("=== tb_soc run: %s ===", run_name);
        repeat (4) @(negedge clk);
        rst_n = 1;
    end

    // console output
    always @(posedge clk) begin
        if (io_char_valid) $write("%c", io_char);
    end

    // end of simulation on exit-port write
    always @(posedge clk) begin
        if (io_exit_valid) begin
            $display("\n[%s] exit code = 0x%08x (%0d)",
                     run_name, io_exit_code, io_exit_code);
            if (have_expect) begin
                if (io_exit_code === expect_code)
                    $display("TB_RESULT: PASS (%s)", run_name);
                else
                    $display("TB_RESULT: FAIL (%s: got %08x want %08x)",
                             run_name, io_exit_code, expect_code);
            end else begin
                $display("TB_RESULT: PASS (%s, exit=%0d)",
                         run_name, io_exit_code);
            end
            $finish;
        end
    end

    initial begin
        cyc = 0;
        #200;
        forever begin
            @(posedge clk);
            cyc = cyc + 1;
            if (cyc > 20_000_000) begin
                $display("TB_RESULT: FAIL (%s timeout)", run_name);
                $finish;
            end
        end
    end

endmodule

`default_nettype wire
