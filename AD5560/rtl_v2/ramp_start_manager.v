`timescale 1ns/1ps

/*
 * 本板 RAMP_START：CH = BUS * 2 + DEV，11 条 BUS 各挂 2 颗 AD5560。
 * 本模块只发 Ramp Enable 写。多 BUS 可并行移位，公共口每次握手一笔。
 * start 与 start_ready 同拍有效时接收一个 mask；busy 期间由上层保留后续请求。
 * ready_mask 为配置与继电器均已就绪的通道；trip_mask 应包括当拍的新屏蔽。
 * bus_ready 直接接各 Driver 的原始 o_cmd_ready，i_cmd_ready 才是经 sel_id
 * 仲裁后的目标 Driver 握手许可。现有 Driver 接单后离开 IDLE，整笔写完成
 * 才恢复 ready；超时置 bus_fault。排空只观察本批已提交的 BUS。
 * done 为结算完成脉冲，三个结果掩码保留至下一次接单。BUS 故障优先记失败，
 * 未提交时失去通道许可记跳过，已握手的事务按实际 Driver 结果结算。
 */
module ramp_start_manager (
    input  wire        i_clk,
    input  wire        i_rst_n,
    input  wire        i_ramp_start,
    output wire        o_ramp_start_ready,
    input  wire [21:0] i_ramp_mask,
    input  wire [21:0] i_ramp_ready_mask,
    input  wire [21:0] i_ramp_trip_mask,
    output reg         o_ramp_busy,
    output reg         o_ramp_done,
    output reg  [21:0] o_ramp_success_mask,
    output reg  [21:0] o_ramp_skipped_mask,
    output reg  [21:0] o_ramp_failed_mask,

    input  wire [10:0] i_ramp_bus_ready,
    input  wire [10:0] i_ramp_bus_fault,
    output wire        o_cmd_valid,
    input  wire        i_cmd_ready,
    output wire        o_cmd_rw,
    output wire [3:0]  o_cmd_bus_id,
    output wire [3:0]  o_cmd_device_id,
    output wire [6:0]  o_cmd_reg_addr,
    output wire [15:0] o_cmd_wr_data
);

reg [21:0] pending_mask;  // 尚未提交，包含已锁定在公共口的那一笔
reg [21:0] inflight_mask; // 已握手、尚未结算；每条 BUS 最多一位
reg        cmd_valid;
reg [4:0]  cmd_channel;
reg [3:0]  rr_next;

wire [21:0] allowed_mask;
wire [21:0] ready_channels;
wire [21:0] fault_channels;
wire [21:0] eligible_mask;
wire [10:0] bus_selectable;
wire        cmd_allowed;
wire        command_take;
wire [21:0] taken_mask;
wire [21:0] pending_next;
wire [21:0] inflight_next;

assign o_ramp_start_ready = i_rst_n && !o_ramp_busy;
assign allowed_mask = i_ramp_ready_mask & ~i_ramp_trip_mask;
assign eligible_mask = pending_mask & allowed_mask & ~fault_channels;

assign o_cmd_rw        = 1'b0;
assign o_cmd_bus_id    = cmd_channel[4:1];
assign o_cmd_device_id = {3'd0, cmd_channel[0]};
assign o_cmd_reg_addr  = 7'h41;
assign o_cmd_wr_data   = 16'hFFFF;

// 反压期间保持所选通道。仅复位、通道失去许可或 BUS 故障可撤销未握手命令。
assign cmd_allowed = allowed_mask[cmd_channel] && !i_ramp_bus_fault[o_cmd_bus_id];
assign o_cmd_valid = cmd_valid && cmd_allowed && i_rst_n;
assign command_take = o_cmd_valid && i_cmd_ready;
assign taken_mask = command_take ? (22'd1 << cmd_channel) : 22'd0;
assign pending_next = eligible_mask & ~taken_mask;
// 握手当拍只计入在途，不能用握手前的旧 ready 提前报告完成。
assign inflight_next = (inflight_mask & ~ready_channels & ~fault_channels) | taken_mask;

genvar bus_i;
generate
    for (bus_i = 0; bus_i < 11; bus_i = bus_i + 1) begin : gen_bus
        assign ready_channels[bus_i*2 +: 2] = {2{i_ramp_bus_ready[bus_i]}};
        assign fault_channels[bus_i*2 +: 2] = {2{i_ramp_bus_fault[bus_i]}};
        assign bus_selectable[bus_i] = i_ramp_bus_ready[bus_i] &&
                                       (inflight_mask[bus_i*2 +: 2] == 2'b00) &&
                                       (eligible_mask[bus_i*2 +: 2] != 2'b00);
    end
endgenerate

reg pick_valid;
reg [4:0] pick_channel;
reg [4:0] scan_bus;
integer scan_index;

// 从上次提交的下一条 BUS 开始轮询；同 BUS 两路都可发时，DEV0 先发。
always @(*) begin
    pick_valid = 1'b0;
    pick_channel = 5'd0;
    scan_bus = 5'd0;
    for (scan_index = 0; scan_index < 11; scan_index = scan_index + 1) begin
        scan_bus = {1'b0, rr_next} + scan_index[4:0];
        if (scan_bus >= 5'd11)
            scan_bus = scan_bus - 5'd11;
        if (!pick_valid && bus_selectable[scan_bus[3:0]]) begin
            pick_valid = 1'b1;
            pick_channel[4:1] = scan_bus[3:0];
            pick_channel[0] = !eligible_mask[{scan_bus[3:0], 1'b0}];
        end
    end
end

// busy 区分空闲和执行。一次请求的 pending、在途及结果在同一时序块更新。
always @(posedge i_clk or negedge i_rst_n) begin
    if (!i_rst_n) begin
        o_ramp_busy <= 1'b0;
        o_ramp_done <= 1'b0;
        o_ramp_success_mask <= 22'd0;
        o_ramp_skipped_mask <= 22'd0;
        o_ramp_failed_mask <= 22'd0;
        pending_mask <= 22'd0;
        inflight_mask <= 22'd0;
        cmd_valid <= 1'b0;
        cmd_channel <= 5'd0;
        rr_next <= 4'd0;
    end
    else begin
        o_ramp_done <= 1'b0;
        if (!o_ramp_busy) begin
            if (i_ramp_start) begin
                o_ramp_busy <= 1'b1;
                pending_mask <= i_ramp_mask & allowed_mask & ~fault_channels;
                o_ramp_success_mask <= 22'd0;
                o_ramp_skipped_mask <= i_ramp_mask & ~allowed_mask & ~fault_channels;
                o_ramp_failed_mask <= i_ramp_mask & fault_channels;
                rr_next <= 4'd0;
            end
        end
        else begin
            pending_mask <= pending_next;
            inflight_mask <= inflight_next;
            o_ramp_success_mask <= o_ramp_success_mask |
                                   (inflight_mask & ready_channels & ~fault_channels);
            o_ramp_skipped_mask <= o_ramp_skipped_mask |
                                   (pending_mask & ~allowed_mask & ~fault_channels);
            o_ramp_failed_mask <= o_ramp_failed_mask |
                                  ((pending_mask | inflight_mask) & fault_channels);

            if (cmd_valid) begin
                if (!cmd_allowed || command_take)
                    cmd_valid <= 1'b0;
                if (command_take) begin
                    if (o_cmd_bus_id == 4'd10)
                        rr_next <= 4'd0;
                    else
                        rr_next <= o_cmd_bus_id + 4'd1;
                end
            end
            else if (pick_valid) begin
                cmd_valid <= 1'b1;
                cmd_channel <= pick_channel;
            end

            if ((pending_next == 22'd0) && (inflight_next == 22'd0)) begin
                o_ramp_busy <= 1'b0;
                o_ramp_done <= 1'b1;
            end
        end
    end
end

endmodule
