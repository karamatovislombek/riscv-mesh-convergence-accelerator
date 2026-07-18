// ---------------------------------------------------------------------------
// mce_dma_rd -- dual-stream read DMA for the L2 engine.
//
// Fetches two equal-length Q16.16 word arrays (A at base_a_w, B at base_b_w,
// word addresses) through a dedicated single-cycle read port on the data
// RAM (dual-port BRAM, port B), so accelerator traffic never arbitrates
// against CPU loads/stores.
//
// Address generation interleaves A/B word reads; a one-stage tag pipeline
// matches the BRAM's registered read data and routes each word into a
// 4-deep FIFO per stream.  Pairs pop in lock-step into the engine's
// valid/ready stream.  Steady state issues one word per cycle -> ~2 cycles
// per element pair.
// ---------------------------------------------------------------------------
`default_nettype none

module mce_dma_rd #(
    parameter int AW = 15                 // RAM word-address width
) (
    input  wire           clk,
    input  wire           rst_n,

    input  wire           start,
    input  wire [23:0]    n_pairs,
    input  wire [AW-1:0]  base_a_w,
    input  wire [AW-1:0]  base_b_w,
    output logic          active,

    // dedicated RAM read port (1-cycle latency)
    output wire           ram_en,
    output wire  [AW-1:0] ram_addr,
    input  wire  [31:0]   ram_rdata,

    // sample-pair stream to the L2 engine
    output wire           pair_valid,
    output wire  [31:0]   pair_a,
    output wire  [31:0]   pair_b,
    input  wire           pair_ready
);

    logic [24:0]   issued;                // 0 .. 2n
    logic [24:0]   total2;                // 2n
    logic [AW-1:0] ba, bb;

    // 1-stage return pipeline (matches BRAM read latency)
    logic ret_valid, ret_tag;

    logic        push_a, push_b, pop;
    logic [31:0] fa_dout, fb_dout;
    logic        fa_empty, fb_empty;
    logic [2:0]  fa_cnt, fb_cnt;

    mce_fifo #(.W(32), .DEPTH_LOG2(2)) u_fa (
        .clk(clk), .rst_n(rst_n),
        .push(push_a), .din(ram_rdata), .pop(pop),
        .dout(fa_dout), .empty(fa_empty), .full(), .count(fa_cnt)
    );
    mce_fifo #(.W(32), .DEPTH_LOG2(2)) u_fb (
        .clk(clk), .rst_n(rst_n),
        .push(push_b), .din(ram_rdata), .pop(pop),
        .dout(fb_dout), .empty(fb_empty), .full(), .count(fb_cnt)
    );

    assign push_a = ret_valid && (ret_tag == 1'b0);
    assign push_b = ret_valid && (ret_tag == 1'b1);

    assign pair_valid = !fa_empty && !fb_empty;
    assign pair_a     = fa_dout;
    assign pair_b     = fb_dout;
    assign pop        = pair_valid && pair_ready;

    // space check includes the word already in flight in the return stage
    wire tag_next = issued[0];
    wire [2:0] a_occ = fa_cnt + {2'd0, ret_valid && (ret_tag == 1'b0)};
    wire [2:0] b_occ = fb_cnt + {2'd0, ret_valid && (ret_tag == 1'b1)};
    wire room = (tag_next == 1'b0) ? (a_occ < 3'd4) : (b_occ < 3'd4);

    wire issue = active && (issued != total2) && room;
    wire [AW-1:0] word_off = issued[AW:1];

    assign ram_en   = issue;
    assign ram_addr = (tag_next == 1'b0) ? (ba + word_off)
                                         : (bb + word_off);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active    <= 1'b0;
            issued    <= '0;
            total2    <= '0;
            ba        <= '0;
            bb        <= '0;
            ret_valid <= 1'b0;
            ret_tag   <= 1'b0;
        end else begin
            ret_valid <= issue;
            ret_tag   <= tag_next;

            if (start && !active) begin
                active <= 1'b1;
                issued <= '0;
                total2 <= {n_pairs, 1'b0};
                ba     <= base_a_w;
                bb     <= base_b_w;
            end else if (active) begin
                if (issue)
                    issued <= issued + 1'b1;
                if (issued == total2 && !ret_valid && fa_empty && fb_empty)
                    active <= 1'b0;
            end
        end
    end

endmodule

`default_nettype wire
