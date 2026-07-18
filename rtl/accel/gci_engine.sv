// ---------------------------------------------------------------------------
// gci_engine -- Grid Convergence Index scalar engine.
//
// Implements the constant-ratio GCI procedure of Celik et al. (2008):
//
//   observed order  p   = log2(|eps32| / |eps21|) / log2(r)
//   error estimate  ea  = |eps21| / fnorm          (fnorm = 0 : absolute)
//   GCI_fine            = Fs * ea / (r^p - 1)
//
// In observed-p mode the identity r^p == |eps32|/|eps21| makes the pow2
// unit unnecessary; the denominator is (ratio - 1), computed exactly.
// In fixed-p mode (formal-order studies) the user supplies p and the
// denominator is evaluated as pow2(p * log2 r) - 1.
//
// One FSM sequences a single shared 64/32 divider, one log2 unit and one
// pow2 unit through the whole computation (~350 cycles / job).
//
// Formats: eps21/eps32/fnorm/p in Q8.24, r/Fs in Q16.16, outputs Q8.24.
// The log2-offset trick (offsets of same-format operands cancel in
// lb - la) makes the p computation independent of the eps input format.
// ---------------------------------------------------------------------------
`default_nettype none

module gci_engine (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         start,
    input  wire [31:0]  eps21,     // signed Q8.24
    input  wire [31:0]  eps32,     // signed Q8.24
    input  wire [31:0]  r_q16,     // unsigned Q16.16, must be > 1.0
    input  wire [31:0]  fs_q16,    // unsigned Q16.16 (1.25 typical)
    input  wire [31:0]  fnorm,     // unsigned Q8.24, 0 = absolute-error mode
    input  wire         fixed_p,
    input  wire [31:0]  p_in,      // signed Q8.24 (fixed-p mode)

    output logic        busy,
    output logic        done,      // 1-cycle pulse

    output logic [31:0] p_out,     // signed Q8.24
    output logic [31:0] gci,       // unsigned Q8.24
    output logic [31:0] ratio,     // unsigned Q16.16 (= r^p in observed mode)
    output logic        f_divzero,
    output logic        f_osc,
    output logic        f_logdomain,
    output logic        f_nonconv,
    output logic        f_satq,
    output logic        f_rerr
);

    typedef enum logic [3:0] {
        ST_IDLE, ST_CHECK,
        ST_LOG_A, ST_LOG_B, ST_LOG_R,
        ST_DIV_P, ST_DIV_RATIO,
        ST_MUL_Y, ST_POW2, ST_CHECK2,
        ST_DIV_EA, ST_DIV_G, ST_DONE
    } state_e;

    state_e state;

    // latched operands / intermediates
    logic [31:0] a21, a32;          // |eps21|, |eps32|
    logic        neg21, neg32;
    logic [31:0] la, lb;            // log2 raw (Q16.16, >= 0)
    logic [31:0] lrr;               // log2(r) - 16.0, Q16.16, > 0
    logic [31:0] rp;                // r^p, Q16.16
    logic [31:0] ea;                // Q8.24
    logic        fixed_p_q;
    logic [31:0] p_in_q;

    function automatic [31:0] absv(input [31:0] v);
        absv = v[31] ? (~v + 32'd1) : v;
    endfunction

    // ------------------------------------------------------- shared divider
    logic        dv_start;
    logic [63:0] dv_num;
    logic [31:0] dv_den;
    logic        dv_busy, dv_done, dv_dbz;
    logic [63:0] dv_quo;

    divu_seq #(.NW(64)) u_div (
        .clk(clk), .rst_n(rst_n), .start(dv_start),
        .num(dv_num), .den(dv_den),
        .busy(dv_busy), .done(dv_done), .dbz(dv_dbz),
        .quo(dv_quo), .rem()
    );

    // ---------------------------------------------------------- shared log2
    logic        lg_start;
    logic [31:0] lg_u;
    logic        lg_busy, lg_done, lg_err;
    logic [31:0] lg_q16;

    log2_u32 u_log (
        .clk(clk), .rst_n(rst_n), .start(lg_start), .u(lg_u),
        .busy(lg_busy), .done(lg_done), .err(lg_err), .q16(lg_q16)
    );

    // ---------------------------------------------------------- shared pow2
    logic        pw_start;
    logic [31:0] pw_y;
    logic        pw_busy, pw_done, pw_ovf;
    logic [31:0] pw_res;

    pow2_q16 u_pow (
        .clk(clk), .rst_n(rst_n), .start(pw_start), .y(pw_y),
        .busy(pw_busy), .done(pw_done), .ovf(pw_ovf), .res(pw_res)
    );

    // p numerator: lb - la, signed
    logic signed [32:0] lnum;
    logic        [31:0] lnum_abs;
    assign lnum     = $signed({1'b0, lb}) - $signed({1'b0, la});
    assign lnum_abs = lnum[32] ? (~lnum[31:0] + 32'd1) : lnum[31:0];

    // fixed-p mode exponent: y = (p_in * lrr) >>> 24 (Q8.24 * Q16.16)
    logic signed [63:0] yprod;
    assign yprod = $signed(p_in_q) * $signed({1'b0, lrr});

    // gci numerator: Fs * ea (Q16.16 * Q8.24 = Q24.40, exact in 64 bits)
    logic [63:0] gnum;
    assign gnum = fs_q16 * ea;

    logic dv_issued;                // one-shot guard within a divide state

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state       <= ST_IDLE;
            busy        <= 1'b0;
            done        <= 1'b0;
            p_out       <= '0;
            gci         <= '0;
            ratio       <= '0;
            f_divzero   <= 1'b0;
            f_osc       <= 1'b0;
            f_logdomain <= 1'b0;
            f_nonconv   <= 1'b0;
            f_satq      <= 1'b0;
            f_rerr      <= 1'b0;
            a21 <= '0; a32 <= '0; neg21 <= 1'b0; neg32 <= 1'b0;
            la <= '0; lb <= '0; lrr <= '0;
            rp <= '0; ea <= '0;
            fixed_p_q <= 1'b0; p_in_q <= '0;
            dv_start <= 1'b0; dv_num <= '0; dv_den <= '0;
            lg_start <= 1'b0; lg_u <= '0;
            pw_start <= 1'b0; pw_y <= '0;
            dv_issued <= 1'b0;
        end else begin
            done     <= 1'b0;
            dv_start <= 1'b0;
            lg_start <= 1'b0;
            pw_start <= 1'b0;

            case (state)
              ST_IDLE: if (start) begin
                  busy        <= 1'b1;
                  p_out       <= '0;
                  gci         <= '0;
                  ratio       <= '0;
                  f_divzero   <= 1'b0;
                  f_osc       <= 1'b0;
                  f_logdomain <= 1'b0;
                  f_nonconv   <= 1'b0;
                  f_satq      <= 1'b0;
                  f_rerr      <= 1'b0;
                  a21         <= absv(eps21);
                  a32         <= absv(eps32);
                  neg21       <= eps21[31];
                  neg32       <= eps32[31];
                  fixed_p_q   <= fixed_p;
                  p_in_q      <= p_in;
                  state       <= ST_CHECK;
              end

              ST_CHECK: begin
                  if (r_q16 <= 32'h0001_0000) begin
                      f_rerr <= 1'b1;
                      state  <= ST_DONE;
                  end else if (a21 == 32'd0) begin
                      f_divzero <= 1'b1;
                      state     <= ST_DONE;
                  end else if (a32 == 32'd0) begin
                      f_logdomain <= 1'b1;
                      state       <= ST_DONE;
                  end else begin
                      f_osc    <= (neg21 != neg32);
                      lg_u     <= a21;
                      lg_start <= 1'b1;
                      state    <= ST_LOG_A;
                  end
              end

              ST_LOG_A: if (lg_done) begin
                  la       <= lg_q16;
                  lg_u     <= a32;
                  lg_start <= 1'b1;
                  state    <= ST_LOG_B;
              end

              ST_LOG_B: if (lg_done) begin
                  lb       <= lg_q16;
                  lg_u     <= r_q16;
                  lg_start <= 1'b1;
                  state    <= ST_LOG_R;
              end

              ST_LOG_R: if (lg_done) begin
                  lrr       <= lg_q16 - 32'h0010_0000;   // subtract 16.0
                  dv_issued <= 1'b0;
                  state     <= ST_DIV_P;
              end

              // p = sign(lnum) * ((|lnum| << 24) / lrr)      -> Q8.24
              ST_DIV_P: begin
                  if (!dv_issued) begin
                      dv_num    <= {8'd0, lnum_abs, 24'd0};
                      dv_den    <= lrr;
                      dv_start  <= 1'b1;
                      dv_issued <= 1'b1;
                  end else if (dv_done) begin
                      if (dv_quo > 64'h0000_0000_7FFF_FFFF) begin
                          p_out  <= lnum[32] ? 32'h8000_0001 : 32'h7FFF_FFFF;
                          f_satq <= 1'b1;
                      end else
                          p_out <= lnum[32] ? (~dv_quo[31:0] + 32'd1)
                                            : dv_quo[31:0];
                      dv_issued <= 1'b0;
                      state     <= ST_DIV_RATIO;
                  end
              end

              // ratio = (|eps32| << 16) / |eps21|            -> Q16.16
              ST_DIV_RATIO: begin
                  if (!dv_issued) begin
                      dv_num    <= {16'd0, a32, 16'd0};
                      dv_den    <= a21;
                      dv_start  <= 1'b1;
                      dv_issued <= 1'b1;
                  end else if (dv_done) begin
                      if (dv_quo[63:32] != 32'd0) begin
                          ratio  <= 32'hFFFF_FFFF;
                          f_satq <= 1'b1;
                      end else
                          ratio <= dv_quo[31:0];
                      dv_issued <= 1'b0;
                      state     <= fixed_p_q ? ST_MUL_Y : ST_CHECK2;
                  end
              end

              ST_MUL_Y: begin
                  pw_y     <= yprod[55:24];              // >>> 24, Q16.16
                  pw_start <= 1'b1;
                  state    <= ST_POW2;
              end

              ST_POW2: if (pw_done) begin
                  rp <= pw_res;
                  if (pw_ovf) f_satq <= 1'b1;
                  state <= ST_CHECK2;
              end

              ST_CHECK2: begin
                  if (fixed_p_q) begin
                      p_out <= p_in_q;                   // report supplied p
                  end else
                      rp <= ratio;
                  if ((fixed_p_q ? rp : ratio) <= 32'h0001_0000) begin
                      f_nonconv <= 1'b1;
                      gci       <= 32'd0;
                      state     <= ST_DONE;
                  end else begin
                      dv_issued <= 1'b0;
                      if (fnorm != 32'd0)
                          state <= ST_DIV_EA;
                      else begin
                          ea    <= a21;                  // already Q8.24
                          state <= ST_DIV_G;
                      end
                  end
              end

              // ea = (|eps21| << 24) / fnorm               -> Q8.24
              ST_DIV_EA: begin
                  if (!dv_issued) begin
                      dv_num    <= {8'd0, a21, 24'd0};
                      dv_den    <= fnorm;
                      dv_start  <= 1'b1;
                      dv_issued <= 1'b1;
                  end else if (dv_done) begin
                      if (dv_quo[63:32] != 32'd0) begin
                          ea     <= 32'hFFFF_FFFF;
                          f_satq <= 1'b1;
                      end else
                          ea <= dv_quo[31:0];
                      dv_issued <= 1'b0;
                      state     <= ST_DIV_G;
                  end
              end

              // gci = (Fs * ea) / (rp - 1.0)               -> Q8.24
              ST_DIV_G: begin
                  if (!dv_issued) begin
                      dv_num    <= gnum;
                      dv_den    <= rp - 32'h0001_0000;
                      dv_start  <= 1'b1;
                      dv_issued <= 1'b1;
                  end else if (dv_done) begin
                      if (dv_dbz) begin
                          f_divzero <= 1'b1;
                          gci       <= 32'd0;
                      end else if (dv_quo[63:32] != 32'd0) begin
                          gci    <= 32'hFFFF_FFFF;
                          f_satq <= 1'b1;
                      end else
                          gci <= dv_quo[31:0];
                      dv_issued <= 1'b0;
                      state     <= ST_DONE;
                  end
              end

              ST_DONE: begin
                  busy  <= 1'b0;
                  done  <= 1'b1;
                  state <= ST_IDLE;
              end

              default: state <= ST_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
