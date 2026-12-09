// =============================================================================
// vqa_hdmi_loop_top.v — HDMI A->B loop-through + V2 streaming features + UART
//
//   HDMI RX (A) -> TMDS TX (B)                      : pass-through
//                -> RGB->Y -> vqa_feat3 (grad / block / diff / h / v)
//                -> UART (1 Mbps, 32-byte frame)
//
//   UART frame:
//     A5 5A grad_hi grad_lo blk_hi blk_lo diff h_hi h_lo v_hi v_lo chk
//
//   The frame-level std and the 3-feature score are computed host-side first
//   (results/model_3feat.json); they move into RTL once validated.
//
//   LEDs: [0]=~rx_rst  [1]=DE  [2]=VS  [3]=HPD
// =============================================================================
`timescale 1ns / 1ps

module vqa_hdmi_loop_top #(
    parameter USE_MSCN_SCORE = 1
) (
    input  wire       sys_clk,
    input  wire       sys_rst_n,
    // HDMI IN (A)
    input  wire       hdmi_ddc_scl_io,
    inout  wire       hdmi_ddc_sda_io,
    output wire       hdmi_in_hpd,
    output wire [0:0] hdmi_in_oen,
    input  wire       clk_hdmi_in_n,
    input  wire       clk_hdmi_in_p,
    input  wire [2:0] data_hdmi_in_n,
    input  wire [2:0] data_hdmi_in_p,
    // HDMI OUT (B)
    output wire [0:0] hdmi_out_oen,
    output wire       clk_hdmi_out_n,
    output wire       clk_hdmi_out_p,
    output wire [2:0] data_hdmi_out_n,
    output wire [2:0] data_hdmi_out_p,
    // status
    output wire [3:0] led,
    output wire       uart_txd
);

    wire        clk_10m;
    wire        clk_200m;
    wire        rx_rst;
    wire        pixel_clk;
    wire        pixel_clk_5x;
    wire        video_hs;
    wire        video_vs;
    wire        video_de;
    wire        hdmi_in_oen_w;
    wire        hdmi_out_oen_w;
    wire [23:0] video_rgb;

    mmcm u_mmcm (
        .clk_out1 (clk_10m),
        .clk_out2 (clk_200m),
        .locked   (),
        .clk_in1  (sys_clk)
    );

    i2c_edid u_i2c_edid (
        .clk (clk_10m),
        .rst (~sys_rst_n),
        .scl (hdmi_ddc_scl_io),
        .sda (hdmi_ddc_sda_io)
    );

`ifdef VQA_720P
    localparam integer ACTIVE_W=1280, ACTIVE_H=720, MODE720=1;
