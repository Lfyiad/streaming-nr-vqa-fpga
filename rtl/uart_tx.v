// -----------------------------------------------------------------------------
// uart_tx.v  -  1 Mbit/s (200 MHz / 200), 8N1
// busy is deasserted only after a complete stop bit, so the receiver
// never sees a truncated stop condition.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps

module uart_tx #(
    parameter DIV = 200
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire [7:0] din,
    input  wire       start,
    output reg        busy,
    output reg        txd
);

    reg [15:0] baud_cnt;
    reg [9:0]  shreg;      // bit0=start, bit1..8=data, bit9=stop
    reg [3:0]  bit_cnt;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy     <= 1'b0;
            txd      <= 1'b1;
            baud_cnt <= 16'd0;
            bit_cnt  <= 4'd0;
            shreg    <= 10'h3FF;
        end else if (!busy) begin
            txd <= 1'b1;
            if (start) begin
                shreg    <= {1'b1, din, 1'b0};   // stop, data, start
                bit_cnt  <= 4'd0;
                baud_cnt <= 16'd0;
                txd      <= 1'b0;                // start bit
                busy     <= 1'b1;
            end
        end else begin
            if (baud_cnt == DIV - 1) begin
                baud_cnt <= 16'd0;
                if (bit_cnt == 4'd9) begin
                    busy <= 1'b0;                 // release after the full stop bit
                    txd  <= 1'b1;
                end else begin
                    bit_cnt <= bit_cnt + 4'd1;
                    txd     <= shreg[bit_cnt + 4'd1];
                end
            end else begin
                baud_cnt <= baud_cnt + 16'd1;
            end
        end
    end

endmodule
