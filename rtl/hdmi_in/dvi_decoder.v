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
// File name:           dvi_decoder
// Created by:          正点原子
// Created date:        2025年12月6日14:17:02
// Version:             V1.0
// Descriptions:        HDMI解码模块
//
//----------------------------------------------------------------------------------------
//****************************************************************************************//

module dvi_decoder (
  input  wire       clk_200m,
  input  wire       tmdsclk_p,// tmds clock
  input  wire       tmdsclk_n,// tmds clock
  input  wire       blue_p,   // Blue data in
  input  wire       green_p,  // Green data in
  input  wire       red_p,    // Red data in
  input  wire       blue_n,   // Blue data in
  input  wire       green_n,  // Green data in
  input  wire       red_n,    // Red data in
  input  wire       exrst_n,  // external reset input, e.g. reset button

  output reg        reset,    // rx reset
  output wire       pclk,     // regenerated pixel clock
  output wire       pclkx5,   // 5x pixel as IOCLK  
  output wire       hsync,    // hsync data
  output wire       vsync,    // vsync data
  output wire       de,       // data enable  
  output wire [7:0] red,      // pixel data out
  output wire [7:0] green,    // pixel data out
  output wire [7:0] blue      // pixel data out
  ,
  output wire [7:0]  dbg_lane_vld ,
  output wire [7:0]  dbg_lane_rdy ,
  output wire [7:0]  dbg_lane_err ,
  output wire [15:0] dbg_eyesize
   
  );    

//parameter define    
parameter kCtlTknCount = 128; //检测到控制字符的最低持续个数
parameter kTimeoutMs = 50;    //未检测到控制字符的最大时间间隔

//wire define       
wire de_b, de_g, de_r;
wire blue_rdy, green_rdy, red_rdy;  //数据准备好信号
wire blue_vld, green_vld, red_vld;
wire red_err, green_err, blue_err;
wire [4:0] red_eye, green_eye, blue_eye;  //数据有效信号

//*****************************************************
//**                    main code
//*****************************************************  

assign de = de_b;
assign dbg_lane_vld = {5'b0, red_vld, green_vld, blue_vld};
assign dbg_lane_rdy = {5'b0, red_rdy, green_rdy, blue_rdy};
assign dbg_lane_err = {5'b0, red_err, green_err, blue_err};
assign dbg_eyesize  = {1'b0, red_eye, green_eye, blue_eye}; //数据有效使能

//RX端的复位信号，高有效
always @(posedge pclk ) begin
    if (!exrst_n )
        reset <= 1'b1;
    else         
        reset <= ~pll_lckd;       
end

//HDMI时钟模块
 tmds_clock u_tmds_clock(
     .tmds_clk_p (tmdsclk_p),
     .tmds_clk_n (tmdsclk_n),

     .pixelclk   (pclk    ),//像素时钟150MHz   
     .serialclk  (pclkx5  ),//五倍像素时钟750MHz 
     .alocked    (pll_lckd) //输出时钟稳定标志
    );
 
//HDMI红色数据解码模块 
tmds_decoder #(
    .kCtlTknCount   (kCtlTknCount        ), //检测到控制字符的最低持续个数
    .kTimeoutMs     (kTimeoutMs          ), //未检测到控制字符的最大时间间隔
    .kRefClkFrqMHz  (200                 )  //参考时钟频率
) u_tmds_decoder_0(
    .arst           (reset               ),//RX端的复位信号
    .pixelclk       (pclk                ),//像素时钟150MHz
    .serialclk      (pclkx5              ),//五倍像素时钟750MHz
    .refclk         (clk_200m            ),//200MHz参考时钟
    .prst           (~exrst_n            ),//低电平有效
    .sdatain_p      (red_p               ),//TMDS数据信道正
    .sdatain_n      (red_n               ),//TMDS数据信道负   
    .potherchrdy    ({blue_rdy,green_rdy}),//另外2组数据同步完成信号  
    .potherchvld    ({blue_vld,green_vld}),//另外2组数据校准完成信号     
    .palignerr      (red_err),//校准错误信号
    .pc0            (                    ),//控制信号            
    .pc1            (                    ),//控制信号               
    .pmerdy         (red_rdy             ),//数据同步完成信号        
    .pmevld         (red_vld             ),//数据校准完成信号          
    .pvde           (de_r                ),//数据有效使能           
    .pdatain        (red                 ),//解码后8bit颜色数据           
    .peyesize       (red_eye) //连续监测到控制字符的延迟值的次数  
);

//HDMI蓝色数据解码模块 
tmds_decoder #(
  .kCtlTknCount     (kCtlTknCount       ),//检测到控制字符的最低持续个数
  .kTimeoutMs       (kTimeoutMs         ),//未检测到控制字符的最大时间间隔
  .kRefClkFrqMHz    (200                ) //参考时钟频率
) u_tmds_decoder_1(
    .arst           (reset              ),
    .pixelclk       (pclk               ),
    .serialclk      (pclkx5             ),
    .refclk         (clk_200m           ),
    .prst           (~exrst_n           ),
    .sdatain_p      (blue_p             ),
    .sdatain_n      (blue_n             ),    
    .potherchrdy    ({red_rdy,green_rdy}),
    .potherchvld    ({red_vld,green_vld}),    
    .palignerr      (blue_err),
    .pc0            (hsync              ),
    .pc1            (vsync              ),    
    .pmerdy         (blue_rdy           ),
    .pmevld         (blue_vld           ),   
    .pvde           (de_b               ),
    .pdatain        (blue               ),        
    .peyesize       (blue_eye)    
);

//HDMI绿色数据解码模块 
tmds_decoder #(
  .kCtlTknCount     (kCtlTknCount      ), //检测到控制字符的最低持续个数
  .kTimeoutMs       (kTimeoutMs        ), //未检测到控制字符的最大时间间隔
  .kRefClkFrqMHz    (200               )  //参考时钟频率
) u_tmds_decoder_2(
    .arst           (reset             ),
    .pixelclk       (pclk              ),
    .serialclk      (pclkx5            ),
    .refclk         (clk_200m          ),
    .prst           (~exrst_n          ),
    .sdatain_p      (green_p           ),
    .sdatain_n      (green_n           ),    
    .potherchrdy    ({red_rdy,blue_rdy}),
    .potherchvld    ({red_vld,blue_vld}),    
    .palignerr      (green_err),
    .pc0            (                  ),
    .pc1            (                  ),    
    .pmerdy         (green_rdy         ),
    .pmevld         (green_vld         ),   
    .pvde           (de_g              ),
    .pdatain        (green             ),       
    .peyesize       (green_eye)    
);

endmodule
