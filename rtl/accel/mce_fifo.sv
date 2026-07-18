// ---------------------------------------------------------------------------
// mce_fifo -- small synchronous FIFO (show-ahead: dout valid when !empty).
// ---------------------------------------------------------------------------
`default_nettype none

module mce_fifo #(
    parameter int W = 32,
    parameter int DEPTH_LOG2 = 2
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          push,
    input  wire [W-1:0]  din,
    input  wire          pop,
    output wire [W-1:0]  dout,
    output wire          empty,
    output wire          full,
    output logic [DEPTH_LOG2:0] count
);

    localparam int DEPTH = 1 << DEPTH_LOG2;

    logic [W-1:0] mem [0:DEPTH-1];
    logic [DEPTH_LOG2-1:0] rp, wp;

    assign empty = (count == 0);
    assign full  = (count == DEPTH[DEPTH_LOG2:0]);
    assign dout  = mem[rp];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rp <= '0; wp <= '0; count <= '0;
        end else begin
            if (push && !full) begin
                mem[wp] <= din;
                wp <= wp + 1'b1;
            end
            if (pop && !empty)
                rp <= rp + 1'b1;
            case ({push && !full, pop && !empty})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: ;
            endcase
        end
    end

endmodule

`default_nettype wire
