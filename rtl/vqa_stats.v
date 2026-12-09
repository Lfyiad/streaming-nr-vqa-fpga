// vqa_stats.v -- frame-level cheap statistics for the bufferless VQA engine.
// Works on a 4x4 block-averaged luma stream (480x270 for 1080p input):
//   sum_y, sum_y2        : luma mean / variance
//   lap_sum, lap_sum2    : 3x3 Laplacian magnitude mean / variance
//   hist_sq, nsamp       : 64-bin histogram concentration (entropy proxy)
//
// A frame is delimited by the rising edge of `vs`, which must be the TRUE
// video start-of-frame pulse (one clock, inside vertical blanking).  The
// 1080p deployment feeds it from the top-level `sof_blank`; it used to be
// wired to the motion block's toggle (m_tgl), which is not a video sync.
//
// r22 downstream fixes (the cell stream itself is generated upstream):
//   1. y^2 / histogram / Laplacian are each pipelined with their own
//      valid+last tag, so nothing is accumulated against the previous
//      cell's operand (old avg_sq was one cell late);
//   2. the frame-end cell is accumulated like any other cell instead of
//      being re-used as the next frame's first sample, so nsamp is exactly
//      COLS*ROWS and sum_y/sum_y2 cover exactly one frame;
//   3. lap_sum / lap_sum2 are published only after the final cell's
//      Laplacian has landed in the accumulator;
//   4. feat_tgl is a single-clock pulse at publish time.
`timescale 1ns / 1ps

module vqa_stats #(parameter COLS=480, ROWS=270, EXTERNAL_CELLS=0) (
    input wire ext_valid,
    input wire [7:0] ext_y,
    input  wire        clk,
    input  wire        rst_n,
    input  wire [7:0]  y,
    input  wire        de,
    input  wire        vs,
    output reg  [47:0] sum_y,
    output reg  [47:0] sum_y2,
    output reg  [47:0] lap_sum,
    output reg  [47:0] lap_sum2,
    output reg  [47:0] hist_sq,
    output reg  [31:0] nsamp,
    output reg         feat_tgl,
    output wire        cell_v,
    output wire [7:0]  cell_y
);

    // ---------------- 4x4 block averaging ----------------
    // Legacy in-line generator.  Kept bit-identical on purpose: the 1080p
    // deployment no longer uses it (EXTERNAL_CELLS=1 in the top level) and
    // r22 explicitly says not to touch it.
    reg [1:0]  bx, by;
    reg [11:0] row_acc;      // 4 pixels of the current row
    reg [13:0] blk_acc;      // 4 rows
    reg        legacy_valid;
    reg [7:0]  legacy_y;
    wire px_v  = EXTERNAL_CELLS ? ext_valid : legacy_valid;
    wire [7:0] avg = EXTERNAL_CELLS ? ext_y : legacy_y;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bx <= 2'd0; by <= 2'd0; row_acc <= 12'd0; blk_acc <= 14'd0;
            legacy_valid <= 1'b0; legacy_y <= 8'd0;
        end else begin
            legacy_valid <= 1'b0;
            if (de) begin
                row_acc <= row_acc + {4'd0, y};
                bx <= bx + 2'd1;
                if (bx == 2'd3) begin
                    bx <= 2'd0;
                    by <= by + 2'd1;
                    if (by == 2'd3) begin
                        by <= 2'd0;
                        blk_acc <= 14'd0;
                        legacy_y    <= (blk_acc + row_acc + {4'd0, y}) >> 4;
                        legacy_valid <= 1'b1;
                    end else begin
                        blk_acc <= blk_acc + row_acc + {4'd0, y};
                    end
                    row_acc <= 12'd0;
                end
            end
        end
    end

    assign cell_v = px_v;
    assign cell_y = avg;

    // ---------------- sample counters ----------------
    reg  [8:0]  sx;           // 0..COLS-1
    reg  [8:0]  sy;           // 0..ROWS-1
    wire        last_cell = (sx == (COLS-1)) && (sy == (ROWS-1));

    // ---------------- true video frame sync ----------------
    reg  vs_d;
    wire sof = vs & ~vs_d;                 // one clock, inside vblank

    // ---------------- 3-line window (3 x COLS single buffer) ----------------
    reg [7:0] lbuf [0:3*COLS-1];
    reg [1:0] row_ptr;
    wire [10:0] b_new = row_ptr * COLS;
    wire [1:0] p_mid = (row_ptr == 2'd0) ? 2'd2 : ((row_ptr == 2'd1) ? 2'd0 : 2'd1);
    wire [1:0] p_old = (row_ptr == 2'd0) ? 2'd1 : ((row_ptr == 2'd1) ? 2'd2 : 2'd0);
    wire [10:0] b_mid = p_mid * COLS;
    wire [10:0] b_old = p_old * COLS;

    wire [7:0] d_up = lbuf[b_old + sx - 11'd1];
    wire [7:0] d_mi = lbuf[b_mid + sx - 11'd1];
    wire [7:0] d_ml = lbuf[b_mid + sx - 11'd2];
    wire [7:0] d_mr = lbuf[b_mid + sx];
    wire [7:0] d_dn = lbuf[b_new + sx - 11'd1];

    // ---------------- pipeline tags ----------------
    (* keep = "true" *) reg  [7:0] rd_up, rd_mi, rd_ml, rd_mr, rd_dn;
    reg        r_lapv;                  // neighbour window valid for rd_*
    reg  [7:0] avg_d;                   // cell value   (stage 1)
    reg [15:0] sq_d;                    // cell value^2 (stage 1)
    reg        v1, last_d;              // valid / frame-end tag
    reg  [5:0] hbin_d;
    reg [31:0] hist_old;

    reg  [7:0] avg_q;
    reg [15:0] sq_q;
    reg  [5:0] hbin_q;
    reg [31:0] hist_old_q;
    reg        v2, last_q, lapv_r;
    reg [11:0] lapm_r;                  // registered Laplacian magnitude
    reg        pub;                     // publish everything, one clock

    wire [5:0] hbin = avg[7:2];

    reg [10:0] lap_mag;
    integer    hs, vsm;
    always @(*) begin
        hs = 0; vsm = 0; lap_mag = 11'd0;
        if (rd_up != 8'd0 || rd_mi != 8'd0 || rd_ml != 8'd0 || rd_mr != 8'd0 || rd_dn != 8'd0 ||
            r_lapv) begin
            hs  = {2'b0,rd_ml} + {2'b0,rd_mr} - ({1'b0,rd_mi} << 1);
            vsm = {2'b0,rd_up} + {2'b0,rd_dn} - ({1'b0,rd_mi} << 1);
            lap_mag = ((hs < 0 ? -hs : hs) + (vsm < 0 ? -vsm : vsm));
        end
    end

`ifdef SIM
    reg [31:0] cnt_lapv; reg [10:0] max_lap;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin cnt_lapv<=0; max_lap<=0; end
        else if (px_v && (sx >= 9'd2) && (sy >= 9'd2)) begin
            cnt_lapv <= cnt_lapv + 32'd1;
            if (lap_mag > max_lap) max_lap <= lap_mag;
        end
    end
