`timescale 1ns / 1ps

// SGM51652S8 四路串行采样驱动，OS=0，CONVST A/B 在板上短接。
// 默认 100MHz 系统时钟、约 349.65kSPS、25MHz SCLK，转换完成后读取两帧。
// DOUT[3:0] 定义为 {DOUTD,DOUTC,DOUTB,DOUTA}。
// 两帧收齐后统一更新 8 路原始补码，valid 为单 clk 脉冲，无反压。
// 采样节拍独立于 BUSY 和读数状态；未完成时跳过节拍，不补发触发。
// i_rst_n 释放前 ADC 电源及参考源须稳定；BUSY 卡死时需外部复位。
module sgm51652_driver #(
    parameter integer SAMPLE_PERIOD_CLKS = 286,
    parameter integer SCLK_HALF_CLKS     = 2,
    parameter integer CONVST_LOW_CLKS    = 5,
    parameter integer RESET_CLKS         = 10,
    parameter integer CS_SETUP_CLKS      = 3,
    parameter integer CS_GAP_CLKS        = 4
)(
    input  wire        i_clk,
    input  wire        i_rst_n,

    output reg         o_adc_reset,
    output reg         o_adc_convst,
    output reg         o_adc_cs_n,
    output reg         o_adc_sclk,
    input  wire        i_adc_busy,
    input  wire [3:0]  i_adc_dout,

    output reg         o_data_valid,
    output reg  [15:0] o_ch1_data,
    output reg  [15:0] o_ch2_data,
    output reg  [15:0] o_ch3_data,
    output reg  [15:0] o_ch4_data,
    output reg  [15:0] o_ch5_data,
    output reg  [15:0] o_ch6_data,
    output reg  [15:0] o_ch7_data,
    output reg  [15:0] o_ch8_data
);

    function integer count_width;
        input integer count;
        integer value;
        begin
            value = count - 1;
            count_width = 0;
            while (value > 0) begin
                count_width = count_width + 1;
                value = value >> 1;
            end
            if (count_width == 0)
                count_width = 1;
        end
    endfunction

    localparam integer SAMPLE_CNT_WIDTH = count_width(SAMPLE_PERIOD_CLKS);
    localparam integer RESET_CNT_WIDTH  = count_width(RESET_CLKS);
    localparam integer SHORT_MAX_0 = (SCLK_HALF_CLKS > CONVST_LOW_CLKS) ?
                                     SCLK_HALF_CLKS : CONVST_LOW_CLKS;
    localparam integer SHORT_MAX_1 = (CS_SETUP_CLKS > CS_GAP_CLKS) ?
                                     CS_SETUP_CLKS : CS_GAP_CLKS;
    localparam integer SHORT_CNT_WIDTH = count_width(
        (SHORT_MAX_0 > SHORT_MAX_1) ? SHORT_MAX_0 : SHORT_MAX_1);

    localparam [3:0] ST_RESET          = 4'd0;
    localparam [3:0] ST_IDLE           = 4'd1;
    localparam [3:0] ST_CONVST_LOW     = 4'd2;
    localparam [3:0] ST_WAIT_BUSY_HIGH = 4'd3;
    localparam [3:0] ST_WAIT_BUSY_LOW  = 4'd4;
    localparam [3:0] ST_CS_SETUP       = 4'd5;
    localparam [3:0] ST_SCLK_LOW       = 4'd6;
    localparam [3:0] ST_SCLK_HIGH      = 4'd7;
    localparam [3:0] ST_CS_GAP         = 4'd8;

    reg [3:0] state;
    reg [SAMPLE_CNT_WIDTH-1:0] sample_cnt;
    reg [RESET_CNT_WIDTH-1:0]  reset_cnt;
    reg [SHORT_CNT_WIDTH-1:0]  delay_cnt;
    reg [3:0] bit_cnt;
    reg       frame_cnt;

    reg [15:0] shift_a;
    reg [15:0] shift_b;
    reg [15:0] shift_c;
    reg [15:0] shift_d;
    reg [15:0] frame0_a;
    reg [15:0] frame0_b;
    reg [15:0] frame0_c;
    reg [15:0] frame0_d;

    (* ASYNC_REG = "TRUE" *) reg busy_meta;
    (* ASYNC_REG = "TRUE" *) reg busy_sync;

    wire sample_tick = (sample_cnt == SAMPLE_PERIOD_CLKS - 1);

    // BUSY 为异步状态信号；DOUT 按 SCLK 回读时序直接采样。
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            busy_meta <= 1'b0;
            busy_sync <= 1'b0;
        end else begin
            busy_meta <= i_adc_busy;
            busy_sync <= busy_meta;
        end
    end

    // 固定周期节拍，多个同参数实例在同一复位下保持节拍对齐。
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n)
            sample_cnt <= 0;
        else if (state == ST_RESET || sample_tick)
            sample_cnt <= 0;
        else
            sample_cnt <= sample_cnt + 1'b1;
    end

    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            state        <= ST_RESET;
            reset_cnt    <= 0;
            delay_cnt    <= 0;
            bit_cnt      <= 0;
            frame_cnt    <= 1'b0;
            o_adc_reset  <= 1'b0;
            o_adc_convst <= 1'b1;
            o_adc_cs_n   <= 1'b1;
            o_adc_sclk   <= 1'b1;
            shift_a      <= 0;
            shift_b      <= 0;
            shift_c      <= 0;
            shift_d      <= 0;
            frame0_a     <= 0;
            frame0_b     <= 0;
            frame0_c     <= 0;
            frame0_d     <= 0;
            o_data_valid <= 1'b0;
            o_ch1_data   <= 0;
            o_ch2_data   <= 0;
            o_ch3_data   <= 0;
            o_ch4_data   <= 0;
            o_ch5_data   <= 0;
            o_ch6_data   <= 0;
            o_ch7_data   <= 0;
            o_ch8_data   <= 0;
        end else begin
            o_data_valid <= 1'b0;

            case (state)
                ST_RESET: begin
                    // 先产生 RESET 上升沿，再保持足够的高电平时间。
                    o_adc_reset <= 1'b1;
                    if (o_adc_reset) begin
                        if (reset_cnt == RESET_CLKS - 1) begin
                            o_adc_reset <= 1'b0;
                            state       <= ST_IDLE;
                        end else begin
                            reset_cnt <= reset_cnt + 1'b1;
                        end
                    end
                end

                ST_IDLE: begin
                    if (sample_tick && !busy_sync) begin
                        o_adc_convst <= 1'b0;
                        delay_cnt    <= 0;
                        state        <= ST_CONVST_LOW;
                    end
                end

                ST_CONVST_LOW: begin
                    if (delay_cnt == CONVST_LOW_CLKS - 1) begin
                        o_adc_convst <= 1'b1;
                        delay_cnt    <= 0;
                        state        <= ST_WAIT_BUSY_HIGH;
                    end else begin
                        delay_cnt <= delay_cnt + 1'b1;
                    end
                end

                // 先确认 BUSY 拉高，避免在转换尚未开始时误读旧数据。
                ST_WAIT_BUSY_HIGH: begin
                    if (busy_sync)
                        state <= ST_WAIT_BUSY_LOW;
                end

                ST_WAIT_BUSY_LOW: begin
                    if (!busy_sync) begin
                        o_adc_cs_n <= 1'b0;
                        bit_cnt    <= 0;
                        frame_cnt  <= 1'b0;
                        delay_cnt  <= 0;
                        state      <= ST_CS_SETUP;
                    end
                end

                // Figure 5：CS 下降后 MSB 有效，SCLK 空闲为高。
                ST_CS_SETUP: begin
                    if (delay_cnt == CS_SETUP_CLKS - 1) begin
                        o_adc_sclk <= 1'b0;
                        delay_cnt  <= 0;
                        state      <= ST_SCLK_LOW;
                    end else begin
                        delay_cnt <= delay_cnt + 1'b1;
                    end
                end

                // 在低半周期的倒数第二拍采样，随后才产生 SCLK 上升沿。
                // 默认 100MHz/25MHz：距前一上升沿 30ns，距下一上升沿 10ns。
                // SCLK_HALF_CLKS 必须 >= 2；改变系统时钟时需重新核对 IO 时序。
                ST_SCLK_LOW: begin
                    if (delay_cnt == SCLK_HALF_CLKS - 2) begin
                        shift_a <= {shift_a[14:0], i_adc_dout[0]};
                        shift_b <= {shift_b[14:0], i_adc_dout[1]};
                        shift_c <= {shift_c[14:0], i_adc_dout[2]};
                        shift_d <= {shift_d[14:0], i_adc_dout[3]};
                    end
                    if (delay_cnt == SCLK_HALF_CLKS - 1) begin
                        o_adc_sclk <= 1'b1;
                        delay_cnt  <= 0;
                        state      <= ST_SCLK_HIGH;
                    end else begin
                        delay_cnt <= delay_cnt + 1'b1;
                    end
                end

                ST_SCLK_HIGH: begin
                    if (delay_cnt == SCLK_HALF_CLKS - 1) begin
                        delay_cnt <= 0;
                        if (bit_cnt == 4'd15) begin
                            o_adc_cs_n <= 1'b1;
                            if (!frame_cnt) begin
                                frame0_a  <= shift_a;
                                frame0_b  <= shift_b;
                                frame0_c  <= shift_c;
                                frame0_d  <= shift_d;
                                frame_cnt <= 1'b1;
                                state     <= ST_CS_GAP;
                            end else begin
                                // Table 4：第一帧 A/B/C/D=1/5/3/7，
                                // 第二帧 A/B/C/D=2/6/4/8。
                                o_ch1_data   <= frame0_a;
                                o_ch2_data   <= shift_a;
                                o_ch3_data   <= frame0_c;
                                o_ch4_data   <= shift_c;
                                o_ch5_data   <= frame0_b;
                                o_ch6_data   <= shift_b;
                                o_ch7_data   <= frame0_d;
                                o_ch8_data   <= shift_d;
                                o_data_valid <= 1'b1;
                                state        <= ST_IDLE;
                            end
                        end else begin
                            bit_cnt    <= bit_cnt + 1'b1;
                            o_adc_sclk <= 1'b0;
                            state      <= ST_SCLK_LOW;
                        end
                    end else begin
                        delay_cnt <= delay_cnt + 1'b1;
                    end
                end

                ST_CS_GAP: begin
                    if (delay_cnt == CS_GAP_CLKS - 1) begin
                        o_adc_cs_n <= 1'b0;
                        bit_cnt    <= 0;
                        delay_cnt  <= 0;
                        state      <= ST_CS_SETUP;
                    end else begin
                        delay_cnt <= delay_cnt + 1'b1;
                    end
                end

                default: begin
                    state        <= ST_RESET;
                    reset_cnt    <= 0;
                    o_adc_reset  <= 1'b0;
                    o_adc_convst <= 1'b1;
                    o_adc_cs_n   <= 1'b1;
                    o_adc_sclk   <= 1'b1;
                end
            endcase
        end
    end

endmodule
