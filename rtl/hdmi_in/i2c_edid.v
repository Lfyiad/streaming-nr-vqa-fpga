`timescale 1ns / 1ps
//****************************************Copyright (c)***********************************//
//原子哥在线教学平台：www.yuanzige.com
//技术支持：http://www.openedv.com/forum.php
//淘宝店铺：https://zhengdianyuanzi.tmall.com
//关注微信公众平台微信号："正点原子"，免费获取ZYNQ & FPGA & STM32 & LINUX资料。
//版权所有，盗版必究。
//Copyright(C) 正点原子 2023-2033
//All rights reserved
//----------------------------------------------------------------------------------------
// File name:           i2c_edid
// Created by:          正点原子
// Created date:        2025年12月6日14:17:02
// Version:             V1.0
// Descriptions:        EDID模块
//
//----------------------------------------------------------------------------------------
//****************************************************************************************//

module i2c_edid
(
    input wire clk, //10Mhz 时钟
    input wire rst, //复位信号，低电平有效
    input wire scl, //IIC时钟
    inout wire sda  //IIC数据
);

//parameter define
parameter   EDID_IDLE     = 3'b000; //空闲状态
parameter   EDID_ADDR     = 3'b001; //写地址状态
parameter   EDID_ADDR_ACK = 3'b010; //写地址响应状态
parameter   EDID_ADDR_ACK2= 3'b011; //写地址响应状态2
parameter   EDID_DATA     = 3'b100; //读数据状态
parameter   EDID_DATA_ACK = 3'b101; //读数据应答状态
parameter   EDID_DATA_ACK2= 3'b110; //读数据应答状态2

//reg define
reg         sda_dir   ;//SDA数据方向控制信号
reg         sda_out   ;//SDA 输出信号
reg [4:0]   count     ;//时钟计数器
reg [15:0]  rdata     ;//字地址
reg [7:0]   addr      ;//ROM地址
reg [7:0]   data      ;//ROM输出的数据
reg [2:0]   edid_state;//EDID状态
reg [3:0]   scl_data  ;
reg [3:0]   sda_data  ;

//wire define
wire [7:0]  dout       ;//ROM输出的数据
wire        scl_high   ;//IIC时钟的全高电平
wire        scl_negedge;//IIC时钟的下降沿
wire        scl_posedge;//IIC时钟的上升沿

//*****************************************************
//**                    main code
//***************************************************** 
     
//取IIC时钟的上升沿
assign scl_posedge = (scl_data == 4'b0111) ? 1'b1 : 1'b0;
//取IIC时钟的下降沿
assign scl_negedge = (scl_data == 4'b1000) ? 1'b1 : 1'b0;
//IIC时钟的全高电平
assign scl_high    = (scl_data == 4'b1111) ? 1'b1 : 1'b0;
//IIC数据的三态输出
assign sda = sda_dir ? 1'hz : sda_out;

//ROM用于存储EDID信息
edid_rom edid_rom_0 (
    .addra(addr[7:0]),
    .clka(clk),
    .douta(dout)
);

//IIC协议读取EDID
always @(posedge clk) begin
    if (rst) begin
        sda_dir    <= 1'b1;  //SDA处于空闲状态
        sda_out    <= 1'b0;
        count      <= 5'd0;
        rdata      <= 24'h0;
        addr       <= 8'h0;
        data       <= 8'h0;
        scl_data   <= 4'h00;
        sda_data   <= 4'h00;
        edid_state <= EDID_IDLE;
    end else begin
        scl_data <= {scl_data[2:0], scl};          //SCL打三拍
        sda_data <= {sda_data[2:0], sda};          //SDA打三拍
        if (sda_data == 4'b1000 && scl_high) begin //SCL为高，SDA存在下降沿，IIC开始的标志
            count <= 5'd0;
            sda_dir <= 1'b1;
            sda_out <= 1'b0;
            edid_state <= EDID_ADDR;                    //从空闲状态跳转到写地址状态
        end
        else if (sda_data == 4'b0111 && scl_high) begin //SCL为高，SDA存在下降沿，IIC结束的标志
            edid_state <= EDID_IDLE;                     //IIC操作结束，EDID回到空闲状态
        end else
        case (edid_state)
        EDID_IDLE: begin     //空闲状态
            sda_dir <= 1'b1;
            sda_out <= 1'b0;
        end
        EDID_ADDR: begin    //写地址状态 
            if (scl_posedge) begin
                count <= count + 5'd1;                      //对SCL时钟上升沿进行计数
                rdata  <= {rdata[14:0], sda};               //寄存写地址
                if (count[2:0] == 3'd7) begin               //器件地址写完
                    edid_state <= EDID_ADDR_ACK;            //器件地址写完进入写地址响应状态
                    if (count == 5'd15)                     //字地址写完
                        addr <= {rdata[6:0],sda};           //将字地址赋给ROM地址
                    else 
                        addr <= addr;
                end
            end
        end
        EDID_ADDR_ACK: begin                                  //写地址响应状态
            if (scl_negedge) begin 
                sda_dir <= 1'b0;
                sda_out <= 1'b0;
                if (count == 5'd8 && rdata [0] == 1'b1) begin //如果是读操作
                    data <= dout;
                    edid_state <= EDID_DATA;                  //进入读数据状态
                end else begin
                    edid_state <= EDID_ADDR_ACK2;             //否则进入写地址响应状态2
                end
            end
        end
        EDID_ADDR_ACK2: begin              //写地址响应状态2
            if (scl_negedge) begin         //SCL的下降沿到来时，表示从机应答完成，所以要释放总线
                sda_dir <= 1'b1;          
                edid_state <= EDID_ADDR;   //进入写地址状态
            end
        end
        EDID_DATA: begin                         //读数据状态
            if (scl_negedge) begin
                count <= count + 5'd1;
                sda_dir <= 1'b0;
                sda_out <= data[7];
                data <= {data[6:0], 1'b0};       //数据移位，从机发送数据是高位在前，低位在后
                if (count[2:0] == 3'd7) begin    //一个数据读完,ROM地址加1,进入读数据应答状态
                    addr <= addr + 8'h1;         
                    edid_state <= EDID_DATA_ACK; 
                end
            end
        end
        EDID_DATA_ACK: begin                   //进入读数据应答状态
            if (scl_negedge) begin
                data    <= dout;               //响应IIC读数据的操作，从ROM里读出数据
                sda_dir <= 1'b1;               //释放总线
                sda_out <= 1'b0;
                edid_state <= EDID_DATA_ACK2;  //进入读数据应答状态2
            end
        end
        EDID_DATA_ACK2: begin
            if (scl_posedge) begin
                if (sda)
                    edid_state <= EDID_IDLE;  //数据为1，读操作结束，进入空闲状态
                else
                    edid_state <= EDID_DATA;  //数据为0，继续读，进入读数据状态
            end
        end
        endcase
    end
end

endmodule