`endif

    // line buffer write
    always @(posedge clk) begin
        if (px_v) lbuf[b_new + sx] <= avg;
    end

    // ---------------- accumulators ----------------
    reg [47:0] acc_y, acc_y2, acc_l, acc_l2, acc_n, acc_h2;
    reg [31:0] hist [0:63];
    reg        pub_seen;                // a frame was published since the last SOF
    integer     i;

    // sample counters / line-buffer rotation / frame-sync edge
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sx <= 9'd0; sy <= 9'd0; row_ptr <= 2'd0; vs_d <= 1'b0;
        end else begin
            vs_d <= vs;
            if (sof) begin
                sx <= 9'd0; sy <= 9'd0; row_ptr <= 2'd0;
            end else if (px_v) begin
                if (sx == (COLS-1)) begin
                    sx <= 9'd0;
                    sy <= (sy == (ROWS-1)) ? 9'd0 : sy + 9'd1;
                    row_ptr <= (row_ptr == 2'd2) ? 2'd0 : row_ptr + 2'd1;
                end else sx <= sx + 9'd1;
            end
        end
    end

    // ---------------- cell pipeline + accumulation + publish ----------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            v1 <= 0; v2 <= 0; last_d <= 0; last_q <= 0; pub <= 0; pub_seen <= 0;
            avg_d <= 0; avg_q <= 0; sq_d <= 0; sq_q <= 0;
            hbin_d <= 0; hbin_q <= 0; hist_old <= 0; hist_old_q <= 0;
            rd_up <= 0; rd_mi <= 0; rd_ml <= 0; rd_mr <= 0; rd_dn <= 0;
            r_lapv <= 0; lapv_r <= 0; lapm_r <= 0;
            acc_y <= 0; acc_y2 <= 0; acc_l <= 0; acc_l2 <= 0; acc_n <= 0; acc_h2 <= 0;
            sum_y <= 0; sum_y2 <= 0; lap_sum <= 0; lap_sum2 <= 0; hist_sq <= 0;
            nsamp <= 0; feat_tgl <= 0;
            for (i = 0; i < 64; i = i + 1) hist[i] <= 32'd0;
        end else if (sof) begin
            // in-flight cells of an interrupted frame are discarded
            v1 <= 0; v2 <= 0; last_d <= 0; last_q <= 0;
            r_lapv <= 0; lapv_r <= 0; pub <= 1'b0; feat_tgl <= 1'b0;
            // full frame already published -> accumulators are zero anyway;
            // short frame -> throw the partial accumulation away
            if (!pub_seen) begin
                acc_y <= 0; acc_y2 <= 0; acc_l <= 0; acc_l2 <= 0; acc_n <= 0; acc_h2 <= 0;
                for (i = 0; i < 64; i = i + 1) hist[i] <= 32'd0;
            end
            pub_seen <= 1'b0;
        end else begin
            // ---- stage 1: capture cell value, square, histogram context,
            //      Laplacian neighbourhood and the frame-end tag
            v1 <= px_v;
            if (px_v) begin
                avg_d    <= avg;
                sq_d     <= avg * avg;
                last_d   <= last_cell;
                hbin_d   <= hbin;
                hist_old <= hist[hbin];
                rd_up <= d_up; rd_mi <= d_mi; rd_ml <= d_ml; rd_mr <= d_mr; rd_dn <= d_dn;
                r_lapv <= (sx >= 9'd2) && (sy >= 9'd2);
            end else r_lapv <= 1'b0;

            // ---- stage 2: every statistic is valid in the same clock
            v2 <= v1;
            if (v1) begin
                avg_q <= avg_d;   sq_q   <= sq_d;      last_q <= last_d;
                hbin_q <= hbin_d; hist_old_q <= hist_old;
                lapv_r <= r_lapv;
                if (r_lapv) lapm_r <= lap_mag;
            end

            // ---- stage 3: accumulate; publish one clock after the last term
            pub <= v2 & last_q;

            if (pub) begin
                // acc_* already hold every term of the frame, last cell included
                sum_y    <= acc_y;
                sum_y2   <= acc_y2;
                lap_sum  <= acc_l;
                lap_sum2 <= acc_l2;
                hist_sq  <= acc_h2;
                nsamp    <= acc_n[31:0];
                acc_y <= 0; acc_y2 <= 0; acc_l <= 0; acc_l2 <= 0; acc_n <= 0; acc_h2 <= 0;
                for (i = 0; i < 64; i = i + 1) hist[i] <= 32'd0;
                feat_tgl <= 1'b1;
                pub_seen <= 1'b1;
            end else if (v2) begin
                acc_y  <= acc_y  + {40'd0, avg_q};
                acc_y2 <= acc_y2 + {32'd0, sq_q};
                acc_n  <= acc_n  + 48'd1;
                // histogram concentration: sum of bin counts squared
                acc_h2 <= acc_h2 + {31'd0, hist_old_q} + {31'd0, hist_old_q} + 48'd1;
                hist[hbin_q] <= hist_old_q + 32'd1;
                if (lapv_r) begin
                    acc_l  <= acc_l  + {36'd0, lapm_r};
                    acc_l2 <= acc_l2 + ({12'd0,lapm_r} * {12'd0,lapm_r});
                end
                feat_tgl <= 1'b0;
            end else begin
                feat_tgl <= 1'b0;
            end
        end
    end

endmodule