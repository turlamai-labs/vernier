# Vernier

**agent 原生、不绑定任何一家的 XCP 在线标定工作台——通过 A2L 描述读懂 ECU，在工作页上改值、核对、烧写。**

[English](README.md) · **简体中文**

[![CI](https://github.com/turlamai-labs/vernier/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/vernier/actions/workflows/ci.yml) [![Racket](https://img.shields.io/badge/Racket-9F1D20?logo=racket&logoColor=white)](https://racket-lang.org/) [![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

> **开发预览——首个闭环已可运行。** P0 引擎已落地并通过 CI：A2L 解析（测量量、标定量、轴、记录布局、计算方法）、ASAM XCP 命令编解码、主站客户端、带标定页与 DAQ 数据流的虚拟 ECU，以及跑在真实路由之上的工作台窗口（描述导航、实时测量表、标量 / 曲线 / Map 表编辑器、带烧写、恢复和校验和的页操作条）。首启验收在真实 WebView 中无点击运行（`verify.rkt`）。尚未发布安装包；真实 ECU 传输、CLI/MCP agent 面与发布管线随下面的分期落地。

## 为什么做 Vernier？

在线标定长期属于封闭的席位授权工具链，自动化入口是一门私有脚本方言。开放生态有协议规范和描述格式——ASAM MCD-1 XCP、ASAM MCD-2 MC（A2L）——却没有一个工程师（或 agent）能整天坐在里面的工作台。Vernier 的判断：

- **描述文件是正本。** A2L 文件说明 ECU 里有什么、怎么显示；Vernier 解析它，工作台里的每个数字都由此推导，并经 ECU 自己的公式和表格换算。
- **agent 原生，不是给 agent 做样子。** headless CLI 与 MCP 服务器驱动和桌面工作台同一个 Racket 引擎：确定性 JSON、退出码不撒谎、有界的失败证据。内置虚拟 ECU 让整个闭环无需台架硬件即可运行，CI 也能跑。
- **标定是一套流程，不是一个输入框。** 值先改在内存中的工作页；参考页保存 ECU 启动时的值；Flash 保存掉电不丢的值。烧写、恢复和校验和比对让每一步都可验证。
- **Racket + C。** 领域逻辑在纯 Racket 中（XCP 编解码逐字节精确、无 FFI）；平台传输在需要时经薄而可审计的 C 壳接入厂商驱动。

## 状态

| 阶段 | 范围 | 状态 |
| --- | --- | --- |
| P0 | 引擎：A2L 解析、值转换、XCP 编解码 + 主站、虚拟 ECU（DAQ / 标定页 / 页复制）、会话、Glaze 路由、工作台首屏、验收脚本 | 完成 |
| P1 | 传输与自动化：XCP on UDP/TCP、headless CLI、MCP stdio 服务器 | 进行中——CLI 与 MCP 面已可用；XCP on UDP 与 TCP 已接入（主端与虚拟从站，`ecu_connect` / `vernier_ecu_connect` 带 `transport` 参数）；下一步是真实 A2L 语料回归 |
| P2 | 标定文件：PAR / DCM / HEX 读写、XCP 编程（Flash 擦写）、比较与合并 | 待办 |
| P3 | 测量文件：MDF 4.x 写出、离线回放、DAQ 配置文件 | 待办 |

声明平台：Linux、macOS、Windows。三平台共享虚拟 ECU 的无硬件路径。支持矩阵只由实测证据扩行，从不按愿景扩行。

## 安装

尚未发布安装包。从源码构建运行（先装 Racket，再装 glaze）：

```bash
git clone https://github.com/turlamai-labs/vernier.git
cd vernier
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/glaze.git#37a150db71407fbe9835142b34ae7930b5a9dda9
raco make main.rkt
racket main.rkt
```

### 更新

每个版本都会随 GitHub Release 发布一份签名的更新清单（`update-manifest.json`，挂在 latest 版本的资产里）。工作台通过 HTTPS 拉取清单，用内置在程序里的公钥校验 Ed25519 签名，按本机的安装包格式（Windows 选 MSI、macOS 选 DMG、Linux 选 `tar.gz`）挑选对应的安装包，再经 Waybill 下载并核对签名里写明的尺寸与 SHA-256。没有用户确认不会安装任何东西。入口是标题栏的“关于 Vernier…”：显示版本号，打开时检查更新，有新版本时可下载，下载完成后给出安装包路径，由用户运行安装。macOS 安装包经 Developer ID 签名并公证，首次启动不会被 Gatekeeper 拦下。签名私钥只存在于发布流水线的 secret 中；密钥缺失或不配对时，发布在构建之前就会被拒绝。

窗口启动时自带一个合成演示 ECU（`examples/demo.a2l`），首启就有内容可看：勾选测量量开始采集，打开标定量进行编辑，改一下增益，看计算出的扭矩随之变化。

无界面模式：每个进程执行一个操作，与 MCP 服务共用同一张操作表（`app/operations.rkt`）。stdout 输出 JSON；退出码 0 表示成功，1 表示操作出错（错误 JSON 照常输出），2 表示用法错误。`racket app/cli.rkt --help` 列出全部操作及其参数：

```bash
racket app/cli.rkt a2l_demo
racket app/cli.rkt characteristic_write name=Demo.gain value=2.0
racket app/cli.rkt cal_checksum name=Demo.gain page=work
racket app/cli.rkt daq_start names=Demo.rpm,Demo.torque prescaler=10
racket app/cli.rkt daq_poll
```

MCP 客户端通过 stdio 连接 `racket app/mcp.rkt`；工具由同一张操作表生成，与命令行不会脱节。

连接真实 ECU 走 XCP on Ethernet（ASAM XCP on Ethernet 的帧格式：每个包前面带 LEN/CTR/FILL 四字节头）。支持两种传输方式：UDP（`transport=udp`，默认；一个数据报就是一个 XCP 包，CTR 用来计数、发现丢包）和 TCP（`transport=tcp`；按字节流在每个包的 LEN 处切包，CTR 固定为 0）。`ecu_connect` 保留当前已加载的描述文件（或用 `path` 打开指定的），把主端从虚拟 ECU 切到真实 ECU；`ecu_disconnect` 切回进程内的演示 ECU：

```bash
racket app/cli.rkt ecu_connect host=192.168.1.10 port=5555 transport=udp
racket app/cli.rkt ecu_connect path=/path/to/ecu.a2l host=192.168.1.10 port=5555 transport=tcp
racket app/cli.rkt ecu_disconnect
```

ECU 不应答时返回 `err-xcp`（UDP 是 connect 超时；TCP 连接被拒绝时附带 `connect` 细节），退出码非零；传输方式填错返回 `err-transport-target`。工作台里点标题栏的“连接 ECU…”，填传输方式（UDP 或 TCP）、主机和端口即可；连上后标题栏显示当前 ECU，对话框里的“断开”切回内置的虚拟 ECU。对话框走的是同样的路由（`POST api/ecu/connect`、`POST api/ecu/disconnect`）。

## 文档语言

公开文档默认英文；完整的中文用户路径见 `*.zh-CN.md`，两边互链。

## 许可证

AGPL-3.0——见 [LICENSE](LICENSE)。
