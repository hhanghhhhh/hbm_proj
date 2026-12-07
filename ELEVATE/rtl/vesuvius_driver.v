`timescale 1ns / 1ps

// Vesuvius CPU Port 单芯片寄存器/DAC Memory 读写驱动（Rev.19 P35/P69-P72）。
// CK 持续运行；STB 高有效，RW(1=写)、保留位0、16位地址、16位数据均 LSB first。
// CK_FREQ 要求 10~25MHz，CLK_FREQ 必须为 CK_FREQ 的整数倍，且 CK 高低电平均 >=20ns。
// CK 低电平至少占两个 i_clk 周期，保证下降沿与采样使能分离。
// SDIO 在 CK 下降沿发送，下一上升沿前一个 i_clk 采样；外部顶层实现三态 IO。
// 复位时释放 SDIO，首次请求时接管；FPGA 复位/中断事务后须先复位外部芯片再发请求。
// o_done 在手册规定的 First CK Available for Next Transaction 置位，不表示 DAC 已刷新。
module vesuvius_driver #(
    parameter integer CLK_FREQ = 100_000_000,
    parameter integer CK_FREQ  = 10_000_000
)(
    input  wire        i_clk,
    input  wire        i_rst_n,

    input  wire        i_start,
    input  wire        i_rw,
    input  wire [15:0] i_addr,
    input  wire [15:0] i_wr_data,
    output reg  [15:0] o_rd_data,
    output reg         o_busy,
    output reg         o_done,

    output reg         o_ck,
    output reg         o_stb,
    output reg         o_sdio_o,
    output reg         o_sdio_oe,
    input  wire        i_sdio_i
);

    localparam integer CK_DIV = CLK_FREQ / CK_FREQ;
    localparam integer CK_HIGH = CK_DIV / 2;
    function integer clog2;
        input integer value;
        integer n;
        begin
            n = value - 1;
            clog2 = 0;
            while (n > 0) begin
                n = n >> 1;
                clog2 = clog2 + 1;
            end
        end
    endfunction

    localparam integer PHASE_WIDTH = (CK_DIV > 1) ? clog2(CK_DIV) : 1;

    localparam [1:0] ST_IDLE       = 2'd0;
    localparam [1:0] ST_WAIT_START = 2'd1;
    localparam [1:0] ST_FRAME      = 2'd2;

    reg [PHASE_WIDTH-1:0] ck_phase;
    wire ck_rise_en;
    wire ck_fall_en;
    wire ck_sample_en;

    reg [1:0] state;
    reg       rw;
    reg       memory_read;
    reg [5:0] ck_count;
    reg [33:0] tx_shift;
    reg [15:0] rx_shift;

    wire [5:0] read_first_ck;
    wire [5:0] read_last_ck;
    wire [5:0] tx_last_ck;
    wire [5:0] stb_release_ck;
    wire [5:0] sdio_takeover_ck;
    wire [5:0] next_available_ck;

    assign ck_rise_en   = (ck_phase == CK_DIV - 1);
    assign ck_fall_en   = (ck_phase == CK_HIGH - 1);
    assign ck_sample_en = (ck_phase == CK_DIV - 2);

    // Figure 50 的 CK 编号：STB 拉高后的首个上升沿为 1。
    // Memory Read 比 Register Read 多两个等待周期。
    assign read_first_ck     = memory_read ? 6'd23 : 6'd21;
    assign read_last_ck      = memory_read ? 6'd38 : 6'd36;
    assign tx_last_ck        = rw ? 6'd34 : 6'd18;
    assign stb_release_ck    = rw ? 6'd35 : (memory_read ? 6'd39 : 6'd37);
    // 写事务不释放 OE，在最后一位发送完成后将 SDIO 置0。
    assign sdio_takeover_ck  = rw ? 6'd34 : (memory_read ? 6'd40 : 6'd38);
    assign next_available_ck = rw ? 6'd37 : (memory_read ? 6'd42 : 6'd40);

    // CK 与事务状态机独立。奇数分频时高、低电平相差一个 i_clk。
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            ck_phase <= CK_HIGH;
            o_ck     <= 1'b0;
        end else begin
            if (ck_rise_en) begin
                ck_phase <= 0;
                o_ck     <= 1'b1;
            end else begin
                ck_phase <= ck_phase + 1'b1;
                if (ck_fall_en)
                    o_ck <= 1'b0;
            end
        end
    end

    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            state       <= ST_IDLE;
            rw          <= 1'b0;
            memory_read <= 1'b0;
            ck_count    <= 6'd0;
            tx_shift    <= 34'd0;
            rx_shift    <= 16'd0;
            o_rd_data   <= 16'd0;
            o_busy      <= 1'b0;
            o_done      <= 1'b0;
            o_stb       <= 1'b0;
            o_sdio_o    <= 1'b0;
            o_sdio_oe   <= 1'b0;
        end else begin
            o_done <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (i_start) begin
                        rw          <= i_rw;
                        memory_read <= !i_addr[15];
                        tx_shift    <= {i_wr_data, i_addr, 1'b0, i_rw};
                        rx_shift    <= 16'd0;
                        // 初值必须为0：STB拉高后，CK1上升沿前的首次采样使能将计数加到1。
                        ck_count    <= 6'd0;
                        o_busy      <= 1'b1;
                        state       <= ST_WAIT_START;
                    end
                end

                // STB 和 RW 在同一下降沿建立，不发送额外 X 周期。
                ST_WAIT_START: begin
                    if (ck_fall_en) begin
                        o_stb     <= 1'b1;
                        o_sdio_oe <= 1'b1;
                        o_sdio_o  <= tx_shift[0];
                        tx_shift  <= {1'b0, tx_shift[33:1]};
                        state     <= ST_FRAME;
                    end
                end

                ST_FRAME: begin
                    // 先用当前 CK 编号采样，再递增计数，为下一 CK 上升沿准备编号。
                    // 非阻塞赋值保证采样判断使用递增前的 ck_count。
                    // STB 在下降沿拉高，CK1 上升沿前的首次采样使能将计数加到1。
                    if (ck_sample_en) begin
                        ck_count <= ck_count + 1'b1;

                        if (!rw &&
                            ck_count >= read_first_ck && ck_count <= read_last_ck) begin
                            rx_shift <= {i_sdio_i, rx_shift[15:1]};
                        end
                    end

                    // 计数在下一 CK 上升沿前一拍递增，上升沿和下降沿均直接使用手册 CK 编号。
                    if (ck_rise_en) begin
                        if (ck_count == next_available_ck) begin
                            if (!rw)
                                o_rd_data <= rx_shift;

                            o_busy <= 1'b0;
                            o_done <= 1'b1;
                            state  <= ST_IDLE;
                        end
                    end

                    // 读写共用发送、STB 释放及 SDIO 恢复空闲输出逻辑。
                    if (ck_fall_en) begin
                        if (ck_count < tx_last_ck) begin
                            o_sdio_o <= tx_shift[0];
                            tx_shift <= {1'b0, tx_shift[33:1]};
                        end

                        // 仅读事务在地址发送完成后释放 SDIO，写事务始终保持输出。
                        if (!rw && ck_count == tx_last_ck)
                            o_sdio_oe <= 1'b0;

                        if (ck_count == stb_release_ck)
                            o_stb <= 1'b0;

                        if (ck_count == sdio_takeover_ck) begin
                            o_sdio_o  <= 1'b0;
                            o_sdio_oe <= 1'b1;
                        end
                    end
                end

                default: begin
                    state     <= ST_IDLE;
                    o_busy    <= 1'b0;
                    o_stb     <= 1'b0;
                    o_sdio_oe <= 1'b0;
                end
            endcase
        end
    end

endmodule
