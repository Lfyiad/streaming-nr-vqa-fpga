// Serialised per-clip aggregation. Runs at pixel_clk but spreads the
// 11 mean computations over several clocks; clips are seconds apart, so
// throughput is irrelevant while the 48x32 multiplier gets a register stage.
module vqa_clip (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        frame_tick,   // one-cycle pulse per video frame
    input  wire [15:0] f_mean,
    input  wire [15:0] f_var,
    input  wire [15:0] f_lap,
    input  wire [15:0] f_hsq,
    input  wire [15:0] f_mabs,
    input  wire [15:0] f_msq,
    input  wire [15:0] f_mquad,
    input  wire        marker_evt,
    input  wire        skip,
    output reg         out_vld,
    output reg  [15:0] clip_id,
    output reg  [12:0] o_n,
    output reg  [15:0] q0, q1, q2, q3, q4, q5, q6, q7,
    output reg  [15:0] q8, q9, q10
);
    reg [31:0] recip_mem [0:2047];
    initial $readmemh("recip.mem", recip_mem);

    reg        active;
    reg [12:0] n;
    reg [47:0] s_mean, s_var, s_lap, s_hsq, s_mabs, s_msq, s_mquad;
    reg [15:0] mx_mean, mx_var, mx_lap, mx_hsq;

    // finalise FSM
    reg        busy;
    reg [3:0]  idx;
    reg [1:0]  ph;
    reg [12:0] n_hold;
    reg [31:0] rc_hold;
    reg [79:0] prod;
    reg [47:0] prod_a;
    reg [15:0] a_sum, b_inv;   // dummy to keep names unique


    // channel mux for the mean computation
    reg [47:0] sum_sel;
    always @(*) begin
        case (idx)
            4'd0: sum_sel = s_mean;
            4'd1: sum_sel = s_var;
            4'd2: sum_sel = s_lap;
            4'd3: sum_sel = s_hsq;
            4'd4: sum_sel = s_mabs;
            4'd5: sum_sel = s_msq;
            4'd6: sum_sel = s_mquad;
            default: sum_sel = 48'd0;
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 0; n <= 0; out_vld <= 0; clip_id <= 0; o_n <= 0;
            s_mean<=0; s_var<=0; s_lap<=0; s_hsq<=0; s_mabs<=0; s_msq<=0; s_mquad<=0;
            mx_mean<=0; mx_var<=0; mx_lap<=0; mx_hsq<=0;
            busy<=0; idx<=0; ph<=0; n_hold<=0; rc_hold<=0; prod<=0; prod_a<=0;
            q0<=0; q1<=0; q2<=0; q3<=0; q4<=0; q5<=0; q6<=0; q7<=0; q8<=0; q9<=0; q10<=0;
        end else begin
            out_vld <= 1'b0;
            if (!busy) begin
                if (marker_evt) begin
                    if (active) begin
                        if (n >= 13'd20) begin
                            // latch maxima and start serial means
                            q1 <= mx_mean; q3 <= mx_var; q5 <= mx_lap; q7 <= mx_hsq;
                            q0 <= 0; q2 <= 0; q4 <= 0; q6 <= 0;
                            q8 <= 0; q9 <= 0; q10 <= 0;
                            n_hold <= n;
                            rc_hold <= recip_mem[(n < 2048) ? n[10:0] : 11'd2047];
                            o_n <= n;
                            busy <= 1'b1; idx <= 4'd0; ph <= 2'd0;
                            active <= 1'b0; n <= 13'd0;
                        end else begin
                            // A consumed marker is a hard clip boundary: a
                            // short clip must not leak its samples into the
                            // next one.  Publish only when the clip was long
                            // enough (n >= 20), but always end it here.
                            active <= 1'b0; n <= 13'd0;
                        end
                    end
                end else if (frame_tick) begin
                    if (!active) begin
                        active <= 1'b1; n <= 13'd0;
                    end else if (n == 13'd0) begin
                        if (!skip && f_var > 16'd50 && f_mean < 16'd56320) begin
                            n <= 13'd1;
                            s_mean <= {32'd0, f_mean};
                            s_var  <= {32'd0, f_var};
                            s_lap  <= {32'd0, f_lap};
                            s_hsq  <= {32'd0, f_hsq};
                            s_mabs <= {32'd0, f_mabs};
                            s_msq  <= {32'd0, f_msq};
                            s_mquad<= {32'd0, f_mquad};
                            mx_mean <= f_mean; mx_var <= f_var;
                            mx_lap <= f_lap;   mx_hsq <= f_hsq;
                        end
                    end else if (skip) begin
                        // marker / white frames are not accumulated
                    end else begin
                        n <= n + 13'd1;
                        s_mean <= s_mean + {32'd0, f_mean};
                        s_var  <= s_var  + {32'd0, f_var};
                        s_lap  <= s_lap  + {32'd0, f_lap};
                        s_hsq  <= s_hsq  + {32'd0, f_hsq};
                        s_mabs <= s_mabs + {32'd0, f_mabs};
                        s_msq  <= s_msq  + {32'd0, f_msq};
                        s_mquad<= s_mquad+ {32'd0, f_mquad};
                        if (f_mean > mx_mean) mx_mean <= f_mean;
                        if (f_var  > mx_var)  mx_var  <= f_var;
                        if (f_lap  > mx_lap)  mx_lap  <= f_lap;
                        if (f_hsq  > mx_hsq)  mx_hsq  <= f_hsq;
                    end
                end
            end else begin
                // 3 phases per channel: 0 latch, 1 multiply (registered), 2 store
                case (ph)
                    2'd0: begin prod_a <= sum_sel; ph <= 2'd1; end
                    2'd1: begin
                        prod <= prod_a * rc_hold;    // registered operands, single DSP
                        ph <= 2'd2;
                    end
                    default: begin
                        case (idx)
                            4'd0: q0 <= prod[39:24];
                            4'd1: q2 <= prod[39:24];
                            4'd2: q4 <= prod[39:24];
                            4'd3: q6 <= prod[39:24];
                            4'd4: q8 <= prod[39:24];
                            4'd5: q9 <= prod[39:24];
                            default: q10 <= prod[39:24];
                        endcase
                        if (idx == 4'd6) begin
                            busy <= 1'b0;
                            out_vld <= 1'b1;
                            clip_id <= clip_id + 16'd1;
                        end else begin
                            idx <= idx + 4'd1;
                            ph <= 2'd0;
                        end
                    end
                endcase
            end
        end
    end
endmodule
