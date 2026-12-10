# status_snapshot — 宽状态字 / 窄总线的防撕裂读模块

状态字(32 bit)宽于外部总线(16 bit),一次读分低、高两个半字返回。若低半
字读完时状态刚好更新,下一拍就会读到另一版本的高半字,拼出从未存在过的
撕裂字。本模块在**读请求被握手接受的时钟沿锁定完整状态版本**(快照),
之后的配置写照常并行更新实时状态,但改不动已冻结的快照,同一次读的两拍
必然属于同一版本。

## 设计要点

- **双镜像 FIFO**:最多两份状态镜像(`mirror_level` 输出 0..2),按请求
  顺序返回。两份都占用时 `rd_accept` 拉低,另一读请求原地等待,旧镜像
  释放(高半字被取走)的同一拍即可接受新请求(push 与 pop 可同拍)。
- **背压不阻塞写**:读侧停收高半字期间,已接受的写入仍每拍更新实时状态
  `live`;总线上保持冻结快照的高半字不变。
- **空载首响应 1 拍**(要求 ≤ 3 拍):空闲时接受的请求,下一拍即给出
  `rd_valid`。
- **同拍语义**:与请求接受同拍的配置写**不**进入本次快照,下一拍起对后
  续快照可见。
- 资源上限:3 × 32 bit 数据寄存器(实时 + 2 镜像)+ 5 bit 控制,综合后
  共 101 个 DFF,无任何锁存器。

## 接口

| 信号 | 方向 | 说明 |
|---|---|---|
| `clk` / `rst_n` | in | 时钟 / 异步复位(低有效) |
| `wr_en`, `wr_data[31:0]` | in | 配置写端口,`wr_en=1` 每拍更新实时状态 |
| `rd_req` / `rd_accept` | in / out | 读请求握手;接受沿锁定完整快照 |
| `rd_valid` / `rd_ready` | out / in | 读数据握手(总线端),先低半字后高半字 |
| `rd_data[15:0]`, `rd_last` | out | 半字数据;`rd_last` 标记高半字 |
| `mirror_level[1:0]` | out | 当前占用镜像数(0..2),供资源核对 |

参数:`STATUS_W`(默认 32)、`BUS_W`(默认 16),约束 `STATUS_W == 2*BUS_W`。

## 目录

```
status_snapshot/
├── rtl/status_snapshot.v      可综合 RTL(状态模块 + 总线端)
├── tb/tb_status_snapshot.v    自检 testbench(无需真实总线外设)
├── synth.ys                   Yosys 综合 + 无锁存器检查脚本
├── sim.bat                    Windows 仿真命令
└── synth.bat                  Windows 综合命令
```

## Windows 下的仿真命令(Icarus Verilog)

```bat
iverilog -g2005 -o tb_status_snapshot.vvp rtl\status_snapshot.v tb\tb_status_snapshot.v
vvp tb_status_snapshot.vvp
```

或直接运行 `sim.bat`。通过标志:输出末尾出现 `TEST PASSED (162 checks)`;
任何不一致会打印 `ERROR @时间: 原因` 并以 `TEST FAILED` 收尾。

## Windows 下的综合命令(Yosys)

```bat
yosys synth.ys
```

或直接运行 `synth.bat`。脚本执行 `proc; opt; check` 后用
`select -assert-none t:$dlatch / t:$adlatch / t:$dlatchsr / t:$sr` 硬性断言
**无锁存器**(存在即非零退出),再经 `synth` 输出资源统计(`stat`)。
PowerShell 中若改用 `yosys -p "..."` 单行形式,注意 `$` 会被 PowerShell
展开,请用单引号或直接使用 `synth.ys`。

## testbench 工况

1. 空载读:检查首响应 ≤ 3 拍与基本返回路径。
2. 撕裂应力:锁定 `AAAA_1111` 后取走低半字即停收高半字;停收期间以最大
   速率(每拍一次)连续写入 `BBBB_2222`…`FFFF_6666`,并接收第二笔读
   (两份镜像同时占用);第三笔请求必须等待。解除背压后继续写入,使
   **更新、读返回、新写同拍**。
3. push 与 pop 同拍:旧镜像释放的同一拍接受新请求。
4. 末笔读返回最后写入值,证明停收期间的并行写入已生效于实时状态。

检查方式:参照值取**请求被接受时刻**的实时状态;读回字由数据握手逐拍
合成(`{高半字, 低半字}`)后与参照比对;`mirror_level` 每拍与参考模型
比对且不得超过 2;停收期间总线上的半字每拍必须等于冻结快照。

## 验证状态

| 项目 | 工具 | 结果 |
|---|---|---|
| 仿真(自检 162 项,含全部覆盖点) | Icarus Verilog 11.0 | **已验证,TEST PASSED** |
| 综合 + 无锁存器断言 + 资源统计 | Yosys 0.23 | **已验证,0 锁存器,101 DFF** |
| Verilator lint | 本机未安装 | 未验证 |

未临时安装任何工具,未使用 Docker / WSL 特定功能;上述命令均为 Windows
原生命令(cmd / PowerShell 均可,路径分隔符两种写法工具都接受)。
