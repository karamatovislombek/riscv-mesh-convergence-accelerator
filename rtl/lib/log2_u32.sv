// ---------------------------------------------------------------------------
// log2_u32 -- fixed-point log2 of a raw unsigned 32-bit integer.
//
// Result is Q16.16 in [0, 32).  The caller reinterprets the input as a
// Qx.f number by subtracting f << 16 from the result (offsets cancel when
// two same-format logs are differenced, which is how the GCI engine computes
// the observed order p).
//
// Algorithm: iterative binary logarithm (mantissa squaring).  The mantissa
// m in [1,2) is held in Q1.31; each iteration squares it (one 32x32 multiply,
// mapping to a DSP block) and extracts one fraction bit.  16 iterations give
// 16 fraction bits with truncation-only error.
//
// err is asserted (and done pulsed) if the input is zero.
// ---------------------------------------------------------------------------
`default_nettype none

module log2_u32 (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         start,
    input  wire [31:0]  u,
    output logic        busy,
    output logic        done,     // 1-cycle pulse
    output logic        err,      // input was zero
    output logic [31:0] q16       // log2(u) in Q16.16
);

    localparam int FRAC_BITS = 16;

    // priority encoder: index of the most significant set bit
    function automatic [4:0] msb_idx(input [31:0] v);
        integer i;
        begin
            msb_idx = 5'd0;
            for (i = 0; i < 32; i = i + 1)
                if (v[i]) msb_idx = i[4:0];
        end
    endfunction

    logic [31:0] x;               // mantissa Q1.31 in [1, 2)
    logic [15:0] frac;
    logic [4:0]  ipart;
    logic [4:0]  cnt;

    logic [63:0] sq;
    logic [32:0] y;
    assign sq = x * x;            // Q2.62
    assign y  = sq[63:31];        // >> 31 : in [2^31, 2^33)

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy  <= 1'b0;
            done  <= 1'b0;
            err   <= 1'b0;
            q16   <= '0;
            x     <= '0;
            frac  <= '0;
            ipart <= '0;
            cnt   <= '0;
        end else begin
            done <= 1'b0;
            if (start && !busy) begin
                if (u == 32'd0) begin
                    err  <= 1'b1;
                    q16  <= '0;
                    done <= 1'b1;
                end else begin
                    busy  <= 1'b1;
                    err   <= 1'b0;
                    ipart <= msb_idx(u);
                    x     <= u << (5'd31 - msb_idx(u));
                    frac  <= '0;
                    cnt   <= FRAC_BITS[4:0];
                end
            end else if (busy) begin
                if (y[32]) begin
                    x    <= y[32:1];
                    frac <= {frac[14:0], 1'b1};
                end else begin
                    x    <= y[31:0];
                    frac <= {frac[14:0], 1'b0};
                end
                cnt <= cnt - 1'b1;
                if (cnt == 1) begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    q16  <= {11'd0, ipart,
                             y[32] ? {frac[14:0], 1'b1} : {frac[14:0], 1'b0}};
                end
            end
        end
    end

endmodule

`default_nettype wire
