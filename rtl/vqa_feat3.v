// Reverted verified spatial path (horizontal gradient + 8px block + luma-sum diff)
`timescale 1ns / 1ps
module vqa_feat3 (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [7:0]  y,
    input  wire        de,
    input  wire        vs,
    output reg  [15:0] grad_mean,
    output reg  [15:0] blk_mean,
    output reg  [7:0]  diff_max,
    output reg  [15:0] h_lat,
    output reg  [15:0] v_lat,
    output reg  [31:0] de_lat,
    output reg         feat_tgl
);
    reg  [7:0]  y_d;
    reg  [15:0] xcnt, ycnt, hcnt, hmax, vcnt, vmax;
    reg         de_d, vs_d;
    wire        de_fall = de_d & ~de;
    wire        vs_rise = vs & ~vs_d;
    wire [8:0]  gx = (y > y_d) ? (y - y_d) : (y_d - y);
    reg  [31:0] gsum, bsum, dcnt, lsum, lsum_prev, dsum;
    reg  [15:0] g_mean_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y_d<=0; xcnt<=0; ycnt<=0; hcnt<=0; hmax<=0; vcnt<=0; vmax<=0;
            de_d<=0; vs_d<=0; gsum<=0; bsum<=0; dcnt<=0;
            lsum<=0; lsum_prev<=0; dsum<=0;
            grad_mean<=0; blk_mean<=0; diff_max<=0;
            h_lat<=0; v_lat<=0; de_lat<=0; feat_tgl<=0;
        end else begin
            y_d<=y; de_d<=de; vs_d<=vs;
            if (de) begin
                xcnt<=xcnt+16'd1; hcnt<=hcnt+16'd1; dcnt<=dcnt+32'd1;
                gsum<=gsum+{22'd0,gx};
                if (xcnt[2:0]==3'd7) bsum<=bsum+{22'd0,gx};
                lsum<=lsum+{24'd0,y};
            end
            if (de_fall) begin
                if (hcnt>hmax) hmax<=hcnt;
                hcnt<=0; xcnt<=0;
                if (hcnt!=0) begin
                    ycnt<=ycnt+16'd1; vcnt<=vcnt+16'd1;
                    if (ycnt+16'd1>vmax) vmax<=ycnt+16'd1;
                end
            end
            if (vs_rise) begin
                if (hmax*vmax>=32'd1_500_000) begin
                    grad_mean<=gsum>>21; blk_mean<=bsum>>18;
                end else if (hmax*vmax>=32'd700_000) begin
                    grad_mean<=gsum>>20; blk_mean<=bsum>>17;
                end else begin
                    grad_mean<=gsum>>18; blk_mean<=bsum>>15;
                end
                if (lsum>lsum_prev) dsum=lsum-lsum_prev; else dsum=lsum_prev-lsum;
                diff_max <= (dsum>>18>32'd255) ? 8'd255 : dsum[7:0];
                lsum_prev<=lsum; lsum<=0;
                h_lat<=hmax; v_lat<=vmax; de_lat<=dcnt;
                feat_tgl<=~feat_tgl;
                gsum<=0; bsum<=0; dcnt<=0;
                xcnt<=0; ycnt<=0; hcnt<=0; hmax<=0; vcnt<=0; vmax<=0;
            end
        end
    end
endmodule
