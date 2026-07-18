// ---------------------------------------------------------------------------
// pow2_q16 -- fixed-point 2^y for signed Q16.16 y, unsigned Q16.16 result.
//
// Decomposes y = i + f (i integer, f in [0,1)) and evaluates
//     2^f = product over set bits f_j of 2^(2^-j),  j = 1..16
// using the Q2.30 constant table in pow2_lut.svh (generated from the Python
// model by tools/gen_luts.py).  One 32x32 multiply per iteration; the final
// barrel shift applies 2^i.
//
// Saturates to 0xFFFF_FFFF (ovf=1) for i >= 15; underflows to zero for very
// negative y.  Used only by the GCI engine's fixed-p mode, where the result
// r^p is >= 1 and truncation error is < 1e-4 relative (see docs).
// ---------------------------------------------------------------------------
`default_nettype none

module pow2_q16 (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         start,
    input  wire [31:0]  y,        // signed Q16.16
    output logic        busy,
    output logic        done,     // 1-cycle pulse
    output logic        ovf,
    output logic [31:0] res       // unsigned Q16.16
);

    `include "pow2_lut.svh"

    logic signed [15:0] ipart;
    logic [15:0]        f;
    logic [31:0]        acc;      // Q2.30 in [1, 2)
    logic [4:0]         j;        // iteration index 1..16

    logic [63:0] prod;
    assign prod = acc * pow2_lut(j);

    // final shift: res = acc * 2^(ipart - 14)
    logic signed [16:0] sh;
    assign sh = 17'sd14 - {ipart[15], ipart};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy  <= 1'b0;
            done  <= 1'b0;
            ovf   <= 1'b0;
            res   <= '0;
            ipart <= '0;
            f     <= '0;
            acc   <= '0;
            j     <= '0;
        end else begin
            done <= 1'b0;
            if (start && !busy) begin
                busy  <= 1'b1;
                ovf   <= 1'b0;
                ipart <= y[31:16];
                f     <= y[15:0];
                acc   <= 32'h4000_0000;          // 1.0 in Q2.30
                j     <= 5'd1;
            end else if (busy) begin
                if (j <= 5'd16) begin
                    if (f[16 - j])
                        acc <= prod[61:30];      // >> 30, result < 2 fits 32b
                    j <= j + 1'b1;
                end else begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    if (ipart >= 16'sd15) begin
                        res <= 32'hFFFF_FFFF;
                        ovf <= 1'b1;
                    end else if (sh >= 17'sd48) begin
                        res <= 32'd0;
                    end else begin
                        res <= acc >> sh[5:0];
                    end
                end
            end
        end
    end

endmodule

`default_nettype wire
