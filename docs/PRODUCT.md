# Vernier 立项决策记录

> 本文件是 Vernier 的立项真源：定位、平台承诺、技术线、取舍、分期与待实测项。行为契约进 `design/DESIGN.md`，API 契约进 `glaze-schema.json`，验证证据进产品 issue。商业化资格以产品总仓 `PORTFOLIO.md` 为准（Automotive 组：质量优先、非收费）。

## 定位

**agent 原生、不绑定任何一家的 XCP 在线标定工作台**：把 ECU 的 A2L 描述读进来，用 XCP 连上 ECU，在线读测量量、改标定量、核对并烧写，最后把结果交给 agent 或人继续处理。

四个闭环：

1. **描述** — 解析 ASAM MCD-2 MC（A2L）文件：测量量、标定量、轴、记录布局、计算方法、转换表与文字表，关键字大小写不敏感，`{}` IF_DATA 嵌套原样保留；
2. **测量** — 在线读取测量量，DAQ 列表按预分频周期采集，带毫秒时间戳；
3. **标定** — 在工作页上改标定量（标量、曲线、Map 表），物理值与原始值双向换算，表格不可逆时按原始值写入；页切换（工作页 / 参考页 / Flash）、烧写、从参考页恢复，用校验和证明 Flash 与工作页是否一致；
4. **自动化** — 以上能力经 headless CLI（确定性 JSON + 退出码不撒谎 + 有界失败证据）与 MCP stdio 暴露；agent 与人使用同一套引擎语义。**不发明第二门私有脚本语言。**

差异化主张（对市场上席位授权的标定工具链与其脚本生态）：

- 描述文件是正本：A2L 进、什么都能读，不依赖厂商私有工程；
- 内置虚拟 ECU：无硬件全链路可跑、CI 可测（agent-native 的地基）；
- 纯 Racket 编解码，不依赖用户机上的外部解释器运行时；
- agent 面与 GUI 同引擎：人看工作台，agent 拿 CLI/MCP，同一套语义。

## 家族边界

| 产品 | 边界 |
| --- | --- |
| FlashPilot | 只管刷写，不做标定 |
| Canal | 总线观测 / 仿真 / 诊断，不做 XCP 标定 |
| **Vernier** | XCP/A2L 在线标定与测量（本产品） |

与 Canal 的衔接（后续切片）：Canal 的总线传输层可作为 Vernier 的 XCP over CAN 传输候选，先查 catalog 无等价物再立项；本轮不引入。

## 声明平台

**Linux + macOS + Windows。**

- 三平台共享：虚拟 ECU + Glaze WebView 工作台的无硬件路径；
- 真实 ECU：XCP on UDP/TCP（ASAM MCD-1 XCP）以太网传输先落地；XCP on CAN / FlexRay 传输后置；
- 支持矩阵只由硬件在环实测证据扩行（issue 里留证据报告）。

## 技术线

- **Racket 引擎**（领域逻辑）：A2L 解析、值转换、XCP 协议主站与虚拟从站、会话、CLI/MCP 面；
- **Glaze 桌面壳**（复杂工作区，家族选型矩阵第 1 行）：系统 WebView + HTML/CSS/JS 单实现三平台；设计质量由家族设计标准兜底；
- **C**：只在需要平台低层或厂商驱动绑定时引入，薄而可审计；
- **Keel**：单宿主阶段不引入；出现第二宿主或多端共享业务类型时再评估；
- 许可证：AGPL-3.0（家族惯例）。

## 取舍

- A2L 版本：按 ASAP2 1.5x / 1.6x / 1.7x 常见块解析，未知块保留在树里不影响已支持的块；IF_DATA（如 CANape / INCA 私有块）不解释；
- 不做测量文件记录（MDF / BLF 写出）进首个切片，排 P3；
- 不做标定量离线文件（PAR / DCM / HEX）导入导出进首个切片，排 P2；
- 真实 ECU 的 Flash 烧写编程（XCP PGM 命令集）排 P2，首个切片用虚拟 ECU 的 COPY_CAL_PAGE 到 Flash 段代表烧写；
- 公开门面自定品类，不提对标物引流（家族纪律）。

## 分期与验收门禁

**产品纪律（北极星）**：在线标定工作台该有的功能矩阵**一个不能少、一项不将就**——对标数十年商业席位工具的完整功能面，再以 agent 原生、开放许可与跨平台实现超越。每个功能以契约测试 + 实测证据收口后才算「有」；未落地的能力在支持矩阵与公开文案里如实缺席，不预支。

| 阶段 | 内容 | 门禁 |
| --- | --- | --- |
| P0（本仓现状） | 骨架：A2L 解析 + 转换 + XCP 编解码 + 虚拟 ECU（DAQ/CAL/PGM 页复制）+ 会话层 + Glaze 路由 + 工作台首屏 + 验收脚本 | `raco test` 全绿 + schema check + `verify.rkt` 在真实 WebView 全部判定通过 |
| P1 传输与自动化 | XCP on UDP/TCP 传输、headless CLI、MCP stdio 服务器 | 对拍虚拟 ECU 的契约测试 +（有硬件时）真实 ECU 在环证据 |
| P2 标定文件 | PAR / DCM / HEX 读写、XCP PGM 编程（擦写 Flash）、标定量比较与合并 | 文件往返测试 + 编程在环证据 |
| P3 测量记录 | MDF 4.x 写出、离线回放、DAQ 配置保存 | MDF 读回对拍 |
| 后置（如实声明，非砍掉） | XCP on CAN / FlexRay、ODX 描述、标定量管理（版本/评审） | 格式规范与硬件/在环证据到位才立项 |

## 待实测项（立项挂账）

1. **Glaze WebView 持续 DAQ 刷新吞吐**——首个验证切片：高预分频（1 ms）下页面轮询与表格刷新的实测上限，结果记入 `design/DESIGN.md` 与 issue；
2. **真实 ECU XCP on UDP 在环**——A2L 地址布局与 ECU 实际内存对齐，页切换与烧写语义核对；
3. **虚拟 ECU 确定性**——Windows 定时器粒度约 15 ms，从站按墙钟补拍逻辑 tick；DAq 帧时间戳可复现性；
4. **XCP over CAN 传输是否复用 Canal 的 canbus 层**——P1 前决策（先查 catalog）。

## 发版门禁清单（首个 tag 前逐项销）

- [ ] `assets/icon-512.png`（macos/windows/linux 三腿都消费）
- [ ] `release.yml` + `shared/engine/updater.rkt`（Ed25519 签名更新 feed）
- [ ] 声明平台实装冒烟（安装、首启、核心旅程、升级/恢复）
