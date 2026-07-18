// ---------------------------------------------------------------------------
// sqrt64_seq -- sequential integer square root of a 64-bit radicand.
//
// Restoring digit-by-digit algorithm, two radicand bits per cycle:
// 32 iterations produce the 32-bit floor(sqrt(x)).
//
// Q-format note: the root of a Q32.32 raw value is a Q16.16 raw value;
// the L2 engine pre-shifts the radicand by 16 to obtain Q8.24 results
// directly (see rtl/accel/l2_engine.sv).
// ---------------------------------------------------------------------------
`default_nettype none

module sqrt64_seq (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         start,
    input  wire [63:0]  x,
    output logic        busy,
    output logic        done,     // 1-cycle pulse
    output logic [31:0] root
);

    logic [63:0] xr;              // radicand shift register
    logic [35:0] r;               // partial remainder
    logic [31:0] q;
    logic [5:0]  cnt;

    logic [35:0] r_shift;
    logic [35:0] trial;
    assign r_shift = {r[33:0], xr[63:62]};
    assign trial   = {q, 2'b01};  // (q << 2) | 1, zero-extended to 36 bits

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0;
            done <= 1'b0;
            root <= '0;
            xr   <= '0;
            r    <= '0;
            q    <= '0;
            cnt  <= '0;
        end else begin
            done <= 1'b0;
            if (start && !busy) begin
                busy <= 1'b1;
                xr   <= x;
                r    <= '0;
                q    <= '0;
                cnt  <= 6'd32;
            end else if (busy) begin
                if (r_shift >= trial) begin
                    r <= r_shift - trial;
                    q <= {q[30:0], 1'b1};
                end else begin
                    r <= r_shift;
                    q <= {q[30:0], 1'b0};
                end
                xr  <= {xr[61:0], 2'b00};
                cnt <= cnt - 1'b1;
                if (cnt == 1) begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    root <= (r_shift >= trial) ? {q[30:0], 1'b1}
                                               : {q[30:0], 1'b0};
                end
            end
        end
    end

endmodule

`default_nettype wire
