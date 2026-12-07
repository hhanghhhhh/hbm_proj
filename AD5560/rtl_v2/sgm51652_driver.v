`timescale 1ns / 1ps

// SGM51652S8 四路串行采样驱动，OS=0，CONVST A/B 在板上短接。
// 默认 100MHz 系统时钟、约 349.65kSPS、25MHz SCLK，转换完成后读取两帧。
// DOUT[3:0] 定义为 {DOUTD,DOUTC,DOUTB,DOUTA}。
// 两帧收齐后统一更新 8 路原始补码，valid 为单 clk 脉冲，无反压。
// 转换控制与串口读取并行，允许在下一轮 BUSY 高期间继续读上一轮。
// 触发前按最短转换时间检查剩余读数预算，预留 t8；不满足才跳过节拍。
// i_rst_n 释放前 ADC 电源及参考源须稳定；BUSY 卡死时需外部复位。
//
// 采样率及 SCLK 选型计算（OS=0，四路 DOUT，两帧各 16 bit）：
//   Tclk = 1/Fclk，Ts = SAMPLE_PERIOD_CLKS*Tclk，Fs = 1/Ts。
//   Fsclk = Fclk/(2*SCLK_HALF_CLKS)，SCLK_HALF_CLKS >= 2。
//   Tread = [2*(CS_SETUP_CLKS + 32*SCLK_HALF_CLKS) + CS_GAP_CLKS]*Tclk
//         = 32/Fsclk + (2*CS_SETUP_CLKS + CS_GAP_CLKS)*Tclk。
//   Tdone = Tconv_max + Tsync + Tread（CONVST 上升沿至读完的保守预算）。
//   按 BUSY 拉高延迟 40ns、转换时间最大 1150ns 预算 Tconv_max=1190ns；
//   BUSY 同步及状态机延迟按 3*Tclk 估算，必要时增加裕量。
//
//   Tlow = CONVST_LOW_CLKS*Tclk，下一节拍在 Ts-Tlow 时检查是否允许触发。
//   Toverlap = max(MIN_CONV_CLKS - READ_GUARD_CLKS, 0)*Tclk。
//   不重叠：Tdone <= Ts（若要求节拍检查时已读完，则 Tdone <= Ts-Tlow）。
//   允许重叠：Tdone <= Ts-Tlow+Toverlap，且转换 FSM 须在节拍前空闲。
//   选 SCLK：Fsclk >= 32/[Ts-Tlow+Toverlap-Tconv_max-Tsync
//                        -(2*CS_SETUP_CLKS+CS_GAP_CLKS)*Tclk]。
//   分母须为正；不重叠的保守选型将 Toverlap 取 0，分频取整后重新验算。
//
//   示例：Fclk=100MHz，SCLK_HALF_CLKS=2（25MHz），默认 CS 参数：
//   Tread=2*(3+32*2)*10+4*10=1380ns，Tdone=1190+30+1380=2600ns。
//   350k：Ts=2860ns（349.65kSPS），读完至下一 CONVST 尚余 260ns，不重叠。
//   500k：Ts=2000ns，节拍检查时剩余 2600-(2000-50)=650ns，
//         小于 Toverlap=800-50=750ns，数字时序允许重叠，预算余量 100ns。
//
//   上述仅为 RTL 数字时序预算，不代表 ADC 模拟性能或板级时序保证。
//   3.3V 串口按手册 tCYCLE=2.8us 选约 350k；500k 按手册 5V 条件验证。
//   修改 Fclk/Fs 时须重新选取全部周期参数，检查 VDRIVE 对 SCLK、tCYCLE、
//   ADC 采集时间、CS 首位/帧间时序及 DOUT 建立保持时间的限制。
module sgm51652_driver #(
    parameter integer SAMPLE_PERIOD_CLKS = 286,
    parameter integer SCLK_HALF_CLKS     = 2,
    parameter integer CONVST_LOW_CLKS    = 5,
    parameter integer RESET_CLKS         = 10,
    parameter integer CS_SETUP_CLKS      = 3,
    parameter integer CS_GAP_CLKS        = 4,
    parameter integer MIN_CONV_CLKS      = 80,  // tCONV 最小 800ns @100MHz，OS=0
    parameter integer READ_GUARD_CLKS    = 5    // t8 最小 50ns @100MHz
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

    localparam [2:0] ST_CONV_RESET     = 3'd0;
    localparam [2:0] ST_CONV_IDLE      = 3'd1;
    localparam [2:0] ST_CONVST_LOW     = 3'd2;
    localparam [2:0] ST_WAIT_BUSY_HIGH = 3'd3;
    localparam [2:0] ST_WAIT_BUSY_LOW  = 3'd4;

    localparam [2:0] ST_IDLE      = 3'd0;
    localparam [2:0] ST_CS_SETUP  = 3'd1;
    localparam [2:0] ST_SCLK_LOW  = 3'd2;
    localparam [2:0] ST_SCLK_HIGH = 3'd3;
    localparam [2:0] ST_CS_GAP    = 3'd4;

    // 从第一次 CS 拉低至第二次 CS 拉高的固定总周期数。
    localparam integer READ_CLKS = 2 * (CS_SETUP_CLKS + 32 * SCLK_HALF_CLKS)
                                  + CS_GAP_CLKS;
    localparam integer READ_CNT_WIDTH = count_width(READ_CLKS + 1);
    // 下一次转换 busy 拉高时允许的可读时间，下降沿前 50ns 不可读，因此 800ns - 50ns 是可读区间
    localparam integer OVERLAP_BUDGET = (MIN_CONV_CLKS > READ_GUARD_CLKS) ?
                                       MIN_CONV_CLKS - READ_GUARD_CLKS : 0;

    reg [2:0] conv_state;
    reg [2:0] state;
    reg [SHORT_CNT_WIDTH-1:0] convst_cnt;
    reg [READ_CNT_WIDTH-1:0] read_remaining;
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
    wire conv_done = (conv_state == ST_WAIT_BUSY_LOW) && !busy_sync;
    // 不计入 CONVST 低脉冲时间，额外留出保守裕量。
    wire read_safe = (state == ST_IDLE) ||
                     (read_remaining <= OVERLAP_BUDGET);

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
        else if (conv_state == ST_CONV_RESET || sample_tick)
            sample_cnt <= 0;
        else
            sample_cnt <= sample_cnt + 1'b1;
    end

    // 转换控制：只在 ADC 空闲且旧数据能按时读完时接受固定采样节拍。
    // BUSY 高/低握手独立于读数状态机，下一轮转换可与上一轮读取重叠。
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            conv_state   <= ST_CONV_RESET;
            reset_cnt    <= 0;
            convst_cnt   <= 0;
            o_adc_reset  <= 1'b0;
            o_adc_convst <= 1'b1;
        end else begin
            case (conv_state)
                ST_CONV_RESET: begin
                    o_adc_reset <= 1'b1;
                    if (o_adc_reset) begin
                        if (reset_cnt == RESET_CLKS - 1) begin
                            o_adc_reset <= 1'b0;
                            conv_state  <= ST_CONV_IDLE;
                        end else begin
                            reset_cnt <= reset_cnt + 1'b1;
                        end
                    end
                end

                ST_CONV_IDLE: begin
                    if (sample_tick && !busy_sync && read_safe) begin
                        o_adc_convst <= 1'b0;
                        convst_cnt   <= 0;
                        conv_state   <= ST_CONVST_LOW;
                    end
                end

                ST_CONVST_LOW: begin
                    if (convst_cnt == CONVST_LOW_CLKS - 1) begin
                        o_adc_convst <= 1'b1;
                        conv_state   <= ST_WAIT_BUSY_HIGH;
                    end else begin
                        convst_cnt <= convst_cnt + 1'b1;
                    end
                end

                ST_WAIT_BUSY_HIGH: begin
                    if (busy_sync)
                        conv_state <= ST_WAIT_BUSY_LOW;
                end

                ST_WAIT_BUSY_LOW: begin
                    if (conv_done)
                        conv_state <= ST_CONV_IDLE;
                end

                default: conv_state <= ST_CONV_RESET;
            endcase
        end
    end

    // 读取控制：每次转换结束立即启动两帧读取，独立于下一次 CONVST。
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            state        <= ST_IDLE;
            delay_cnt    <= 0;
            bit_cnt      <= 0;
            frame_cnt    <= 1'b0;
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
            read_remaining <= 0;
        end else begin
            o_data_valid <= 1'b0;

            if (read_remaining != 0)
                read_remaining <= read_remaining - 1'b1;

            // 超出约定时序时不发布尚未完成的混合数据。
            // 正常工作由触发前预算保证不会发生覆盖。
            if (conv_done && state != ST_IDLE) begin
                state          <= ST_IDLE;
                o_adc_cs_n     <= 1'b1;
                o_adc_sclk     <= 1'b1;
                read_remaining <= 0;
            end else case (state)
                ST_IDLE: begin
                    if (conv_done) begin
                        o_adc_cs_n     <= 1'b0;
                        bit_cnt        <= 0;
                        frame_cnt      <= 1'b0;
                        delay_cnt      <= 0;
                        read_remaining <= READ_CLKS;
                        state          <= ST_CS_SETUP;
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
                    state          <= ST_IDLE;
                    o_adc_cs_n     <= 1'b1;
                    o_adc_sclk     <= 1'b1;
                    read_remaining <= 0;
                end
            endcase
        end
    end

endmodule
