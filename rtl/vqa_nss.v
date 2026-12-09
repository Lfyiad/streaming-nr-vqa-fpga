// vqa_nss.v -- native-resolution NSS proxy (bufferless, O(1) memory)
//   High-pass residual r(x,y) = 2*y(x) - y(x-1) - y(x+1) (horizontal Laplacian,
//   the numerator of an MSCN-like normalisation).  Frame sums of r^2, r^4 and
//   r(x)*r(x+1) are accumulated; the host forms kurtosis / pair-correlation
//   ratios, so no divider or square root is needed.  Only two pixel registers
//   are required: no line buffer at all.
`timescale 1ns / 1ps
module vqa_nss (
    input  wire         clk,
    input  wire         rst_n,
    input  wire [7:0]   y,
    input  wire         de,
    input  wire         vs,
    output reg  [63:0]  sum_r2,
    output reg  [63:0]  sum_r4,
    output reg  [63:0]  sum_pair,
    output reg  [31:0]  npx,
    output reg          nss_tgl
);
    reg [7:0]  y1, y2;          // y(x-1), y(x-2)
    reg signed [23:0] r_reg;    // registered Laplacian residual for pixel x-2
    reg        vld;
    reg signed [23:0] r_prev;
    reg [10:0] xcnt;
    reg        vs_d;
    reg [63:0] a2s, a4s, aps;

    // combinational r for pixel x-1 from pre-edge taps, then registered
    wire signed [23:0] r_comb = ($signed({1'b0,y1}) * 24'sd2) -
                                $signed({1'b0,y2}) - $signed({1'b0,y});
    wire signed [63:0] r2 = r_reg * r_reg;
    wire signed [63:0] r4 = r2 * r2;
    wire signed [63:0] pp = r_reg * r_prev;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y1<=0; y2<=0; vld<=0; r_prev<=0; xcnt<=0; vs_d<=0; r_reg<=0;
            sum_r2<=0; sum_r4<=0; sum_pair<=0; npx<=0; nss_tgl<=0;
            a2s<=0; a4s<=0; aps<=0;
        end else begin
            nss_tgl <= 0;
            if (de) begin
                y2 <= y1; y1 <= y;
                r_reg <= r_comb;
                vld   <= (xcnt >= 11'd2);
                xcnt  <= (xcnt == 11'd1919) ? 11'd0 : xcnt + 11'd1;
            end else vld <= 1'b0;
            if (vld) begin
                r_prev   <= r_reg;
                a2s <= a2s + r2;
                a4s <= a4s + r4;
                aps <= aps + pp;
                npx <= npx + 32'd1;
            end
            vs_d <= vs;
            if (vs && !vs_d) begin
                sum_r2 <= a2s; sum_r4 <= a4s; sum_pair <= aps;
                nss_tgl <= 1'b1;
                a2s <= 0; a4s <= 0; aps <= 0;
                xcnt <= 0; y1 <= 0; y2 <= 0; r_prev <= 0;
            end else nss_tgl <= 1'b0;
        end
    end
endmodule
