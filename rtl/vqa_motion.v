// vqa_motion.v — bufferless 64x36 thumbnail motion (independent module)
//   cell = 30x30 luma box, avg = sum>>10
//   motion = mean |cell(n) - cell(n-1)| over 2304 cells, dual bank
`timescale 1ns / 1ps
module vqa_motion (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [7:0]  y,
    input  wire        de,
    input  wire        vs,
    output reg  [7:0]  motion,
    output reg         mot_tgl
);
    (* ram_style = "distributed" *) reg [31:0] accbuf [0:63];
    reg  [5:0]  bx, by, xmod;
    reg  [4:0]  line_in_block;
    reg  [31:0] msum;
    reg  [15:0] dcnt;
    reg         de_d, vs_d;
    wire        de_fall = de_d & ~de;
    wire        vs_rise = vs & ~vs_d;
    wire [11:0] raddr = {by, bx};
    integer ii;
    initial begin
        for (ii = 0; ii < 64; ii = ii + 1) accbuf[ii] = 32'd0;
    end
    wire [7:0]  prev_thumb;
    wire [7:0]  tcell = accbuf[bx][17:10];
    wire [7:0]  cdiff = (tcell > prev_thumb) ? (tcell - prev_thumb)
                                             : (prev_thumb - tcell);
    wire        last_line = (line_in_block == 5'd29);
    wire        de_rise   = ~de_d & de;
    wire        last_pix  = (xmod == 6'd29) && ~de_rise;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bx<=0; by<=0; xmod<=0; line_in_block<=0;
            msum<=0; dcnt<=0; de_d<=0; vs_d<=0; motion<=0; mot_tgl<=0;
        end else begin
            de_d<=de; vs_d<=vs;
            if (de_rise) begin xmod<=6'd0; bx<=6'd0; end
            if (de) begin
                dcnt <= dcnt + 16'd1;
                xmod <= last_pix ? 6'd0 : xmod + 6'd1;
                if (!(last_pix && last_line))
                    accbuf[bx] <= accbuf[bx] + {24'd0, y};
                if (last_pix) begin
                    if (last_line) begin
`ifdef SIM
                        $display("WRDBG by=%0d bx=%0d raddr=%0d tcell=%0d prev=%0d",
                                 by, bx, raddr, tcell, prev_thumb);
`endif
                        msum <= msum + {24'd0, cdiff};
                        accbuf[bx] <= 32'd0;
                    end
                    if (bx == 6'd63) begin
                        bx <= 6'd0; xmod <= 6'd0;
                        if (last_line) begin
                            line_in_block <= 5'd0;
                            by <= (by == 6'd35) ? 6'd0 : by + 6'd1;
                            if (by == 6'd35) begin
                                motion <= (msum >> 11 > 32'd255) ? 8'd255 : msum[18:11];
                                msum <= 0;
                            end
                        end else begin
                            line_in_block <= line_in_block + 5'd1;
                        end
                    end else begin
                        bx <= bx + 6'd1;
                    end
                end
            end
            if (vs_rise) begin
                mot_tgl <= ~mot_tgl;
                dcnt <= 0;
                bx <= 0; by <= 0; xmod <= 0; line_in_block <= 0;
            end
        end
    end
    wire wr_en = de && last_pix && last_line;
    xpm_memory_sdpram #(
        .MEMORY_SIZE(2304*8), .MEMORY_PRIMITIVE("block"),
        .CLOCKING_MODE("common_clock"), .ECC_MODE("no_ecc"),
        .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
        .WRITE_DATA_WIDTH_A(8), .READ_DATA_WIDTH_B(8),
        .ADDR_WIDTH_A(12), .ADDR_WIDTH_B(12),
        .BYTE_WRITE_WIDTH_A(8), .WRITE_MODE_B("read_first"),
        .READ_LATENCY_B(1)
    ) u_thumb (
        .clka(clk), .ena(1'b1), .wea(wr_en), .addra(raddr), .dina(tcell),
        .clkb(clk), .enb(1'b1), .addrb(raddr), .doutb(prev_thumb),
        .regceb(1'b1), .rstb(1'b0), .sleep(1'b0), .injectdbiterra(1'b0),
        .injectsbiterra(1'b0), .dbiterrb(), .sbiterrb()
    );
endmodule
