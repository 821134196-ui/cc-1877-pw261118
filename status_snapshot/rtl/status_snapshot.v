// -----------------------------------------------------------------------------
// status_snapshot.v
//
// 状态字宽于外部总线时的防撕裂读状态模块(可综合)。
//
// 问题:状态字 STATUS_W 位宽,总线只有 BUS_W = STATUS_W/2 位宽,一次读要分
// 两拍(先低半字、后高半字)。若低半字读完时状态刚好更新,下一拍就会读到另
// 一版本的高半字,拼出一个从未存在过的"撕裂"字。
//
// 方案:读请求在握手接受(rd_req & rd_accept)的时钟沿,把完整的实时状态字
// 复制进一块快照镜像并冻结;之后的配置写照常并行更新实时状态,但永远改不
// 动已冻结的镜像,因此同一次读的两拍必然属于同一状态版本。
//
// 特性:
//  * 最多两份状态镜像(mirror_level 输出,0..2),按请求顺序 FIFO 返回;
//  * 两份镜像都占用时 rd_accept 拉低,另一读请求可以原地等待,有镜像释放
//    (上一次读的高半字被取走)后即被接受;
//  * 空载首响应:空闲时接受的请求,下一拍即给出 rd_valid(要求 <= 3 拍);
//  * 读侧因背压停收时,已接受的写入仍每拍更新实时状态;
//  * 与请求接受同拍的配置写不进入本次快照,下一拍起对后续快照可见。
//
// 参数约束:STATUS_W == 2*BUS_W(每字恰好两拍)。
// -----------------------------------------------------------------------------
`default_nettype none

module status_snapshot #(
    parameter STATUS_W = 32,
    parameter BUS_W    = 16
) (
    input  wire                 clk,
    input  wire                 rst_n,      // 异步复位,低有效

    // 配置写端口:wr_en 为 1 的每一拍都更新实时状态字
    input  wire                 wr_en,
    input  wire [STATUS_W-1:0]  wr_data,

    // 读请求握手:rd_req & rd_accept 的时钟沿接受请求并锁定快照
    input  wire                 rd_req,
    output wire                 rd_accept,

    // 读数据握手(总线端):先低半字,后高半字(rd_last 标记)
    output wire                 rd_valid,
    input  wire                 rd_ready,
    output wire [BUS_W-1:0]     rd_data,
    output wire                 rd_last,

    // 当前占用的快照镜像数(0、1 或 2),供资源核对
    output wire [1:0]           mirror_level
);

    reg  [STATUS_W-1:0] live;    // 实时状态字
    reg  [STATUS_W-1:0] snap0;   // 快照镜像 0
    reg  [STATUS_W-1:0] snap1;   // 快照镜像 1
    reg                 wr_ptr;  // 下一块待写镜像(2 槽 FIFO)
    reg                 rd_ptr;  // 最老占用镜像
    reg                 beat;    // 0: 总线上是低半字; 1: 高半字
    reg  [1:0]          count;   // 已占用镜像数,0..2

    wire push = rd_req & rd_accept;   // 接受请求,锁定快照
    wire take = rd_valid & rd_ready;  // 总线取走一个半字
    wire pop  = take & rd_last;       // 高半字被取走,释放镜像

    assign rd_accept    = (count != 2'd2);
    assign rd_valid     = (count != 2'd0);
    assign rd_last      = beat;
    assign mirror_level = count;

    wire [STATUS_W-1:0] head = rd_ptr ? snap1 : snap0;
    assign rd_data = beat ? head[STATUS_W-1:BUS_W] : head[BUS_W-1:0];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            live   <= {STATUS_W{1'b0}};
            snap0  <= {STATUS_W{1'b0}};
            snap1  <= {STATUS_W{1'b0}};
            wr_ptr <= 1'b0;
            rd_ptr <= 1'b0;
            beat   <= 1'b0;
            count  <= 2'd0;
        end else begin
            // 实时状态:配置写永远生效,与读侧是否背压无关
            if (wr_en)
                live <= wr_data;

            // 请求被接受:锁定完整状态版本
            if (push) begin
                if (wr_ptr) snap1 <= live;
                else        snap0 <= live;
                wr_ptr <= ~wr_ptr;
            end

            // 半字推进 / 镜像释放
            if (take) begin
                if (rd_last) begin
                    beat   <= 1'b0;
                    rd_ptr <= ~rd_ptr;
                end else begin
                    beat   <= 1'b1;
                end
            end

            // 镜像占用计数(同拍 push+pop 时不变)
            case ({push, pop})
                2'b10:   count <= count + 2'd1;
                2'b01:   count <= count - 2'd1;
                default: count <= count;
            endcase
        end
    end

endmodule

`default_nettype wire
