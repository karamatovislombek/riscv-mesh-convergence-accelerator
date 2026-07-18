// ---------------------------------------------------------------------------
// mce_accel_top -- Mesh Convergence Estimation accelerator.
//
// Integrates the CSR file, the dual-stream read DMA, the streaming L2
// error-norm engine and the GCI scalar engine behind two interfaces:
//
//   * a word-wide CSR slave (combinational read data; the SoC wrapper
//     registers it to match the bus protocol), and
//   * a dedicated single-cycle read port into data RAM for the DMA.
//
// Registers are documented in docs/register_map.md; the byte offsets below
// are the single source of truth for firmware.
// ---------------------------------------------------------------------------
`default_nettype none

module mce_accel_top #(
    parameter int          AW         = 15,             // RAM word addr bits
    parameter logic [31:0] DMEM_BASE  = 32'h1000_0000,
    parameter int          DMEM_BYTES = 131072
) (
    input  wire           clk,
    input  wire           rst_n,

    // CSR slave port
    input  wire           csr_sel,
    input  wire           csr_we,
    input  wire  [7:0]    csr_addr,      // byte offset
    input  wire  [31:0]   csr_wdata,
    output logic [31:0]   csr_rdata,     // combinational

    // dedicated data-RAM read port
    output wire           ram_en,
    output wire  [AW-1:0] ram_addr,
    input  wire  [31:0]   ram_rdata,

    output wire           irq
);

    // ------------------------------------------------------------ registers
    logic [23:0] r_n;
    logic [31:0] r_src_a, r_src_b;
    logic [31:0] r_eps21, r_eps32, r_rref, r_fs, r_fnorm, r_pin;
    logic        r_irq_en, r_mode_rel, r_mode_fp;

    logic        done_l2_st, done_gci_st;
    logic [7:0]  l2_flags, gci_flags;
    logic [31:0] cycles_l2, cycles_gci;
    logic        cnt_l2_run, cnt_gci_run;

    // flag bit positions (match model/mce_ref.py)
    localparam int FB_OVF = 0, FB_DIVZERO = 1, FB_OSC = 2, FB_LOGDOM = 3,
                   FB_NONCONV = 4, FB_SATQ = 5, FB_RERR = 6, FB_ADDR = 7;

    // ------------------------------------------------------------- L2 + DMA
    logic        l2_start, l2_busy, l2_done;
    logic        s_valid, s_ready;
    logic [31:0] s_a, s_b;
    logic [63:0] ssd, sumsq_a;
    logic [31:0] l2_abs, norm_a, l2_rel;
    logic        l2_f_ovf, l2_f_dbz, l2_f_satq;

    logic        dma_active;
    logic [AW-1:0] base_a_w, base_b_w;

    l2_engine u_l2 (
        .clk(clk), .rst_n(rst_n),
        .start(l2_start), .n_elems(r_n), .mode_rel(r_mode_rel),
        .s_valid(s_valid), .s_a(s_a), .s_b(s_b), .s_ready(s_ready),
        .busy(l2_busy), .done(l2_done),
        .ssd(ssd), .sumsq_a(sumsq_a),
        .l2_abs(l2_abs), .norm_a(norm_a), .l2_rel(l2_rel),
        .f_ovf(l2_f_ovf), .f_divzero(l2_f_dbz), .f_satq(l2_f_satq)
    );

    mce_dma_rd #(.AW(AW)) u_dma (
        .clk(clk), .rst_n(rst_n),
        .start(l2_start), .n_pairs(r_n),
        .base_a_w(base_a_w), .base_b_w(base_b_w),
        .active(dma_active),
        .ram_en(ram_en), .ram_addr(ram_addr), .ram_rdata(ram_rdata),
        .pair_valid(s_valid), .pair_a(s_a), .pair_b(s_b),
        .pair_ready(s_ready)
    );

    // ------------------------------------------------------------------ GCI
    logic        gci_start, gci_busy, gci_done;
    logic [31:0] p_out, gci_out, ratio;
    logic        g_dbz, g_osc, g_logdom, g_nonconv, g_satq, g_rerr;

    gci_engine u_gci (
        .clk(clk), .rst_n(rst_n), .start(gci_start),
        .eps21(r_eps21), .eps32(r_eps32), .r_q16(r_rref), .fs_q16(r_fs),
        .fnorm(r_fnorm), .fixed_p(r_mode_fp), .p_in(r_pin),
        .busy(gci_busy), .done(gci_done),
        .p_out(p_out), .gci(gci_out), .ratio(ratio),
        .f_divzero(g_dbz), .f_osc(g_osc), .f_logdomain(g_logdom),
        .f_nonconv(g_nonconv), .f_satq(g_satq), .f_rerr(g_rerr)
    );

    // -------------------------------------------------- address translation
    wire [31:0] off_a = r_src_a - DMEM_BASE;
    wire [31:0] off_b = r_src_b - DMEM_BASE;
    wire [31:0] span  = {6'd0, r_n, 2'd0};              // N * 4 bytes
    wire src_a_ok = (r_src_a[1:0] == 2'd0) && (r_src_a >= DMEM_BASE) &&
                    ({1'b0, off_a} + {1'b0, span} <= {1'b0, DMEM_BYTES[31:0]});
    wire src_b_ok = (r_src_b[1:0] == 2'd0) && (r_src_b >= DMEM_BASE) &&
                    ({1'b0, off_b} + {1'b0, span} <= {1'b0, DMEM_BYTES[31:0]});
    assign base_a_w = off_a[AW+1:2];
    assign base_b_w = off_b[AW+1:2];

    wire busy_l2_any = l2_busy || dma_active || l2_start;

    // --------------------------------------------------------------- writes
    wire ctrl_wr = csr_sel && csr_we && (csr_addr == 8'h00);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_n <= '0; r_src_a <= '0; r_src_b <= '0;
            r_eps21 <= '0; r_eps32 <= '0; r_rref <= '0;
            r_fs <= '0; r_fnorm <= '0; r_pin <= '0;
            r_irq_en <= 1'b0; r_mode_rel <= 1'b0; r_mode_fp <= 1'b0;
            l2_start <= 1'b0; gci_start <= 1'b0;
            done_l2_st <= 1'b0; done_gci_st <= 1'b0;
            l2_flags <= '0; gci_flags <= '0;
            cycles_l2 <= '0; cycles_gci <= '0;
            cnt_l2_run <= 1'b0; cnt_gci_run <= 1'b0;
        end else begin
            l2_start  <= 1'b0;
            gci_start <= 1'b0;

            // configuration writes
            if (csr_sel && csr_we) begin
                case (csr_addr)
                    8'h08: r_n      <= csr_wdata[23:0];
                    8'h0C: r_src_a  <= csr_wdata;
                    8'h10: r_src_b  <= csr_wdata;
                    8'h14: r_eps21  <= csr_wdata;
                    8'h18: r_eps32  <= csr_wdata;
                    8'h1C: r_rref   <= csr_wdata;
                    8'h20: r_fs     <= csr_wdata;
                    8'h24: r_fnorm  <= csr_wdata;
                    8'h28: r_pin    <= csr_wdata;
                    default: ;
                endcase
            end

            if (ctrl_wr) begin
                r_irq_en   <= csr_wdata[3];
                r_mode_rel <= csr_wdata[4];
                r_mode_fp  <= csr_wdata[5];

                if (csr_wdata[2]) begin                 // CLEAR
                    done_l2_st  <= 1'b0;
                    done_gci_st <= 1'b0;
                    l2_flags    <= '0;
                    gci_flags   <= '0;
                end

                if (csr_wdata[0] && !busy_l2_any) begin // START_L2
                    done_l2_st <= 1'b0;
                    l2_flags   <= '0;
                    if (src_a_ok && src_b_ok) begin
                        l2_start   <= 1'b1;
                        cycles_l2  <= 32'd0;
                        cnt_l2_run <= 1'b1;
                    end else begin
                        l2_flags[FB_ADDR] <= 1'b1;
                        done_l2_st        <= 1'b1;
                    end
                end

                if (csr_wdata[1] && !gci_busy && !gci_start) begin // START_GCI
                    done_gci_st <= 1'b0;
                    gci_flags   <= '0;
                    gci_start   <= 1'b1;
                    cycles_gci  <= 32'd0;
                    cnt_gci_run <= 1'b1;
                end
            end

            // completion / flag capture
            if (l2_done) begin
                done_l2_st          <= 1'b1;
                cnt_l2_run          <= 1'b0;
                l2_flags[FB_OVF]    <= l2_f_ovf;
                l2_flags[FB_DIVZERO]<= l2_f_dbz;
                l2_flags[FB_SATQ]   <= l2_f_satq;
            end
            if (gci_done) begin
                done_gci_st           <= 1'b1;
                cnt_gci_run           <= 1'b0;
                gci_flags[FB_DIVZERO] <= g_dbz;
                gci_flags[FB_OSC]     <= g_osc;
                gci_flags[FB_LOGDOM]  <= g_logdom;
                gci_flags[FB_NONCONV] <= g_nonconv;
                gci_flags[FB_SATQ]    <= g_satq;
                gci_flags[FB_RERR]    <= g_rerr;
            end

            if (cnt_l2_run)  cycles_l2  <= cycles_l2 + 1'b1;
            if (cnt_gci_run) cycles_gci <= cycles_gci + 1'b1;
        end
    end

    // ---------------------------------------------------------------- reads
    wire [7:0]  flags_or = l2_flags | gci_flags;
    wire [31:0] ssd_lo   = ssd[31:0];
    wire [31:0] ssd_hi   = ssd[63:32];
    wire [31:0] sumsq_lo = sumsq_a[31:0];
    wire [31:0] sumsq_hi = sumsq_a[63:32];

    always_comb begin
        case (csr_addr)
            8'h00: csr_rdata = {26'd0, r_mode_fp, r_mode_rel, r_irq_en, 3'd0};
            8'h04: csr_rdata = {15'd0, irq, flags_or,
                                4'd0, done_gci_st, done_l2_st,
                                gci_busy, busy_l2_any};
            8'h08: csr_rdata = {8'd0, r_n};
            8'h0C: csr_rdata = r_src_a;
            8'h10: csr_rdata = r_src_b;
            8'h14: csr_rdata = r_eps21;
            8'h18: csr_rdata = r_eps32;
            8'h1C: csr_rdata = r_rref;
            8'h20: csr_rdata = r_fs;
            8'h24: csr_rdata = r_fnorm;
            8'h28: csr_rdata = r_pin;
            8'h30: csr_rdata = l2_abs;
            8'h34: csr_rdata = norm_a;
            8'h38: csr_rdata = l2_rel;
            8'h3C: csr_rdata = ssd_lo;
            8'h40: csr_rdata = ssd_hi;
            8'h44: csr_rdata = sumsq_lo;
            8'h48: csr_rdata = sumsq_hi;
            8'h4C: csr_rdata = p_out;
            8'h50: csr_rdata = gci_out;
            8'h54: csr_rdata = ratio;
            8'h58: csr_rdata = cycles_l2;
            8'h5C: csr_rdata = cycles_gci;
            8'h60: csr_rdata = 32'h4D43_4531;           // "MCE1"
            default: csr_rdata = 32'd0;
        endcase
    end

    assign irq = r_irq_en && (done_l2_st || done_gci_st);

endmodule

`default_nettype wire