`else
    localparam integer ACTIVE_W=1920, ACTIVE_H=1080, MODE720=0;
`endif
    localparam integer COLS=ACTIVE_W/4, ROWS=ACTIVE_H/4;

    // ------------------------------------------------------------------
    // Bring-up probe: recovered pixel clock measured against the 10 MHz
    // reference over 5000 cycles (0.5 ms).  720p60 reads 37,125.
    // Reported on q10 (W10 = 0, so the score is untouched).
    // ------------------------------------------------------------------
    reg  [15:0] pix_probe_free;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) pix_probe_free <= 16'd0;
        else pix_probe_free <= pix_probe_free + 16'd1;
    end
    reg  [15:0] pix_probe_s1, pix_probe_s2, pix_probe_prev, pix_probe_val;
    reg  [12:0] pix_probe_win;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            pix_probe_s1 <= 0; pix_probe_s2 <= 0; pix_probe_prev <= 0;
            pix_probe_val <= 0; pix_probe_win <= 0;
        end else begin
            pix_probe_s1 <= pix_probe_free;
            pix_probe_s2 <= pix_probe_s1;
            if (pix_probe_win == 13'd4999) begin
                pix_probe_win  <= 13'd0;
                pix_probe_val  <= pix_probe_s2 - pix_probe_prev;
                pix_probe_prev <= pix_probe_s2;
            end else begin
                pix_probe_win <= pix_probe_win + 13'd1;
            end
        end
    end

    // ------------------------------------------------------------------
    // Bring-up probes for the TMDS data-lane alignment (diagnostic only).
    // Sticky flags and edge counts are accumulated in the pixel domain and
    // sampled into the telemetry clock domain; they are reported on q0..q5
    // instead of the quality features, so this build never produces a score.
    // ------------------------------------------------------------------
    wire [7:0]  rx_dbg_vld, rx_dbg_rdy, rx_dbg_err;
    wire [15:0] rx_dbg_eye;

    reg [2:0]  dbg_ever_vld, dbg_ever_rdy, dbg_ever_err;
    reg [10:0] dbg_err_cnt;
    reg [7:0]  dbg_err_q;
    reg [15:0] dbg_eye_l;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            dbg_ever_vld <= 3'd0; dbg_ever_rdy <= 3'd0; dbg_ever_err <= 3'd0;
            dbg_err_cnt  <= 11'd0; dbg_err_q <= 8'd0; dbg_eye_l <= 16'd0;
        end else begin
            dbg_ever_vld <= dbg_ever_vld | rx_dbg_vld[2:0];
            dbg_ever_rdy <= dbg_ever_rdy | rx_dbg_rdy[2:0];
            dbg_ever_err <= dbg_ever_err | rx_dbg_err[2:0];
            dbg_err_q    <= rx_dbg_err[7:0];
            if (rx_dbg_err[1] && !dbg_err_q[1] && dbg_err_cnt != 11'h7FF)
                dbg_err_cnt <= dbg_err_cnt + 11'd1;
            if (rx_dbg_vld[2:0] != 3'd0) dbg_eye_l <= rx_dbg_eye;
        end
    end

    reg [15:0] dbg_q0, dbg_q1, dbg_q2, dbg_q3, dbg_q4;
    reg [1:0]  dbg_s1, dbg_s2;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            dbg_s1 <= 2'd0; dbg_s2 <= 2'd0;
            dbg_q0 <= 0; dbg_q1 <= 0; dbg_q2 <= 0; dbg_q3 <= 0; dbg_q4 <= 0;
        end else begin
            dbg_s1 <= {rx_dbg_vld[0], rx_dbg_vld[1]};
            dbg_s2 <= dbg_s1;
            dbg_q0 <= {13'd0, dbg_ever_vld};
            dbg_q1 <= {13'd0, dbg_ever_rdy};
            dbg_q2 <= {13'd0, dbg_ever_err};
            dbg_q3 <= {5'd0, dbg_err_cnt};
            dbg_q4 <= dbg_eye_l;
        end
    end

    hdmi_rx u_hdmi_rx (
        .clk_10m     (clk_10m),
        .clk_200m    (clk_200m),
        .tmdsclk_p   (clk_hdmi_in_p),
        .tmdsclk_n   (clk_hdmi_in_n),
        .blue_p      (data_hdmi_in_p[0]),
        .green_p     (data_hdmi_in_p[1]),
        .red_p       (data_hdmi_in_p[2]),
        .blue_n      (data_hdmi_in_n[0]),
        .green_n     (data_hdmi_in_n[1]),
        .red_n       (data_hdmi_in_n[2]),
        .rst_n       (sys_rst_n),
        .reset       (rx_rst),
        .pclk        (pixel_clk),
        .pclkx5      (pixel_clk_5x),
        .hsync       (video_hs),
        .vsync       (video_vs),
        .de          (video_de),
        .rgb_data    (video_rgb),
        .hdmi_in_en  (hdmi_in_oen_w),
        .hdmi_in_hpd (hdmi_in_hpd),
        .dbg_lane_vld (rx_dbg_vld),
        .dbg_lane_rdy (rx_dbg_rdy),
        .dbg_lane_err (rx_dbg_err),
        .dbg_eyesize  (rx_dbg_eye)
    );

    dvi_transmitter_top u_rgb2dvi (
        .pclk        (pixel_clk),
        .pclk_x5     (pixel_clk_5x),
        .reset_n     (~rx_rst),
        .video_din   (video_rgb),
        .video_hsync (video_hs),
        .video_vsync (video_vs),
        .video_de    (video_de),
        .tmds_clk_p  (clk_hdmi_out_p),
        .tmds_clk_n  (clk_hdmi_out_n),
        .tmds_data_p (data_hdmi_out_p),
        .tmds_data_n (data_hdmi_out_n),
        .tmds_oen    (hdmi_out_oen_w)
    );

    assign hdmi_in_oen  = hdmi_in_oen_w;
    assign hdmi_out_oen = hdmi_out_oen_w;

    // ------------------------------------------------------------------
    // RGB -> Y and streaming features (pclk domain)
    // ------------------------------------------------------------------
    wire [7:0]  r8 = video_rgb[23:16];
    wire [7:0]  g8 = video_rgb[15:8];
    wire [7:0]  b8 = video_rgb[7:0];
    wire [15:0] y16 = 16'd77 * r8 + 16'd150 * g8 + 16'd29 * b8;
    wire [7:0]  y8  = y16[15:8];

    wire [15:0] f_grad, f_blk, f_h, f_v, f_de;
    wire [7:0]  f_diff;
    wire        f_tgl;

    vqa_feat3 u_feat3 (
        .clk       (pixel_clk),
        .rst_n     (sys_rst_n),
        .y         (y8),
        .de        (video_de),
        .vs        (video_vs),
        .grad_mean (f_grad),
        .blk_mean  (f_blk),
        .diff_max  (f_diff),
        .h_lat     (f_h),
        .v_lat     (f_v),
        .de_lat    (f_de),
        .feat_tgl  (f_tgl)
    );

    wire [7:0] m_motion;
    wire       m_tgl;
    vqa_motion u_motion (
        .clk (pixel_clk), .rst_n (sys_rst_n), .y (y8),
        .de (video_de), .vs (video_vs),
        .motion (m_motion), .mot_tgl (m_tgl));

    wire [47:0] st_sy, st_sy2, st_lap, st_hsq;
    wire [31:0] st_n;
    wire        st_tgl;
    reg [7:0] y8_d;
    reg       de_d;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin y8_d <= 0; de_d <= 0; end
        else begin y8_d <= y8; de_d <= video_de; end
    end

    // ------------------------------------------------------------------
    // True video frame sync, in the y8_d / de_d clock domain.
    // The HDMI RX VS polarity is not guaranteed, so BOTH edges are taken,
    // but only when they land inside blanking (DE low), exactly the way
    // vqa_frame_sync does it.  The pulse is one clock wide, is aligned with
    // de_d / y8_d, and can never coincide with an active pixel (the
    // testbench asserts that).
    //   u_stats.vs used to be m_tgl -- the motion block's toggle, which is
    //   not a video frame sync at all.
    // ------------------------------------------------------------------
    reg vs_d;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) vs_d <= 0; else vs_d <= video_vs;
    end
    wire vs_edge   = video_vs ^ vs_d;
    wire vs_pulse  = video_vs & ~vs_d;      // legacy single-edge strobe
    wire sof_blank = vs_edge & ~video_de & ~de_d;

    wire        st_cell_v;
    wire [7:0]  st_cell_y;

    wire [7:0] cell_y_input;
    wire cell_valid_input;
    // 1080p now also takes the external-cell path.  The in-line "legacy"
    // generator inside vqa_stats averages 16 CONSECUTIVE PIXELS (its by
    // counter walks pixels, not lines), which is not a 4x4 block average.
    vqa_stats #(.COLS(COLS), .ROWS(ROWS), .EXTERNAL_CELLS(1)) u_stats (
        .ext_valid(cell_valid_input), .ext_y(cell_y_input),
        .clk (pixel_clk), .rst_n (sys_rst_n), .y (y8_d),
        .de (de_d), .vs (sof_blank),
        .sum_y (st_sy), .sum_y2 (st_sy2), .lap_sum (st_lap),
        .lap_sum2 (), .hist_sq (st_hsq), .nsamp (st_n), .feat_tgl (st_tgl),
        .cell_v (st_cell_v), .cell_y (st_cell_y));

    // ------------------------------------------------------------------
    // 4x4 cell generator, COLS x ROWS cells:
    //   row_sum : 4-pixel horizontal partial sum of the current group
    //   csum[]  : one 12-bit accumulator per CELL COLUMN, summed across the
    //             four lines of the block row; the cell is emitted when the
    //             fourth line of the block row completes it.
    //   A line is delimited by 4*COLS valid pixels rather than by DE
    //   falling, so idle beats inserted between active pixels leave every
    //   cell in the same place.
    // ------------------------------------------------------------------
    vqa_cell4x4 #(.COLS(COLS)) u_cell4x4 (
        .clk    (pixel_clk),
        .rst_n  (sys_rst_n),
        .sof    (sof_blank),
        .de     (de_d),
        .y      (y8_d),
        .cell_y (cell_y_input),
        .cell_v (cell_valid_input));

    // ------------------------------------------------------------------
    // frame_start / frame_last generation (see vqa_frame_sync below).
    // The VS polarity is unknown, so a VS transition seen during blanking
    // only ARMS sof_pending; the next active pixel consumes it and becomes
    // picture coordinate (0,0).  frame_last is the last active pixel of the
    // same coordinate system.
    // ------------------------------------------------------------------
    wire frame_start, frame_last;
    wire [10:0] fpx, fpy;
    vqa_frame_sync #(.ACTIVE_W(ACTIVE_W), .ACTIVE_H(ACTIVE_H)) u_frame_sync (
        .clk (pixel_clk), .rst_n (sys_rst_n),
        .de (video_de), .vs (video_vs),
        .frame_start (frame_start), .frame_last (frame_last),
        .px (fpx), .py (fpy));

    // ------------------------------------------------------------------
    // Native-resolution MSCN + kurtosis.
    //
    // Replaces the 4x4-cell mscn_core AND the top-level |m| / m^2 window
    // accumulator: mscn_native runs the full 7x7 MSCN on the native
    // 1280x720 luma and delivers the per-frame moments (S2, S4, K), and
    // mscn_kurt turns them into q8 (kappa, Q8) and q9 (E[m^2], Q8).
    // ------------------------------------------------------------------
    // number of 4x4-subsampled samples in one complete picture
    localparam integer K_ROWS = (ACTIVE_H-4)/4;      // 179 @ 1280x720
    localparam integer K_COLS = (ACTIVE_W-6)/4;      // 318 @ 1280x720
    localparam integer K_FULL = K_ROWS*K_COLS;       // 56,922 @ 1280x720

    // ------------------------------------------------------------------
    // MSCN hardware removed.  The deployed design is the EIGHT-statistic
    // head: the native-resolution MSCN kurtosis branch was implemented and
    // verified against the float reference (Pearson 0.997) but measured to
    // be net-negative on accuracy for a large resource cost, so it is not
    // instantiated.  The commit handshake still expects one k-side result
    // per frame, so a stub delivers (q8,q9) = 0 together with the full
    // picture sample count, keeping the same per-frame latency the divider
    // used to introduce.
    // ------------------------------------------------------------------
    // ---- frame sequence number shared by both handshake sides ----------
    reg  [7:0] fseq;
    reg        st_p3;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) fseq <= 8'd0;
        else if (st_p3) fseq <= fseq + 8'd1;
    end

    // eof arrives ~12 clocks after the last active pixel, i.e. after st_p3
    // has already advanced fseq, exactly as the removed kurtosis path did.
    reg [11:0] eof_dly;
    reg        kd_vld;
    reg [7:0]  kd_fid;
    reg [9:0]  kt_dly;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            eof_dly <= 12'd0; kd_vld <= 1'b0; kd_fid <= 8'd0; kt_dly <= 10'd0;
        end else begin
            eof_dly <= {eof_dly[10:0], frame_last};
            kd_vld  <= 1'b0;
            if (eof_dly[11]) begin
                kd_fid <= fseq;
                kd_vld <= 1'b1;
            end
            if (kd_vld) kt_dly <= 10'd700;
            else if (kt_dly != 10'd0) kt_dly <= kt_dly - 10'd1;
        end
    end

    // Reproduce the frame-completeness gate the MSCN path used to provide:
    // count the active pixels of each frame and only report a full-picture K
    // when the frame really was complete.  Without this the stub accepted
    // every frame, including the short warm-up frames the old gate rejected.
    reg [21:0] fpx_cnt;
    reg [21:0] fpx_lat;
    wire [21:0] FPA = ACTIVE_W*ACTIVE_H;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            fpx_cnt <= 22'd0; fpx_lat <= 22'd0;
        end else begin
            if (frame_start) fpx_cnt <= video_de ? 22'd1 : 22'd0;
            else if (video_de) fpx_cnt <= fpx_cnt + 22'd1;
            if (eof_dly[11]) fpx_lat <= fpx_cnt;
        end
    end
    wire [47:0] kd_s2 = 48'd0;
    wire [16:0] kd_k  = (fpx_lat == FPA) ? K_FULL[16:0] : 17'd0;
    wire        kt_vld = (kt_dly == 10'd1);
    wire [15:0] kt_q8  = 16'd0;
    wire [15:0] kt_q9  = 16'd0;

    // ---- frame handshake: the commit instance lives next to vqa_clip, see
    // below, so that every feature wire it samples is already declared.

    // ------------------------------------------------------------------
    // (the |m| / m^2 window accumulator that used to live here is gone: the
    //  moments now come straight out of mscn_native, and q8/q9 out of
    //  mscn_kurt, so there is no cell-window / core-latency bookkeeping.)
    // ------------------------------------------------------------------

    // ---- end-to-end clip scoring (pixel_clk domain) -------------------
    // the feat_tgl -> st_pulse -> st_p1..st_p3 chain is declared here because
    // the variance pipeline below already uses it
    reg st_t1, st_t2;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin st_t1 <= 0; st_t2 <= 0; end
        else begin st_t1 <= st_tgl; st_t2 <= st_t1; end
    end
    // feat_tgl is now a ONE-CLOCK pulse at publish time, so a plain
    // rising-edge detect is correct for both modes.  The old XOR form
    // also fired on the trailing edge, i.e. a second st_pulse per frame.
    wire st_pulse = st_t1 & ~st_t2;
    reg  st_p1, st_p2;

    wire [63:0] fm_mul = st_sy  * 64'd2072;
    wire [15:0] f_mean = fm_mul[63:20] > 65535 ? 16'd65535 : fm_mul[35:20];
    reg [63:0] r_sy2;
    reg [15:0] r_mean_l;
    reg [31:0] r_m2;
    reg [15:0] f_var_r;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin r_sy2<=0; r_mean_l<=0; r_m2<=0; f_var_r<=0; end
        else begin
            if (st_pulse) begin
                r_sy2    <= MODE720 ? ((st_sy2 * 9) >> 3) : {16'd0, st_sy2[47:1]};   // ~ /2  (Q16 of mean y^2)
                r_mean_l <= MODE720 ? ((st_sy * 9) >> 11) : st_sy[47:9];             // ~ /512 (Q8 of mean y)
            end
            if (st_p1) r_m2 <= r_mean_l * r_mean_l;
            if (st_p2) begin
                if (r_sy2 > r_m2) f_var_r <= ((r_sy2 - r_m2) >> 16) > 65535 ? 16'd65535 :
                                             (r_sy2 - r_m2) >> 16;
                else f_var_r <= 16'd0;
            end
        end
    end
    wire [15:0] f_mean_x = r_mean_l;
    wire [15:0] f_var = f_var_r;

    wire [63:0] fl_mul = st_lap * (MODE720 ? 64'd4662 : 64'd2072);
    wire [15:0] f_lap = (fl_mul >> 24) > 65535 ? 16'd65535 : fl_mul[39:24];
    wire [15:0] f_hsq = MODE720 ? ((st_hsq * 81) >> 24) : st_hsq[35:20];
    wire f_marker = (f_mean > 16'd56320) && (f_var < 16'd200);

    reg [15:0] r_mean, r_var, r_lap, r_hsq;
    reg        r_marker;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin r_mean<=0; r_var<=0; r_lap<=0; r_hsq<=0; r_marker<=0; end
        else if (st_pulse) begin
            r_mean <= f_mean; r_var <= f_var; r_lap <= f_lap; r_hsq <= f_hsq;
            r_marker <= f_marker;
        end
    end

    reg [15:0] vs_cnt;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) vs_cnt <= 0; else if (vs_pulse) vs_cnt <= vs_cnt + 16'd1;
    end

    // ------------------------------------------------------------------
    // per-frame red coverage: >72% red pixels counts as a red marker frame.
    //
    // r23 fix: the coverage window and the latch are anchored to the PICTURE
    // COORDINATE system of this frame, not to vs_pulse:
    //   * the counter is cleared by frame_start (the first active pixel of
    //     the frame, same coordinates as frame_last / fpx / fpy), so it
    //     covers exactly the frame these features belong to;
    //   * the decision is latched on frame_last and includes the final pixel
    //     (red_px_inc), because the counter still holds the value from
    //     *before* that pixel;
    //   * there is no further register stage: frame_last precedes
    //     feat_tgl -> st_pulse -> st_p3 by ~10 clocks, so red_frame_last is
    //     already stable and this-frame-correct when vqa_frame_commit samples
    //     p_skip at st_p3, i.e. p_skip and p_fid now describe the SAME frame.
    //
    // Before this fix red_frame was latched at vs_pulse (the blanking edge
    // that FOLLOWS the frame) and re-registered again on st_p3, while the
    // commit sampled the pre-update register: the skip decision applied to a
    // frame two positions earlier, so the FIRST red frame of every marker was
    // accepted and its f_hsq (all cells in one bin) became the clip maximum
    // (q7 == 16018 = 129600^2 >> 20) and its f_mean (19237 = 76*129600/512)
    // became q1's floor.
    // ------------------------------------------------------------------
    wire red_pix = (r8 > 8'd240) && (g8 < 8'd24) && (b8 < 8'd24);
    reg [21:0] red_px;
    reg        red_frame_last;
    // count including the pixel presented on this clock (the last one)
    wire [21:0] red_px_inc = red_px + ((video_de && red_pix) ? 22'd1 : 22'd0);
    localparam integer RED_THR = (ACTIVE_W*ACTIVE_H*72)/100;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin red_px <= 22'd0; red_frame_last <= 1'b0; end
        else begin
            if (frame_start)              red_px <= ((video_de && red_pix) ? 22'd1 : 22'd0);
            else if (video_de && red_pix) red_px <= red_px + 22'd1;
            if (frame_last)               red_frame_last <= (red_px_inc > RED_THR);
        end
    end
    reg [3:0] red_cnt;
    reg [3:0] nonred_cnt;
    reg       red_armed;
    reg       marker_evt;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            red_cnt <= 0; nonred_cnt <= 0; red_armed <= 1; marker_evt <= 0;
        end else begin
            marker_evt <= 1'b0;
            if (vs_pulse) begin
                // red_frame_last was latched at frame_last of the frame that
                // just ended, so each vs_pulse consumes exactly one frame's
                // decision (same value the clip's p_skip saw for that frame).
                if (red_frame_last) begin
                    nonred_cnt <= 0;
                    if (red_armed) begin
                        if (red_cnt == 4'd4) begin
                            marker_evt <= 1'b1;
                            red_armed  <= 1'b0;
                            red_cnt    <= 0;
                        end else red_cnt <= red_cnt + 4'd1;
                    end
                end else begin
                    red_cnt <= 0;
                    if (!red_armed) begin
                        if (nonred_cnt == 4'd7) begin
                            red_armed  <= 1'b1;
                            nonred_cnt <= 0;
                        end else nonred_cnt <= nonred_cnt + 4'd1;
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // st_p1..st_p3 turn the vqa_stats feat_tgl into a one-clock "regular
    // features valid" pulse.  st_p3 is the P-SIDE REQUEST into
    // vqa_frame_commit; it is deliberately NOT the vqa_clip frame_tick any
    // more, because the features were registered on that same edge and the
    // clip used to sample the previous frame's values.  The clip is ticked
    // by the commit handshake once the matching mscn_kurt result is in.
    // ------------------------------------------------------------------
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin st_p1<=0; st_p2<=0; end
        else begin
            st_p1 <= st_pulse;
            st_p2 <= st_p1;
            st_p3 <= st_p2;
        end
    end
    // Skip decision for this frame, sampled by the commit at st_p3 together
    // with p_fid.  red_frame_last is latched at frame_last, ~7 clocks before
    // st_pulse and ~10 before st_p3, so it is already this frame's decision:
    // no per-frame register may be inserted between the latch and the commit
    // (that extra stage was the old red_frame_q off-by-one/two bug).
    wire p_skip_w = (f_mean_x > 16'd56320) || red_frame_last;

    // ---- frame handshake: regular features (p) XOR kurtosis (k) ---------
    // Placed here, after every feature wire it samples has been declared.
    wire        commit_tick;
    wire [15:0] cf_mean, cf_var, cf_lap, cf_hsq, cf_mquad, cf_q8, cf_q9;
    wire        cf_skip;
    wire [7:0]  cf_tick_id, cf_drop_cnt;
    vqa_frame_commit #(.K_EXPECT(K_FULL)) u_commit (
        .clk (pixel_clk), .rst_n (sys_rst_n),
        .p_vld (st_p3),
        .p_mean (f_mean_x), .p_var (f_var_r), .p_lap (f_lap), .p_hsq (f_hsq),
        .p_skip (p_skip_w), .p_fid (fseq + 8'd1),
        .k_vld (kt_vld), .k_q8 (kt_q8), .k_q9 (kt_q9),
        .k_s2 (kd_s2), .k_cnt (kd_k), .k_fid (kd_fid),
        .frame_tick (commit_tick),
        .f_mean (cf_mean), .f_var (cf_var), .f_lap (cf_lap), .f_hsq (cf_hsq),
        .f_mquad (cf_mquad), .f_q8 (cf_q8), .f_q9 (cf_q9),
        .f_skip (cf_skip), .tick_id (cf_tick_id), .drop_cnt (cf_drop_cnt));

    wire        clip_vld;
    wire [12:0] c_n;
    wire [15:0] c_q8, c_q9, c_q10;
    wire [15:0] c_q0, c_q1, c_q2, c_q3, c_q4, c_q5, c_q6, c_q7, c_id;
    vqa_clip u_clip (
        .clk (pixel_clk), .rst_n (sys_rst_n), .frame_tick (commit_tick),
        .f_mean (cf_mean), .f_var (cf_var), .f_lap (cf_lap), .f_hsq (cf_hsq),
        .f_mabs (cf_q8), .f_msq (cf_q9), .f_mquad (cf_mquad),
        .marker_evt (marker_evt),
        .skip (cf_skip), .out_vld (clip_vld), .clip_id (c_id),
        .o_n (c_n),
        .q0 (c_q0), .q1 (c_q1), .q2 (c_q2), .q3 (c_q3),
        .q4 (c_q4), .q5 (c_q5), .q6 (c_q6), .q7 (c_q7),
        .q8 (c_q8), .q9 (c_q9), .q10 (c_q10));

    reg [15:0] dq0,dq1,dq2,dq3,dq4,dq5,dq6,dq7,dq8,dq9,dq10;
    reg [12:0] dn;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            dq0<=0;dq1<=0;dq2<=0;dq3<=0;dq4<=0;dq5<=0;dq6<=0;dq7<=0;
            dq8<=0;dq9<=0;dq10<=0; dn<=0;
        end else if (clip_vld) begin
            dq0<=c_q0;dq1<=c_q1;dq2<=c_q2;dq3<=c_q3;dq4<=c_q4;dq5<=c_q5;
            dq6<=c_q6;dq7<=c_q7;dq8<=c_q8;dq9<=c_q9;dq10<=c_q10; dn<=c_n;
        end
    end

    wire        head_vld;
    wire [15:0] head_score;
    vqa_head u_head (
        .clk (pixel_clk), .rst_n (sys_rst_n), .in_vld (clip_vld),
        .f0 (c_q0), .f1 (c_q1), .f2 (c_q2), .f3 (c_q3),
        .f4 (c_q4), .f5 (c_q5), .f6 (c_q6), .f7 (c_q7),
        .f8 (USE_MSCN_SCORE ? c_q8 : 16'd0),
        .f9 (USE_MSCN_SCORE ? c_q9 : 16'd0), .f10 (c_q10),
        .out_vld (head_vld), .score_q8 (head_score));

    reg [15:0] score_hold, id_hold;
    reg [12:0] nh;
    reg [15:0] qh0,qh1,qh2,qh3,qh4,qh5,qh6,qh7,qh8,qh9,qh10;
    reg        clip_tgl;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) begin score_hold<=0; id_hold<=0; clip_tgl<=0; nh<=0;
            qh0<=0;qh1<=0;qh2<=0;qh3<=0;qh4<=0;qh5<=0;qh6<=0;qh7<=0; qh8<=0;qh9<=0;qh10<=0; end
        else if (head_vld) begin
            score_hold <= head_score; id_hold <= c_id; clip_tgl <= ~clip_tgl;
            nh<=c_n; qh0<=c_q0; qh1<=c_q1; qh2<=c_q2; qh3<=c_q3;
            qh4<=c_q4; qh5<=c_q5; qh6<=c_q6; qh7<=c_q7;
            qh8<=c_q8; qh9<=c_q9; qh10<=c_q10;
        end
    end

    wire signed [15:0] fl_dx;
    wire [15:0] fl_cost;
    wire        fl_tgl;
    vqa_flow u_flow (
        .clk (pixel_clk), .rst_n (sys_rst_n), .y (y8),
        .de (video_de), .vs (video_vs),
        .flow_dx (fl_dx), .flow_cost (fl_cost), .flow_tgl (fl_tgl));

    wire [63:0] ns_r2, ns_r4, ns_pair;
    wire [31:0] ns_n;
    wire        ns_tgl;
    vqa_nss u_nss (
        .clk (pixel_clk), .rst_n (sys_rst_n), .y (y8),
        .de (video_de), .vs (video_vs),
        .sum_r2 (ns_r2), .sum_r4 (ns_r4), .sum_pair (ns_pair),
        .npx (ns_n), .nss_tgl (ns_tgl));

    // ------------------------------------------------------------------
    // clk_10m domain: CDC + 32-byte UART frame
    // ------------------------------------------------------------------
    reg t1, t2, t3;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin t1 <= 0; t2 <= 0; t3 <= 0; end
        else begin t1 <= m_tgl; t2 <= t1; t3 <= t2; end
    end
    wire f_edge = t2 ^ t3;

    reg [2:0] cts;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) cts <= 0; else cts <= {cts[1:0], clip_tgl};
    end
    wire clip_evt = cts[2] ^ cts[1];
    reg [15:0] score_s1, score_s2, id_s1, id_s2;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            score_s1 <= 0; score_s2 <= 0; id_s1 <= 0; id_s2 <= 0;
        end else begin
            score_s1 <= score_hold; score_s2 <= score_s1;
            id_s1 <= id_hold;       id_s2 <= id_s1;
        end
    end
    reg clip_pend;

    reg [15:0] s_grad, s_blk, s_h, s_v, s_de;
    reg [7:0]  s_diff;
    reg [15:0] s_sy, s_sy2, s_lap, s_hsq, s_fdx;
    reg [15:0] s_r2h, s_r4h, s_prh, s_nwh;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            s_grad <= 0; s_blk <= 0; s_diff <= 0; s_h <= 0; s_v <= 0; s_de <= 0;
        end else if (f_edge) begin
            s_sy   <= st_sy[31:16];
            s_sy2  <= st_sy2[39:24];
            s_lap  <= st_lap[31:16];
            s_hsq  <= st_hsq[39:24];
            s_fdx  <= fl_dx;
            s_r2h  <= ns_r2[47:32];  s_r4h <= ns_r4[55:40];
            s_prh  <= ns_pair[47:32]; s_nwh <= ns_n[27:12];
            s_grad <= f_grad;
            s_blk  <= f_blk;
            s_diff <= m_motion;
            s_h    <= f_h;
            s_v    <= f_v;
            s_de   <= f_de;
        end
    end

    reg [7:0] evt_cnt;
    always @(posedge pixel_clk or negedge sys_rst_n) begin
        if (!sys_rst_n) evt_cnt <= 0;
        else if (marker_evt) evt_cnt <= evt_cnt + 8'd1;
    end

    // ---- telemetry: A5 5E + q0..q10 + score + n + evt + cid + chk ----
    reg [15:0] sm_q0,sm_q1,sm_q2,sm_q3,sm_q4,sm_q5,sm_q6,sm_q7,sm_q8,sm_q9,sm_q10;
    reg [15:0] sm_score;
    reg [12:0] sm_n;
    reg [7:0]  sm_evt, sm_cid;
    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            sm_q0<=0;sm_q1<=0;sm_q2<=0;sm_q3<=0;sm_q4<=0;sm_q5<=0;sm_q6<=0;sm_q7<=0;
            sm_q8<=0;sm_q9<=0;sm_q10<=0; sm_score<=0; sm_n<=0; sm_evt<=0; sm_cid<=0;
        end else begin
`ifndef VQA_DIAG
            sm_q0<=dq0;sm_q1<=dq1;sm_q2<=dq2;sm_q3<=dq3;
            sm_q4<=dq4;sm_q5<=dq5;
            sm_q6<=dq6;sm_q7<=dq7;
`endif
`ifdef VQA_DIAG
            sm_q0<=dbg_q0; sm_q1<=dbg_q1; sm_q2<=dbg_q2; sm_q3<=dbg_q3; sm_q4<=dbg_q4;
            sm_q5<=16'd0; sm_q6<=16'd0; sm_q7<=16'd0; sm_q8<=16'd0; sm_q9<=16'd0; sm_q10<=16'd0;
`else
            sm_q8<=dq8;sm_q9<=dq9;sm_q10<=kd_k;   // diagnostic: measured K
`endif
            sm_score<=score_s2; sm_n<=dn; sm_evt<=evt_cnt; sm_cid<=c_id[7:0];
        end
    end

    reg [19:0] hb;
    reg        send_req;
    reg [4:0]  bidx;
    reg        sending, d_valid, start;
    wire       busy;
    reg  [7:0] tx_byte;

    always @(*) begin
        case (bidx)
            5'd0: tx_byte = 8'hA5;  5'd1: tx_byte = 8'h5E;
            5'd2: tx_byte = sm_q0[15:8];  5'd3: tx_byte = sm_q0[7:0];
            5'd4: tx_byte = sm_q1[15:8];  5'd5: tx_byte = sm_q1[7:0];
            5'd6: tx_byte = sm_q2[15:8];  5'd7: tx_byte = sm_q2[7:0];
            5'd8: tx_byte = sm_q3[15:8];  5'd9: tx_byte = sm_q3[7:0];
            5'd10: tx_byte = sm_q4[15:8]; 5'd11: tx_byte = sm_q4[7:0];
            5'd12: tx_byte = sm_q5[15:8]; 5'd13: tx_byte = sm_q5[7:0];
            5'd14: tx_byte = sm_q6[15:8]; 5'd15: tx_byte = sm_q6[7:0];
            5'd16: tx_byte = sm_q7[15:8]; 5'd17: tx_byte = sm_q7[7:0];
            5'd18: tx_byte = sm_q8[15:8]; 5'd19: tx_byte = sm_q8[7:0];
            5'd20: tx_byte = sm_q9[15:8]; 5'd21: tx_byte = sm_q9[7:0];
            5'd22: tx_byte = sm_q10[15:8];5'd23: tx_byte = sm_q10[7:0];
            5'd24: tx_byte = sm_score[15:8]; 5'd25: tx_byte = sm_score[7:0];
            5'd26: tx_byte = {3'b0, sm_n[12:8]};
            5'd27: tx_byte = sm_n[7:0];
            5'd28: tx_byte = sm_evt;
            5'd29: tx_byte = sm_cid;
            default: tx_byte = 8'hA5 ^ 8'h5E ^
                sm_q0[15:8]^sm_q0[7:0]^sm_q1[15:8]^sm_q1[7:0]^
                sm_q2[15:8]^sm_q2[7:0]^sm_q3[15:8]^sm_q3[7:0]^
                sm_q4[15:8]^sm_q4[7:0]^sm_q5[15:8]^sm_q5[7:0]^
                sm_q6[15:8]^sm_q6[7:0]^sm_q7[15:8]^sm_q7[7:0]^
                sm_q8[15:8]^sm_q8[7:0]^sm_q9[15:8]^sm_q9[7:0]^
                sm_q10[15:8]^sm_q10[7:0]^
                sm_score[15:8]^sm_score[7:0]^
                {3'b0,sm_n[12:8]}^sm_n[7:0]^sm_evt^sm_cid;
        endcase
    end
    wire [7:0] txd_byte = tx_byte;

    always @(posedge clk_10m or negedge sys_rst_n) begin
        if (!sys_rst_n) begin
            sending <= 0; bidx <= 0; d_valid <= 0; start <= 0; send_req <= 0; hb <= 0;
        end else begin
            start <= 0;
            hb <= hb + 20'd1;
            if (hb == 20'd0) send_req <= 1'b1;
            if (send_req && !sending && !busy) begin
                send_req <= 1'b0; sending <= 1; bidx <= 0; d_valid <= 0;
            end else if (sending && !busy) begin
                if (!d_valid) d_valid <= 1;
                else begin
                    start <= 1; d_valid <= 0;
                    if (bidx == 5'd30) begin sending <= 0; bidx <= 0; end
                    else bidx <= bidx + 5'd1;
                end
            end
        end
    end

    uart_tx #(.DIV(10)) u_uart (
        .clk   (clk_10m),
        .rst_n (sys_rst_n),
        .din   (txd_byte),
        .start (start),
        .busy  (busy),
        .txd   (uart_txd)
    );

    assign led[0] = ~rx_rst;
    assign led[1] = video_de;
    assign led[2] = video_vs;
    assign led[3] = hdmi_in_hpd;

endmodule

// =============================================================================
// vqa_frame_sync — picture coordinate system + frame_start / frame_last.
//
// The HDMI RX VS polarity is not guaranteed, so the start of frame is NOT
// taken from the blanking edge directly:
//   * any VS transition (video_vs ^ vs_d, either polarity) seen while DE is
//     low only ARMS sof_pending;
//   * the NEXT active pixel consumes the flag and is picture coordinate
//     (0,0); frame_start is asserted on that same pixel.
// frame_last is the last active pixel of the picture in that same coordinate
// system, so the two markers can never disagree by a pixel.
// =============================================================================
module vqa_frame_sync #(
    parameter integer ACTIVE_W = 1280,
    parameter integer ACTIVE_H = 720
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        de,
    input  wire        vs,
    output wire        frame_start,
    output wire        frame_last,
    output wire [10:0] px,
    output wire [10:0] py
);
    reg vs_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) vs_d <= 1'b0;
        else        vs_d <= vs;
    end
    wire vs_edge = vs ^ vs_d;

    reg sof_pending;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) sof_pending <= 1'b0;
        else begin
            if (!de && vs_edge)    sof_pending <= 1'b1;   // blanking edge: arm
            if ( de && sof_pending) sof_pending <= 1'b0;  // first pixel: consume
        end
    end
    assign frame_start = de && sof_pending;

    reg [10:0] nx, ny;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin nx <= 11'd0; ny <= 11'd0; end
        else if (frame_start) begin nx <= 11'd1; ny <= 11'd0; end
        else if (de) begin
            if (nx == ACTIVE_W-1) begin nx <= 11'd0; ny <= ny + 11'd1; end
            else                        nx <= nx + 11'd1;
        end
    end

    assign frame_last = de && (nx == ACTIVE_W-1) && (ny == ACTIVE_H-1);
    assign px = nx;
    assign py = ny;

endmodule

// =============================================================================
// vqa_frame_commit — pair the per-frame cheap features (st_p3 domain) with the
// per-frame MSCN kurtosis result (f_done domain) and hand vqa_clip exactly ONE
// tick, only when both sides describe the SAME frame and that frame is whole.
//
//   * p side : mean/var/lap/hsq/skip latched on p_vld, tagged with p_fid
//   * k side : q8/q9 latched on k_vld, tagged with k_fid; K validity is
//              checked here, and a flat frame (S2 == 0, where kurtosis is
//              undefined) is published as (q8, q9) = (0, 0)
//   * tick   : the feature registers are updated on the same edge as the
//              tick, and the tick is asserted for the following clock, so
//              the consumer samples the CURRENT frame — never the previous
//              one (that off-by-one-frame was the old st_p3 wiring bug).
//   * a pair whose K is not the full-picture sample count is DISCARDED, and
//     a pair whose frame tags disagree is discarded too (re-sync) rather
//     than ticked.
// =============================================================================
module vqa_frame_commit #(
    parameter integer K_EXPECT = 128582
) (
    input  wire        clk,
    input  wire        rst_n,
    // p side: end-of-frame regular features
    input  wire        p_vld,
    input  wire [15:0] p_mean,
    input  wire [15:0] p_var,
    input  wire [15:0] p_lap,
    input  wire [15:0] p_hsq,
    input  wire        p_skip,
    input  wire [7:0]  p_fid,
    // k side: kurtosis result of the frame that just finished
    input  wire        k_vld,
    input  wire [15:0] k_q8,
    input  wire [15:0] k_q9,
    input  wire [47:0] k_s2,
    input  wire [16:0] k_cnt,
    input  wire [7:0]  k_fid,
    // consumed by vqa_clip
    output reg         frame_tick,
    output reg  [15:0] f_mean,
    output reg  [15:0] f_var,
    output reg  [15:0] f_lap,
    output reg  [15:0] f_hsq,
    output reg  [15:0] f_mquad,      // this frame's selected-sample count K
    output reg  [15:0] f_q8,
    output reg  [15:0] f_q9,
    output reg         f_skip,
    output reg  [7:0]  tick_id,
    output reg  [7:0]  drop_cnt
);
    reg        p_rdy;
    reg [7:0]  p_id;
    reg [15:0] pv_mean, pv_var, pv_lap, pv_hsq;
    reg        pv_skip;

    reg        k_rdy;
    reg [7:0]  k_id;
    reg [15:0] kq8, kq9, kmq;
    reg        k_good;

    wire pair = p_rdy && k_rdy && (p_id == k_id);
    wire mis  = p_rdy && k_rdy && (p_id != k_id);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p_rdy <= 1'b0; p_id <= 8'd0;
            pv_mean <= 16'd0; pv_var <= 16'd0; pv_lap <= 16'd0; pv_hsq <= 16'd0;
            pv_skip <= 1'b0;
            k_rdy <= 1'b0; k_id <= 8'd0;
            kq8 <= 16'd0; kq9 <= 16'd0; kmq <= 16'd0; k_good <= 1'b0;
            frame_tick <= 1'b0;
            f_mean <= 16'd0; f_var <= 16'd0; f_lap <= 16'd0; f_hsq <= 16'd0;
            f_mquad <= 16'd0; f_q8 <= 16'd0; f_q9 <= 16'd0; f_skip <= 1'b0;
            tick_id <= 8'd0; drop_cnt <= 8'd0;
        end else begin
            frame_tick <= 1'b0;

            // consume an aligned pair first, so a coincident new frame wins
            if (pair) begin
                p_rdy <= 1'b0;
                k_rdy <= 1'b0;
                if (k_good) begin
                    f_mean  <= pv_mean;
                    f_var   <= pv_var;
                    f_lap   <= pv_lap;
                    f_hsq   <= pv_hsq;
                    f_mquad <= kmq;
                    f_q8    <= kq8;
                    f_q9    <= kq9;
                    f_skip  <= pv_skip;
                    tick_id <= p_id;
                    frame_tick <= 1'b1;      // one clock, features already new
                end else begin
                    drop_cnt <= drop_cnt + 8'd1;    // incomplete frame
                end
            end

            if (mis) begin
                // the two sides lost step (e.g. a frame was missed): re-sync
                p_rdy <= 1'b0;
                k_rdy <= 1'b0;
                drop_cnt <= drop_cnt + 8'd1;
            end

            if (p_vld) begin
                pv_mean <= p_mean;
                pv_var  <= p_var;
                pv_lap  <= p_lap;
                pv_hsq  <= p_hsq;
                pv_skip <= p_skip;
                p_id    <= p_fid;
                p_rdy   <= 1'b1;
            end

            if (k_vld) begin
                // a flat frame has S2 == 0 and no defined kurtosis
                kq8    <= (k_s2 == 48'd0) ? 16'd0 : k_q8;
                kq9    <= (k_s2 == 48'd0) ? 16'd0 : k_q9;
                kmq    <= (k_cnt > 17'd65535) ? 16'd65535 : k_cnt[15:0];
                k_id   <= k_fid;
                // K_EXPECT is the measured full-picture sample count at the
                // 1080p geometry; small window for receiver jitter.
                k_good <= (k_cnt > (K_EXPECT - 64)) && (k_cnt < (K_EXPECT + 64));
                k_rdy  <= 1'b1;
            end
        end
    end

endmodule


// =============================================================================
// vqa_cell4x4 -- 4x4 block average, one cell per 4x4 pixel tile.
//
//   row_sum = sum of the four pixels of the current group
//   csum[]  = per-CELL-COLUMN accumulator: holds the partial sum of the
//             lines 0..2 of the current block row and is read back when the
//             fourth line of that block row completes the group.
//   The first line of every block row overwrites csum[] with the line sum,
//   so the array never needs clearing after a reset or a broken frame.
//
//   The group/line position is taken from the VALID-PIXEL count, never from
//   DE edges: exactly 4*COLS valid pixels make one line, 4 lines make one
//   cell row.  Gaps inserted between active pixels therefore do not move any
//   cell.  `sof` is the true frame sync (one clock, inside vertical blanking)
//   and re-aligns the counters so a short frame cannot shift the next one.
// =============================================================================
module vqa_cell4x4 #(
    parameter integer COLS = 480
) (
    input  wire       clk,
    input  wire       rst_n,
    input  wire       sof,       // frame sync, in vertical blanking
    input  wire       de,        // active pixel strobe
    input  wire [7:0] y,         // luma of that pixel
    output reg  [7:0] cell_y,    // 4x4 average, valid with cell_v
    output reg        cell_v
);
    localparam CW = (COLS > 1) ? $clog2(COLS) : 1;

    reg  [1:0]    bx, by;
    reg  [CW-1:0] col;
    reg  [9:0]    row_acc;
    reg  [11:0]   csum_rd;
    reg           synced;

    (* ram_style = "block" *) reg [11:0] csum [0:COLS-1];

    wire [9:0]  row_sum = row_acc + {2'b0, y};
    wire [11:0] total   = csum_rd + {2'b0, row_sum};

    // read prefetch on the 3rd pixel, write-back on the 4th pixel
    always @(posedge clk) begin
        if (rst_n && synced && !sof && de) begin
            if (bx == 2'd2)
                csum_rd <= csum[col];
            if (bx == 2'd3 && by != 2'd3)
                csum[col] <= (by == 2'd0) ? {2'b0, row_sum} : total;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            synced <= 1'b0;
            bx <= 2'd0; by <= 2'd0; col <= {CW{1'b0}}; row_acc <= 10'd0;
            cell_v <= 1'b0; cell_y <= 8'd0;
        end else begin
            cell_v <= 1'b0;
            if (sof) begin
                synced  <= 1'b1;
                bx <= 2'd0; by <= 2'd0; col <= {CW{1'b0}}; row_acc <= 10'd0;
            end else if (synced && de) begin
                bx <= bx + 2'd1;
                if (bx == 2'd3) begin
                    row_acc <= 10'd0;
                    if (by == 2'd3) begin
                        cell_y <= total[11:4];
                        cell_v <= 1'b1;
                    end
                    if (col == (COLS-1)) begin
                        col <= {CW{1'b0}};
                        by  <= by + 2'd1;
                    end else
                        col <= col + 1'b1;
                end else
                    row_acc <= row_sum;
            end
        end
    end
endmodule
