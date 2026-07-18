// ---------------------------------------------------------------------------
// l2_engine -- streaming discrete L2 error-norm engine.
//
// Consumes one (a, b) sample pair per cycle (signed Q16.16) and maintains
//     SSD     = sum (a-b)^2      (unsigned 64-bit, Q32.32, saturating)
//     SUMSQ_A = sum a^2          (unsigned 64-bit, Q32.32, saturating)
//
// After N pairs a small FSM computes, on one shared divider and one shared
// square-root unit:
//     L2_ABS = sqrt(SSD / N)              (Q8.24)
//     NORM_A = sqrt(SUMSQ_A / N)          (Q8.24, relative mode only)
//     L2_REL = L2_ABS / NORM_A            (Q8.24, relative mode only)
//
// Q8.24 roots: means below 2^48 are pre-shifted left 16 so the integer
// square root lands directly on the Q8.24 grid.  A mean of 2^48 or more
// implies a true norm >= 256.0, outside the Q8.24 result range: the result
// saturates with F_SATQ set (metrics are scale-invariant; pre-scale the
// field -- see docs/fixed_point.md).  Raw SSD/SUMSQ registers always hold
// the full 64-bit sums for a software fallback.
// ---------------------------------------------------------------------------
`default_nettype none

module l2_engine (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         start,
    input  wire [23:0]  n_elems,
    input  wire         mode_rel,

    // sample-pair stream
    input  wire         s_valid,
    input  wire [31:0]  s_a,
    input  wire [31:0]  s_b,
    output logic        s_ready,

    output logic        busy,
    output logic        done,        // 1-cycle pulse

    output logic [63:0] ssd,
    output logic [63:0] sumsq_a,
    output logic [31:0] l2_abs,      // Q8.24
    output logic [31:0] norm_a,      // Q8.24
    output logic [31:0] l2_rel,      // Q8.24
    output logic        f_ovf,
    output logic        f_divzero,
    output logic        f_satq
);

    typedef enum logic [3:0] {
        ST_IDLE, ST_STREAM,
        ST_DIV_MEAN, ST_SQRT_L2,
        ST_DIV_MEANA, ST_SQRT_NA,
        ST_DIV_REL, ST_DONE
    } state_e;

    state_e state;
    logic [23:0] cnt;
    logic        mode_rel_q;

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

    // ---------------------------------------------------------- shared sqrt
    logic        sq_start;
    logic [63:0] sq_x;
    logic        sq_busy, sq_done;
    logic [31:0] sq_root;

    sqrt64_seq u_sqrt (
        .clk(clk), .rst_n(rst_n), .start(sq_start), .x(sq_x),
        .busy(sq_busy), .done(sq_done), .root(sq_root)
    );

    // ------------------------------------------------- accumulation datapath
    logic signed [33:0] d;
    logic signed [67:0] sq_s;
    logic        [65:0] sq_u;
    logic signed [63:0] sqa_s;
    logic        [63:0] sqa_u;

    assign d     = $signed({{2{s_a[31]}}, s_a}) - $signed({{2{s_b[31]}}, s_b});
    assign sq_s  = d * d;                       // non-negative, <= ~2^66
    assign sq_u  = sq_s[65:0];
    assign sqa_s = $signed(s_a) * $signed(s_a); // <= 2^62
    assign sqa_u = sqa_s[63:0];

    logic [67:0] ssd_next;
    logic [64:0] ssa_next;
    assign ssd_next = {4'd0, ssd} + {2'd0, sq_u};
    assign ssa_next = {1'b0, sumsq_a} + {1'b0, sqa_u};

    assign s_ready = (state == ST_STREAM);

    logic [63:0] mean;                          // latched SSD/N

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= ST_IDLE;
            busy       <= 1'b0;
            done       <= 1'b0;
            cnt        <= '0;
            mode_rel_q <= 1'b0;
            ssd        <= '0;
            sumsq_a    <= '0;
            l2_abs     <= '0;
            norm_a     <= '0;
            l2_rel     <= '0;
            f_ovf      <= 1'b0;
            f_divzero  <= 1'b0;
            f_satq     <= 1'b0;
            dv_start   <= 1'b0;
            dv_num     <= '0;
            dv_den     <= '0;
            sq_start   <= 1'b0;
            sq_x       <= '0;
            mean       <= '0;
        end else begin
            done     <= 1'b0;
            dv_start <= 1'b0;
            sq_start <= 1'b0;

            case (state)
              ST_IDLE: if (start) begin
                  busy      <= 1'b1;
                  ssd       <= '0;
                  sumsq_a   <= '0;
                  l2_abs    <= '0;
                  norm_a    <= '0;
                  l2_rel    <= '0;
                  f_ovf     <= 1'b0;
                  f_divzero <= 1'b0;
                  f_satq    <= 1'b0;
                  cnt       <= '0;
                  mode_rel_q <= mode_rel;
                  if (n_elems == 24'd0) begin
                      f_divzero <= 1'b1;       // empty job is ill-defined
                      done      <= 1'b1;
                      busy      <= 1'b0;
                  end else
                      state <= ST_STREAM;
              end

              ST_STREAM: if (s_valid) begin
                  if (ssd_next[67:64] != 4'd0) begin
                      ssd   <= 64'hFFFF_FFFF_FFFF_FFFF;
                      f_ovf <= 1'b1;
                  end else
                      ssd <= ssd_next[63:0];
                  if (ssa_next[64]) begin
                      sumsq_a <= 64'hFFFF_FFFF_FFFF_FFFF;
                      f_ovf   <= 1'b1;
                  end else
                      sumsq_a <= ssa_next[63:0];
                  cnt <= cnt + 1'b1;
                  if (cnt == n_elems - 1) begin
                      state    <= ST_DIV_MEAN;
                      // note: accumulator updates above land this same edge
                  end
              end

              ST_DIV_MEAN: begin
                  if (!dv_busy && !dv_done && !dv_start) begin
                      dv_num   <= ssd;
                      dv_den   <= {8'd0, n_elems};
                      dv_start <= 1'b1;
                  end
                  if (dv_done) begin
                      mean <= dv_quo;
                      if (dv_quo[63:48] != 16'd0) begin
                          // true root >= 256.0 : outside the Q8.24 range
                          l2_abs <= 32'hFFFF_FFFF;
                          f_satq <= 1'b1;
                          state  <= mode_rel_q ? ST_DIV_MEANA : ST_DONE;
                      end else begin
                          sq_x     <= dv_quo << 16;
                          sq_start <= 1'b1;
                          state    <= ST_SQRT_L2;
                      end
                  end
              end

              ST_SQRT_L2: if (sq_done) begin
                  l2_abs <= sq_root;
                  if (mode_rel_q)
                      state <= ST_DIV_MEANA;
                  else begin
                      state <= ST_DONE;
                  end
              end

              ST_DIV_MEANA: begin
                  if (!dv_busy && !dv_done && !dv_start) begin
                      dv_num   <= sumsq_a;
                      dv_den   <= {8'd0, n_elems};
                      dv_start <= 1'b1;
                  end
                  if (dv_done) begin
                      if (dv_quo[63:48] != 16'd0) begin
                          norm_a <= 32'hFFFF_FFFF;
                          f_satq <= 1'b1;
                          state  <= ST_DIV_REL;
                      end else begin
                          sq_x     <= dv_quo << 16;
                          sq_start <= 1'b1;
                          state    <= ST_SQRT_NA;
                      end
                  end
              end

              ST_SQRT_NA: if (sq_done) begin
                  norm_a <= sq_root;
                  state  <= ST_DIV_REL;
              end

              ST_DIV_REL: begin
                  if (!dv_busy && !dv_done && !dv_start) begin
                      if (norm_a == 32'd0) begin
                          f_divzero <= 1'b1;
                          l2_rel    <= 32'd0;
                          state     <= ST_DONE;
                      end else begin
                          dv_num   <= {8'd0, l2_abs, 24'd0};   // l2_abs << 24
                          dv_den   <= norm_a;
                          dv_start <= 1'b1;
                      end
                  end
                  if (dv_done) begin
                      if (dv_quo[63:32] != 32'd0) begin
                          l2_rel <= 32'hFFFF_FFFF;
                          f_satq <= 1'b1;
                      end else
                          l2_rel <= dv_quo[31:0];
                      state <= ST_DONE;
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
