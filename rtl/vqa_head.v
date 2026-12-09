// Serialised linear head: 11 MACs over 33 clocks (once per clip).
`include "vqa_head_params.vh"
module vqa_head (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        in_vld,
    input  wire [15:0] f0, f1, f2, f3, f4, f5, f6, f7,
    input  wire [15:0] f8, f9, f10,
    output reg         out_vld,
    output reg  [15:0] score_q8
);
    reg        busy;
    reg [3:0]  idx;
    reg [1:0]  ph;
    reg [15:0] ff [0:10];
    reg signed [63:0] acc;
    reg signed [63:0] mac;
    reg signed [39:0] wsel;
    reg        [15:0] fsel;
    reg        pend;
    reg [15:0] pf [0:10];

    always @(*) begin
        case (idx)
            4'd0:  begin wsel = W0;  fsel = ff[0];  end
            4'd1:  begin wsel = W1;  fsel = ff[1];  end
            4'd2:  begin wsel = W2;  fsel = ff[2];  end
            4'd3:  begin wsel = W3;  fsel = ff[3];  end
            4'd4:  begin wsel = W4;  fsel = ff[4];  end
            4'd5:  begin wsel = W5;  fsel = ff[5];  end
            4'd6:  begin wsel = W6;  fsel = ff[6];  end
            4'd7:  begin wsel = W7;  fsel = ff[7];  end
            4'd8:  begin wsel = W8;  fsel = ff[8];  end
            4'd9:  begin wsel = W9;  fsel = ff[9];  end
            default: begin wsel = W10; fsel = ff[10]; end
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy<=0; idx<=0; ph<=0; acc<=0; mac<=0; out_vld<=0; score_q8<=0; pend<=0;
            ff[0]<=0;ff[1]<=0;ff[2]<=0;ff[3]<=0;ff[4]<=0;
            ff[5]<=0;ff[6]<=0;ff[7]<=0;ff[8]<=0;ff[9]<=0;ff[10]<=0;
        end else begin
            out_vld <= 1'b0;
            if (!busy) begin
                if (pend) begin
                    ff[0]<=pf[0]; ff[1]<=pf[1]; ff[2]<=pf[2]; ff[3]<=pf[3]; ff[4]<=pf[4];
                    ff[5]<=pf[5]; ff[6]<=pf[6]; ff[7]<=pf[7]; ff[8]<=pf[8]; ff[9]<=pf[9]; ff[10]<=pf[10];
                    acc <= B; idx <= 4'd0; ph <= 2'd0; busy <= 1'b1; pend <= 1'b0;
                end else if (in_vld) begin
                    ff[0]<=f0; ff[1]<=f1; ff[2]<=f2; ff[3]<=f3; ff[4]<=f4;
                    ff[5]<=f5; ff[6]<=f6; ff[7]<=f7; ff[8]<=f8; ff[9]<=f9; ff[10]<=f10;
                    acc <= B; idx <= 4'd0; ph <= 2'd0; busy <= 1'b1;
                end
            end else begin
                if (in_vld) begin
                    pend <= 1'b1;
                    pf[0]<=f0; pf[1]<=f1; pf[2]<=f2; pf[3]<=f3; pf[4]<=f4;
                    pf[5]<=f5; pf[6]<=f6; pf[7]<=f7; pf[8]<=f8; pf[9]<=f9; pf[10]<=f10;
                end
                case (ph)
                    2'd0: ph <= 2'd1;                       // operands stable
                    2'd1: begin mac <= wsel * $signed({1'b0, fsel}); ph <= 2'd2; end
                    default: begin
                        acc <= acc + mac;
                        if (idx == 4'd10) begin
                            if ((acc + mac) >>> K <= 0)        score_q8 <= 16'd0;
                            else if ((acc + mac) >>> K >= 100) score_q8 <= 16'd25600;
                            else score_q8 <= ((acc + mac) >>> K) << 8;
                            busy <= 1'b0;
                            out_vld <= 1'b1;
                        end else begin
                            idx <= idx + 4'd1; ph <= 2'd0;
                        end
                    end
                endcase
            end
        end
    end
endmodule
