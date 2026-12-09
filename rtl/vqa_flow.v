// vqa_flow.v -- projection-based global motion estimator (flow approximation)
//   Builds a 64-column sum profile of the 64x36 thumbnail, compares the current
//   profile with the previous frame's profile over shifts -4..+4, and outputs
//   the best horizontal shift dx (signed, *16) plus its matching cost.
//   Storage: two 64x16 profile banks (256 B) -> O(1), no frame buffer.
`timescale 1ns / 1ps
module vqa_flow (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [7:0]  y,
    input  wire        de,
    input  wire        vs,
    output reg  signed [15:0] flow_dx,
    output reg  [15:0] flow_cost,
    output reg         flow_tgl
);
    // ---------------- 64x36 thumbnail (30x30 box, sum>>10) ----------------
    reg [31:0] accbuf [0:63];
    reg [5:0]  bx, by, xmod;
    reg [4:0]  line_in_block;
    reg        de_d, vs_d;
    wire       de_rise  = ~de_d & de;
    wire       last_line = (line_in_block == 5'd29);
    wire       last_pix  = (xmod == 6'd29) && ~de_rise;
    wire [7:0]  tcell    = accbuf[bx][17:10];
    wire        cell_end = de && last_pix && last_line;

    integer ii;
    initial for (ii = 0; ii < 64; ii = ii + 1) accbuf[ii] = 32'd0;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bx<=0; by<=0; xmod<=0; line_in_block<=0; de_d<=0; vs_d<=0;
        end else begin
            de_d<=de; vs_d<=vs;
            if (de_rise) begin xmod<=0; bx<=0; end
            if (de) begin
                xmod <= last_pix ? 6'd0 : xmod + 6'd1;
                if (!(last_pix && last_line))
                    accbuf[bx] <= accbuf[bx] + {24'd0, y};
                if (last_pix) begin
                    if (last_line) accbuf[bx] <= 32'd0;
                    if (bx == 6'd63) begin
                        bx <= 0; xmod <= 0;
                        if (last_line) begin
                            line_in_block <= 0;
                            by <= (by == 6'd35) ? 6'd0 : by + 6'd1;
                        end else line_in_block <= line_in_block + 5'd1;
                    end else bx <= bx + 6'd1;
                end
            end
        end
    end

    reg        st;
    reg signed [3:0] s;
    reg [6:0]  k;
    reg [31:0] cost, best;
    reg signed [3:0] best_s;
    localparam IDLE=1'b0, RUN=1'b1;
    reg flow_done;
    // ---------------- column profiles ----------------
    reg [15:0] prof_cur [0:63];
    reg [15:0] prof_prev[0:63];
    reg [5:0]  pw;                       // profile write pointer
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pw <= 0;
            for (ii = 0; ii < 64; ii = ii + 1) begin
                prof_cur[ii] <= 0; prof_prev[ii] <= 0;
            end
        end else begin
            if (cell_end && !(st == RUN)) begin
                prof_cur[pw] <= prof_cur[pw] + {8'd0, tcell};
                pw <= (pw == 6'd63) ? 6'd0 : pw + 6'd1;
            end
            if (flow_done) begin
                for (ii = 0; ii < 64; ii = ii + 1) begin
                    prof_prev[ii] <= prof_cur[ii];
                    prof_cur[ii]  <= 16'd0;
                end
                pw <= 0;
            end
        end
    end

    // ---------------- argmin over shifts ----------------

    wire signed [7:0] idx = $signed({1'b0,k[5:0]}) + s;
    wire        inr = (idx >= 0) && (idx < 64);
    wire [15:0] pcur = prof_cur[k[5:0]];
    wire [15:0] pprv = inr ? prof_prev[idx[5:0]] : 16'd0;
    wire [15:0] ad   = (pcur > pprv) ? (pcur - pprv) : (pprv - pcur);
    wire [31:0] adc  = inr ? {16'd0, ad} : 32'd4096;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st<=IDLE; s<=-4; k<=0; cost<=0; best<=32'hFFFF; best_s<=0;
            flow_dx<=0; flow_cost<=0; flow_tgl<=0;
        end else begin
            flow_tgl <= 1'b0; flow_done <= 1'b0;
            if (vs && !vs_d) begin
                st<=RUN; s<=-4; k<=0; cost<=0; best<=32'hFFFF; best_s<=0;
            end else if (st==RUN) begin
                if (inr) cost <= cost + {16'd0, ad};
                else     cost <= cost + 32'd4096;
                if (k==7'd63) begin
                    if (cost < best) begin best<=cost; best_s<=s; end
                    k<=0; cost<=0;
                    if (s==4) begin
                        flow_dx   <= {{12{best_s[3]}}, best_s[3:0]};
                        flow_cost <= best[15:0];
                        flow_tgl  <= 1'b1;
                        st<=IDLE;
                        flow_done <= 1'b1;
                    end else s<=s+4'sd1;
                end else k<=k+7'd1;
            end
        end
    end
endmodule
