`timescale 1ns / 1ps

// SGM51652S8 多片并行采样封装；每片控制线、BUSY、DOUT 均独立。
// 同一 clk/rst_n 下各实例固定采样节拍对齐，BUSY 不同导致 valid 可不同时到达。
// ADC i 的 DOUT 为 i_adc_dout[i*4 +: 4]，低位 A、高位 D。
// 各通道总线低 16bit 对应 ADC0，依次向高位排列；valid[i] 对应该片全部 8 路。
// 不做跨片数据汇聚或反压；异常片跳过节拍时不阻塞其他片。
module sgm51652_multi #(
    parameter integer ADC_NUM            = 4,
    parameter integer SAMPLE_PERIOD_CLKS = 286,
    parameter integer SCLK_HALF_CLKS     = 2,
    parameter integer CONVST_LOW_CLKS    = 5,
    parameter integer RESET_CLKS         = 10,
    parameter integer CS_SETUP_CLKS      = 3,
    parameter integer CS_GAP_CLKS        = 4,
    parameter integer MIN_CONV_CLKS      = 80,  // tCONV 最小 800ns @100MHz，OS=0
    parameter integer READ_GUARD_CLKS    = 5    // t8 最小 50ns @100MHz
)(
    input  wire                      i_clk,
    input  wire                      i_rst_n,

    output wire [ADC_NUM-1:0]        o_adc_reset,
    output wire [ADC_NUM-1:0]        o_adc_convst,
    output wire [ADC_NUM-1:0]        o_adc_cs_n,
    output wire [ADC_NUM-1:0]        o_adc_sclk,
    input  wire [ADC_NUM-1:0]        i_adc_busy,
    input  wire [ADC_NUM*4-1:0]      i_adc_dout,

    output wire [ADC_NUM-1:0]        o_data_valid,
    output wire [ADC_NUM*16-1:0]     o_ch1_data,
    output wire [ADC_NUM*16-1:0]     o_ch2_data,
    output wire [ADC_NUM*16-1:0]     o_ch3_data,
    output wire [ADC_NUM*16-1:0]     o_ch4_data,
    output wire [ADC_NUM*16-1:0]     o_ch5_data,
    output wire [ADC_NUM*16-1:0]     o_ch6_data,
    output wire [ADC_NUM*16-1:0]     o_ch7_data,
    output wire [ADC_NUM*16-1:0]     o_ch8_data
);

    genvar adc_idx;
    generate
        for (adc_idx = 0; adc_idx < ADC_NUM; adc_idx = adc_idx + 1) begin : gen_adc
            sgm51652_driver #(
                .SAMPLE_PERIOD_CLKS (SAMPLE_PERIOD_CLKS),
                .SCLK_HALF_CLKS     (SCLK_HALF_CLKS),
                .CONVST_LOW_CLKS    (CONVST_LOW_CLKS),
                .RESET_CLKS         (RESET_CLKS),
                .CS_SETUP_CLKS      (CS_SETUP_CLKS),
                .CS_GAP_CLKS        (CS_GAP_CLKS),
                .MIN_CONV_CLKS      (MIN_CONV_CLKS),
                .READ_GUARD_CLKS    (READ_GUARD_CLKS)
            ) u_sgm51652_driver (
                .i_clk        (i_clk),
                .i_rst_n      (i_rst_n),
                .o_adc_reset  (o_adc_reset[adc_idx]),
                .o_adc_convst (o_adc_convst[adc_idx]),
                .o_adc_cs_n   (o_adc_cs_n[adc_idx]),
                .o_adc_sclk   (o_adc_sclk[adc_idx]),
                .i_adc_busy   (i_adc_busy[adc_idx]),
                .i_adc_dout   (i_adc_dout[adc_idx*4 +: 4]),
                .o_data_valid (o_data_valid[adc_idx]),
                .o_ch1_data   (o_ch1_data[adc_idx*16 +: 16]),
                .o_ch2_data   (o_ch2_data[adc_idx*16 +: 16]),
                .o_ch3_data   (o_ch3_data[adc_idx*16 +: 16]),
                .o_ch4_data   (o_ch4_data[adc_idx*16 +: 16]),
                .o_ch5_data   (o_ch5_data[adc_idx*16 +: 16]),
                .o_ch6_data   (o_ch6_data[adc_idx*16 +: 16]),
                .o_ch7_data   (o_ch7_data[adc_idx*16 +: 16]),
                .o_ch8_data   (o_ch8_data[adc_idx*16 +: 16])
            );
        end
    endgenerate

endmodule
