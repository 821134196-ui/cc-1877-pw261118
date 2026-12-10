// -----------------------------------------------------------------------------
// tb_status_snapshot.v -- status_snapshot 自检 testbench(无需真实总线外设)
//
// 工况(按交付要求):
//  * 状态字选用上下半字互不相同的值(A=AAAA_1111、B=BBBB_2222 ...),
//    一旦高低半字撕裂,拼出的字必然对不上参照;
//  * 读 #1 返回低半字后停收高半字(背压),期间以最大速率(每拍一次)连续
//    写入新版本,并发出且接收第二笔读(第二份镜像);
//  * 两份镜像占满时再发第三笔请求,必须等待(rd_accept 为 0);
//  * 解除背压:读 #1 的高半字必须仍是旧快照的高半字(完整返回);读 #2 必
//    须返回其被接受时锁定的值;最后一笔读返回最后写入的值(并行写入生效);
//  * 参照值 = 请求被接受时刻的实时状态;读回字由数据握手逐拍合成;
//    镜像数量(mirror_level)每拍与参考模型比对,且不得超过 2;
//  * 覆盖:更新/读返回/新写同拍、push 与 pop 同拍、两镜像同占、背压停收、
//    请求等待、空载首响应 <= 3 拍。
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_status_snapshot;

    localparam STATUS_W = 32;
    localparam BUS_W    = 16;

    reg                 clk;
    reg                 rst_n;
    reg                 wr_en;
    reg  [STATUS_W-1:0] wr_data;
    reg                 rd_req;
    wire                rd_accept;
    wire                rd_valid;
    reg                 rd_ready;
    wire [BUS_W-1:0]    rd_data;
    wire                rd_last;
    wire [1:0]          mirror_level;

    status_snapshot #(
        .STATUS_W (STATUS_W),
        .BUS_W    (BUS_W)
    ) dut (
        .clk          (clk),
        .rst_n        (rst_n),
        .wr_en        (wr_en),
        .wr_data      (wr_data),
        .rd_req       (rd_req),
        .rd_accept    (rd_accept),
        .rd_valid     (rd_valid),
        .rd_ready     (rd_ready),
        .rd_data      (rd_data),
        .rd_last      (rd_last),
        .mirror_level (mirror_level)
    );

    initial clk = 1'b0;
    always #5 clk = ~clk;   // 100 MHz

    integer errors;
    integer checks;

    // ------------------------------------------------ 参考模型 --------
    reg [STATUS_W-1:0] model_live;      // 实时状态
    reg [STATUS_W-1:0] exp_q [0:7];     // 期望快照队列(请求顺序)
    integer exp_wr;                     // 队尾
    integer exp_rd;                     // 队首
    integer outstanding;                // 占用镜像数(mirror_level 的模型)
    reg [BUS_W-1:0] got_lo;             // 已从握手收到的低半字
    reg             exp_beat;           // 0: 期待低半字; 1: 期待高半字

    wire tb_push = rd_req & rd_accept;
    wire tb_take = rd_valid & rd_ready;
    wire tb_pop  = tb_take & rd_last;

    // 由握手合成的完整读回字(高半字拍有效)
    wire [STATUS_W-1:0] reassembled = {rd_data, got_lo};

    // ------------------------------------------------ 覆盖标志 --------
    reg cov_wr_beat;    // 写更新与读返回同拍
    reg cov_wr_push;    // 写更新与请求接受同拍
    reg cov_push_pop;   // 请求接受与镜像释放同拍
    reg cov_full;       // 两份镜像同时占用
    reg cov_stall;      // 背压停收(rd_valid & ~rd_ready)
    reg cov_req_stall;  // 读请求因镜像占满而等待

    // 空载首响应延迟监测
    reg     awaiting_first;
    integer lat_cnt;

    `define CHECK(cond, msg) \
        if (!(cond)) begin \
            errors = errors + 1; \
            $display("ERROR @%0t: %s", $time, msg); \
        end else begin \
            checks = checks + 1; \
        end

    // ------------------------------------------------ 每拍检查器 ------
    always @(posedge clk) begin
        if (!rst_n) begin
            model_live     <= {STATUS_W{1'b0}};
            exp_wr         <= 0;
            exp_rd         <= 0;
            outstanding    <= 0;
            got_lo         <= {BUS_W{1'b0}};
            exp_beat       <= 1'b0;
            cov_wr_beat    <= 1'b0;
            cov_wr_push    <= 1'b0;
            cov_push_pop   <= 1'b0;
            cov_full       <= 1'b0;
            cov_stall      <= 1'b0;
            cov_req_stall  <= 1'b0;
            awaiting_first <= 1'b0;
            lat_cnt        <= 0;
        end else begin
            // ---- 资源上限:镜像数不超过 2,且与 DUT 计数逐拍一致 ----
            `CHECK(outstanding <= 2, "snapshot mirrors exceed two")
            `CHECK(mirror_level == outstanding, "mirror_level != model count")
            `CHECK(rd_accept == (outstanding < 2), "rd_accept != (mirrors < 2)")
            if (mirror_level == 2) cov_full <= 1'b1;

            // ---- 请求只允许在镜像占满时等待 ----
            if (rd_req && !rd_accept) begin
                cov_req_stall <= 1'b1;
                `CHECK(outstanding == 2, "read request stalled with a free mirror")
            end

            // ---- 覆盖收集 ----
            if (wr_en && tb_take)  cov_wr_beat  <= 1'b1;
            if (wr_en && tb_push)  cov_wr_push  <= 1'b1;
            if (tb_push && tb_pop) cov_push_pop <= 1'b1;
            if (rd_valid && !rd_ready) begin
                cov_stall <= 1'b1;
                // 停收期间总线上的半字必须保持为冻结快照的内容
                if (exp_beat)
                    `CHECK(rd_data == exp_q[exp_rd][STATUS_W-1:BUS_W],
                           "stalled high half != frozen snapshot")
                else
                    `CHECK(rd_data == exp_q[exp_rd][BUS_W-1:0],
                           "stalled low half != frozen snapshot")
            end

            // ---- 请求被接受:以该时刻的实时状态为参照锁定期望快照 ----
            if (tb_push) begin
                exp_q[exp_wr] <= model_live;
                exp_wr        <= exp_wr + 1;
            end

            // ---- 实时状态模型跟随配置写 ----
            if (wr_en)
                model_live <= wr_data;

            // ---- 镜像占用计数模型 ----
            case ({tb_push, tb_pop})
                2'b10:   outstanding <= outstanding + 1;
                2'b01:   outstanding <= outstanding - 1;
                default: outstanding <= outstanding;
            endcase

            // ---- 从数据握手合成读回字并逐拍比对 ----
            if (tb_take) begin
                if (!exp_beat) begin
                    `CHECK(!rd_last, "rd_last asserted on low-half beat")
                    `CHECK(rd_data == exp_q[exp_rd][BUS_W-1:0],
                           "low half != snapshot at acceptance")
                    got_lo   <= rd_data;
                    exp_beat <= 1'b1;
                end else begin
                    `CHECK(rd_last, "rd_last missing on high-half beat")
                    `CHECK(rd_data == exp_q[exp_rd][STATUS_W-1:BUS_W],
                           "high half != snapshot at acceptance")
                    `CHECK(reassembled == exp_q[exp_rd],
                           "reassembled word != snapshot at acceptance")
                    exp_beat <= 1'b0;
                    exp_rd   <= exp_rd + 1;
                end
            end

            // ---- 空载首响应 <= 3 拍 ----
            if (awaiting_first) begin
                if (rd_valid) begin
                    `CHECK(lat_cnt + 1 <= 3, "idle first response later than 3 cycles")
                    awaiting_first <= 1'b0;
                end else begin
                    lat_cnt <= lat_cnt + 1;
                end
            end
            if (tb_push && (outstanding == 0) && !awaiting_first) begin
                awaiting_first <= 1'b1;
                lat_cnt        <= 0;
            end
        end
    end

    // ------------------------------------------------ 激励任务 --------
    task bus_write;                 // 一拍配置写
        input [STATUS_W-1:0] v;
        begin
            wr_en   = 1'b1;
            wr_data = v;
            @(negedge clk);
            wr_en   = 1'b0;
        end
    endtask

    task read_req_pulse;            // 一拍读请求(前提:有空闲镜像)
        begin
            rd_req = 1'b1;
            @(negedge clk);
            rd_req = 1'b0;
        end
    endtask

    // ------------------------------------------------ 主激励 ----------
    initial begin
        $dumpfile("tb_status_snapshot.vcd");
        $dumpvars(0, tb_status_snapshot);

        errors   = 0;
        checks   = 0;
        wr_en    = 1'b0;
        wr_data  = {STATUS_W{1'b0}};
        rd_req   = 1'b0;
        rd_ready = 1'b0;
        rst_n    = 1'b0;

        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // -------------------------------------------- 阶段 1 ----------
        // 空载读:检查首响应 <= 3 拍、基本返回路径
        bus_write(32'hA5A5_3C3C);
        rd_ready = 1'b1;
        read_req_pulse;
        repeat (4) @(negedge clk);
        `CHECK(outstanding == 0, "phase 1: mirrors not drained")
        rd_ready = 1'b0;

        // -------------------------------------------- 阶段 2 ----------
        // 撕裂读应力:锁定 A,取走低半字后停收高半字;停收期间最大速率
        // 连续写入新版本,并接收第二笔读(两份镜像同时占用)。
        bus_write(32'hAAAA_1111);           // A:上下半字互不相同
        rd_ready = 1'b1;
        rd_req   = 1'b1;
        @(negedge clk);                     // 读 #1 被接受,快照 = A
        rd_req = 1'b0;
        @(posedge clk);                     // 低半字 16'h1111 被取走
        @(negedge clk);
        rd_ready = 1'b0;                    // 停收高半字(背压)

        wr_en = 1'b1; wr_data = 32'hBBBB_2222;      // B,最大更新速率开始
        @(negedge clk);
        wr_data = 32'hCCCC_3333;                    // C
        rd_req  = 1'b1;                             // 读 #2 请求
        @(negedge clk);                     // 读 #2 被接受,快照 = B(第二份镜像)
        rd_req  = 1'b0;
        wr_data = 32'hDDDD_4444;                    // D
        @(negedge clk);
        wr_data = 32'hEEEE_5555;                    // E
        rd_req  = 1'b1;                             // 第三笔请求:必须等待
        @(negedge clk);
        rd_req  = 1'b0;
        wr_data = 32'hFFFF_6666;                    // F
        @(negedge clk);
        wr_en = 1'b0;

        // 停收期间:高半字必须仍是旧快照 A 的高半字,两份镜像占用
        `CHECK(rd_valid == 1'b1, "stalled read lost its valid beat")
        `CHECK(rd_data == 16'hAAAA, "stalled high half corrupted by parallel writes")
        `CHECK(rd_last == 1'b1, "stalled beat lost rd_last")
        `CHECK(mirror_level == 2, "expected two mirrors occupied during stall")

        // 解除背压,同时继续写:制造"更新、读返回、新写同拍"
        wr_en = 1'b1; wr_data = 32'h1234_5678;      // G
        rd_ready = 1'b1;
        @(negedge clk);                     // A 的高半字返回 + G 写入(同拍)
        wr_data = 32'h0F0F_7878;                    // H
        @(negedge clk);                     // B 的低半字返回 + H 写入(同拍)
        wr_en = 1'b0;
        @(negedge clk);                     // B 的高半字返回
        repeat (2) @(negedge clk);
        `CHECK(outstanding == 0, "phase 2: mirrors not drained")
        rd_ready = 1'b0;

        // -------------------------------------------- 阶段 3 ----------
        // push 与 pop 同拍:旧镜像释放的同一拍接受新请求
        bus_write(32'h9999_0000);           // I
        bus_write(32'hCAFE_0001);           // J
        rd_ready = 1'b1;
        rd_req   = 1'b1;
        @(negedge clk);                     // 读 #3 被接受,快照 = J
        rd_req = 1'b0;
        @(posedge clk);                     // J 的低半字被取走
        @(negedge clk);
        rd_req = 1'b1;                      // 读 #4 请求
        @(negedge clk);                     // J 的高半字被取走(pop)且读 #4 被接受(push)
        rd_req = 1'b0;
        repeat (4) @(negedge clk);          // 读 #4 排空
        `CHECK(outstanding == 0, "phase 3: mirrors not drained")
        rd_ready = 1'b0;

        // -------------------------------------------- 阶段 4 ----------
        // 最后一笔读必须返回最后写入的值:并行写入已生效于实时状态
        bus_write(32'h5A5A_C3C3);           // K
        rd_ready = 1'b1;
        read_req_pulse;
        repeat (4) @(negedge clk);
        `CHECK(outstanding == 0, "phase 4: mirrors not drained")

        // -------------------------------------------- 覆盖核对 --------
        `CHECK(cov_wr_beat,   "coverage missing: write and read beat same cycle")
        `CHECK(cov_wr_push,   "coverage missing: write and request accept same cycle")
        `CHECK(cov_push_pop,  "coverage missing: push and pop same cycle")
        `CHECK(cov_full,      "coverage missing: two mirrors occupied")
        `CHECK(cov_stall,     "coverage missing: backpressure stall")
        `CHECK(cov_req_stall, "coverage missing: read request stalled")

        if (errors == 0)
            $display("TEST PASSED (%0d checks)", checks);
        else
            $display("TEST FAILED (%0d errors, %0d checks)", errors, checks);
        $finish;
    end

    // ------------------------------------------------ 看门狗 ----------
    initial begin
        #20000;
        $display("ERROR @%0t: watchdog timeout", $time);
        $finish;
    end

endmodule

`default_nettype wire
