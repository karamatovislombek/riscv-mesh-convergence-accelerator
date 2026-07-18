// ---------------------------------------------------------------------------
// soc_top -- minimal RISC-V SoC around the MCE accelerator.
//
//   0x0000_0000  IMEM   16 KiB instruction ROM ($readmemh at elaboration)
//   0x1000_0000  DMEM  128 KiB data RAM, true dual port:
//                        port A - CPU loads/stores (byte strobes)
//                        port B - accelerator DMA (read-only, dedicated)
//   0x4000_0000  MCE accelerator CSR window (256 B)
//   0x8000_0000  SYSIO: +0x0 console char (write)
//                       +0x4 exit/status word (write; testbench watches)
//                       +0x8 free-running cycle counter (read)
//
// The dedicated DMA port is the reason accelerator streaming never stalls
// CPU polling: there is no arbitration on the data-RAM fabric at all.
// Single bus master (the core), single-cycle slaves, registered read data.
// ---------------------------------------------------------------------------
`default_nettype none

module soc_top #(
    parameter IMEM_HEX = "fw/build/imem.hex",
    parameter DMEM_HEX = ""
) (
    input  wire         clk,
    input  wire         rst_n,

    output wire         halted,
    output logic        io_char_valid,
    output logic [7:0]  io_char,
    output logic        io_exit_valid,
    output logic [31:0] io_exit_code,
    output wire         accel_irq
);

    localparam int AW = 15;                       // DMEM: 32K words

    // ------------------------------------------------------------ CPU bus
    wire        m_valid;
    wire [31:0] m_addr, m_wdata;
    wire [3:0]  m_wstrb;
    logic       m_rvalid;
    logic [31:0] m_rdata;

    rv32i_core #(.RESET_PC(32'h0000_0000)) u_core (
        .clk(clk), .rst_n(rst_n),
        .m_valid(m_valid), .m_addr(m_addr), .m_wdata(m_wdata),
        .m_wstrb(m_wstrb), .m_ready(1'b1),
        .m_rvalid(m_rvalid), .m_rdata(m_rdata),
        .halted(halted)
    );

    wire sel_imem  = m_valid && (m_addr[31:28] == 4'h0);
    wire sel_dmem  = m_valid && (m_addr[31:28] == 4'h1);
    wire sel_accel = m_valid && (m_addr[31:28] == 4'h4);
    wire sel_sysio = m_valid && (m_addr[31:28] == 4'h8);

    // -------------------------------------------------------------- IMEM
    logic [31:0] imem [0:4095];                   // 16 KiB
    initial if (IMEM_HEX != "") $readmemh(IMEM_HEX, imem);

    logic [31:0] imem_q;
    always_ff @(posedge clk)
        if (sel_imem) imem_q <= imem[m_addr[13:2]];

    // -------------------------------------------------------------- DMEM
    logic [31:0] dmem [0:(1<<AW)-1];
    initial if (DMEM_HEX != "") $readmemh(DMEM_HEX, dmem);

    logic [31:0] dmem_q;
    wire [AW-1:0] a_widx = m_addr[AW+1:2];
    always_ff @(posedge clk) begin                // port A: CPU
        if (sel_dmem) begin
            if (m_wstrb[0]) dmem[a_widx][7:0]   <= m_wdata[7:0];
            if (m_wstrb[1]) dmem[a_widx][15:8]  <= m_wdata[15:8];
            if (m_wstrb[2]) dmem[a_widx][23:16] <= m_wdata[23:16];
            if (m_wstrb[3]) dmem[a_widx][31:24] <= m_wdata[31:24];
            dmem_q <= dmem[a_widx];
        end
    end

    wire          b_en;
    wire [AW-1:0] b_addr;
    logic [31:0]  b_q;
    always_ff @(posedge clk)                      // port B: DMA (read-only)
        if (b_en) b_q <= dmem[b_addr];

    // ------------------------------------------------------------- accel
    logic [31:0] accel_rdata;
    mce_accel_top #(.AW(AW), .DMEM_BASE(32'h1000_0000),
                    .DMEM_BYTES(1 << (AW + 2))) u_accel (
        .clk(clk), .rst_n(rst_n),
        .csr_sel(sel_accel), .csr_we(m_wstrb != 4'd0),
        .csr_addr(m_addr[7:0]), .csr_wdata(m_wdata),
        .csr_rdata(accel_rdata),
        .ram_en(b_en), .ram_addr(b_addr), .ram_rdata(b_q),
        .irq(accel_irq)
    );

    logic [31:0] accel_q;
    always_ff @(posedge clk)
        if (sel_accel) accel_q <= accel_rdata;

    // ------------------------------------------------------------- sysio
    logic [31:0] cycle_ctr;
    logic [31:0] sysio_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cycle_ctr     <= 32'd0;
            io_char_valid <= 1'b0;
            io_char       <= 8'd0;
            io_exit_valid <= 1'b0;
            io_exit_code  <= 32'd0;
            sysio_q       <= 32'd0;
        end else begin
            cycle_ctr     <= cycle_ctr + 1'b1;
            io_char_valid <= 1'b0;
            if (sel_sysio && m_wstrb != 4'd0) begin
                if (m_addr[3:0] == 4'h0) begin
                    io_char_valid <= 1'b1;
                    io_char       <= m_wdata[7:0];
                end
                if (m_addr[3:0] == 4'h4) begin
                    io_exit_valid <= 1'b1;
                    io_exit_code  <= m_wdata;
                end
            end
            if (sel_sysio)
                sysio_q <= (m_addr[3:0] == 4'h8) ? cycle_ctr : 32'd0;
        end
    end

    // ------------------------------------------------- read-data response
    logic sel_imem_q, sel_dmem_q, sel_accel_q, sel_sysio_q, rd_pending;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            {sel_imem_q, sel_dmem_q, sel_accel_q, sel_sysio_q} <= 4'd0;
            rd_pending <= 1'b0;
        end else begin
            sel_imem_q  <= sel_imem;
            sel_dmem_q  <= sel_dmem;
            sel_accel_q <= sel_accel;
            sel_sysio_q <= sel_sysio;
            rd_pending  <= m_valid && (m_wstrb == 4'd0);
        end
    end

    always_comb begin
        m_rvalid = rd_pending;
        case (1'b1)
            sel_imem_q:  m_rdata = imem_q;
            sel_dmem_q:  m_rdata = dmem_q;
            sel_accel_q: m_rdata = accel_q;
            sel_sysio_q: m_rdata = sysio_q;
            default:     m_rdata = 32'd0;
        endcase
    end

endmodule

`default_nettype wire
