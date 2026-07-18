// ---------------------------------------------------------------------------
// divu_seq -- sequential unsigned restoring divider, NW-bit / 32-bit.
//
// One quotient bit per cycle (NW cycles + 1 handshake cycle).  Shared by the
// L2 and GCI engines for every fixed-point division in the pipeline.
//
// Divide-by-zero: quo = all-ones, dbz = 1, completes immediately.
// Handshake: pulse start while !busy; done pulses for one cycle.
// ---------------------------------------------------------------------------
`default_nettype none

module divu_seq #(
    parameter int NW = 64            // numerator / quotient width
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              start,
    input  wire [NW-1:0]     num,
    input  wire [31:0]       den,
    output logic             busy,
    output logic             done,   // 1-cycle pulse
    output logic             dbz,
    output logic [NW-1:0]    quo,
    output logic [31:0]      rem
);

    logic [32:0]   r;                // partial remainder (33 bits: compare room)
    logic [NW-1:0] n;                // numerator shift register
    logic [NW-1:0] q;
    logic [31:0]   d;
    logic [$clog2(NW+1)-1:0] cnt;

    logic [32:0] trial;
    assign trial = {r[31:0], n[NW-1]};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0;
            done <= 1'b0;
            dbz  <= 1'b0;
            quo  <= '0;
            rem  <= '0;
            r    <= '0;
            n    <= '0;
            q    <= '0;
            d    <= '0;
            cnt  <= '0;
        end else begin
            done <= 1'b0;
            if (start && !busy) begin
                if (den == 32'd0) begin
                    quo  <= {NW{1'b1}};
                    rem  <= 32'd0;
                    dbz  <= 1'b1;
                    done <= 1'b1;
                end else begin
                    busy <= 1'b1;
                    dbz  <= 1'b0;
                    r    <= '0;
                    n    <= num;
                    q    <= '0;
                    d    <= den;
                    cnt  <= NW[$clog2(NW+1)-1:0];
                end
            end else if (busy) begin
                if (trial >= {1'b0, d}) begin
                    r <= trial - {1'b0, d};
                    q <= {q[NW-2:0], 1'b1};
                end else begin
                    r <= trial;
                    q <= {q[NW-2:0], 1'b0};
                end
                n   <= {n[NW-2:0], 1'b0};
                cnt <= cnt - 1'b1;
                if (cnt == 1) begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    quo  <= (trial >= {1'b0, d}) ? {q[NW-2:0], 1'b1}
                                                 : {q[NW-2:0], 1'b0};
                    rem  <= (trial >= {1'b0, d}) ? trial[31:0] - d
                                                 : trial[31:0];
                end
            end
        end
    end

endmodule

`default_nettype wire
