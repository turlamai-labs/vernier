# Vernier agent contract

## 家族设计（必读入口）

- 设计/UI 任务先加载 `tlai-product`，必读 `references/policy.md` 与 `references/design-standard.md`（理念、决策规则、UI 验收）。技能缺失时读取 ZCode 真源：macOS/Linux `~/Sync/ZCode/skills/tlai-product/`；Windows `D:/ZCode/skills/tlai-product/`。无法读取须报告规范未核验，不凭记忆跳过。
- 家族规范管共性；本仓现有设计、行为与 token 真源管具体值和产品差异。例外记回原契约，不复制家族规则或新增数值表；已有界面按下一次相关切片渐进对齐。
- 改界面先改原型、落账后实现；按家族 UI 清单与本仓当前技术线的既有门禁验收，原型对照和真实交互证据都要保留；对外宣传使用验收后的实物截图。

Agent-native, vendor-neutral XCP calibration workbench, glaze line. Read the
ECU through its A2L description, change values on a working page, prove them,
burn them. Local by design.

Start with `raco glaze inspect --json`; run `raco glaze schema check --json`
before merging an API change.

| 入口 | 技术栈 | 目录 | 状态 |
|---|---|---|---|
| 桌面（macOS / Windows / Linux） | Glaze 线 + 原生 WebView 宿主 | `main.rkt`、`public/` | 可用 |
| agent 入口（CLI） | Keel 操作表 + `keel/cli` | `app/operations.rkt`、`app/cli.rkt` | 可用 |
| agent 入口（MCP） | 同一张操作表 + `mcp-stdio` | `app/mcp.rkt` | 可用 |

核心用例在 `app/operations.rkt` 的操作表上，CLI 与 MCP 都只是它的适配层；做法见 `tlai-product` 的 `references/policy.md`「核心能力可被 agent 调用」。

## 实现路由（agent 按任务读真源）

- 产品定位、选线、分期与待实测项 = `docs/PRODUCT.md`（立项决策真源）。
- 引擎真源 = `shared/engine/`（`a2l.rkt` 描述解析、`conv.rkt` 值转换、`xcp.rkt` 协议与虚拟 ECU、`session.rkt` 会话、`main.rkt` 路由门面）；引擎 API 契约 = `glaze-schema.json`（改动前跑 schema check）。
- 实现界面以 `design/prototype/` 为准：对照 HTML/CSS 与实物截图验收，不依赖散文复述。
- Token/几何值真源 = `design/prototype/shared.css`；`public/shared.css` 是逐字副本（CI diff 校验）；`design/DESIGN.md` 只记语义名、用途与决策。
- 改界面先改原型再改代码（tlai-product）；动共享层（design/、shared/）先 issue 声明，同 commit 落契约。

## Verification floor

- `raco test tests/engine.rkt` — 引擎单元测试（A2L 解析、转换、XCP 编解码、虚拟 ECU、会话）。
- `raco test tests/operations-test.rkt` — agent 入口契约：操作表、CLI 退出码与 JSON、真实 MCP 握手（成功、失败码、失败证据有界）。
- `raco test shared/engine/updater-test.rkt` — 更新引擎：离线信任链（签名清单验签、key-id 绑定、按安装包格式与 app 组件选包）、feed URL 契约、灰度分桶白名单、HTTPS-only 与失败落 error 状态。
- `raco glaze schema check --json` — API 变更零破坏。
- `raco make main.rkt verify.rkt app/cli.rkt app/mcp.rkt` — 入口与验收脚本可编译。
- 前端文案 `shared/i18n/{en,zh}.rkt` 键位对齐（中英同源），`verify.rkt` 校验两表键集合相等。
- `racket verify.rkt` — 真实 WebView 无点击验收：`index.html?connect=1` 自启 DAQ、`&char=Demo.gain` 打开编辑器、工作页写入→校验不一致→烧写→校验一致的路由级闭环；失败 `exit 1`。

## 常用命令

```bash
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/glaze.git#37a150db71407fbe9835142b34ae7930b5a9dda9
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/keel.git git+https://github.com/turlamai-labs/mcp-stdio.git
raco make main.rkt
raco test tests/engine.rkt tests/operations-test.rkt
racket app/cli.rkt --help   # agent 入口：列出操作表
raco glaze schema check --json
racket verify.rkt
bash scripts/check-release-version.sh
```

## Release and update discipline

- 版本同值：仓库根 `VERSION` + `shared/engine/main.rkt` 的 `app-version` + `CHANGELOG.md` 顶部段；`bash scripts/check-release-version.sh`（tag 传参时校验 tag）进 CI 常跑。发布 = 同值 + annotated tag `v*`，轻量 tag 被 validate 拒绝。
- 更新 feed 是 Ed25519 签名的 `update-manifest.json`（release 资产，`releases/latest/download/`），公钥嵌在 `shared/engine/updater.rkt`、私钥只在 CI secret `UPDATE_ED25519_PRIVATE_KEY_B64`——缺签名密钥或密钥与内嵌公钥不配对时 release.yml 的 validate 阶段拒绝发版（fail-closed）；永不发未签名 feed。
- 更新引擎：`shared/engine/updater.rkt`（glaze/managed-update + Waybill HTTPS 传输，按安装包格式 msi/dmg/tar.gz 精确选包，分桶灰度），路由 `api/app/update-check` / `update-download` / `update-state` 非阻塞，UI 轮询状态；测试 `shared/engine/updater-test.rkt` 进 CI。
- 发版脚本：`scripts/make-update-manifest.sh <tag> <dist>` 签清单，`scripts/verify-update-feed.sh <tag> <dist>` 发布前离线校验（签名、尺寸、SHA-256、三种安装形态齐全、URL 钉在 tag 上）；`scripts/check-release-signing-key.rkt` 校验密钥配对；`scripts/update-keys.sh` 生成密钥对（轮换需先发一版信任新公钥的构建）。
- 发版前置门禁（首个 tag 前逐项销）：应用图标 `assets/icon-512.png`、声明平台实装冒烟。骨架期不 tag。

## Domain rules

- 任何 A2L 描述、标定量、测量量、ECU 内存布局一律合成（synthetic，`examples/demo.a2l`），零公司/项目信息进仓。
- 平台与传输如实声明：三平台共享虚拟 ECU 的无硬件路径；TCP/UDP 传输与真实 ECU 在环证据落地前不写进支持矩阵。
- 失败有据：agent 面输出确定性 JSON，错误带稳定键位（中英同源本地化）；XCP 错误码按 ASAM 命名转写。
- **agent 入口**：agent 能做的事只在 `app/operations.rkt` 的 Keel 操作表里声明，`app/cli.rkt`（`keel/cli`）和 `app/mcp.rkt`（`mcp-stdio`）都从这张表生成。新增 agent 能力先加进操作表，不绕过它写第三个入口。
- 说明文案是产品核心资产，不是注释：教学级质量，中英同源（i18n 键稳定）。
- 引擎单线程：会话只由引擎工作线程触碰，路由与验收脚本经 `engine` 提交工作并带超时等待；请求线程被回收（页面导航中止 fetch）不得留下锁或让 XCP 应答错位。

## 组合定位（Portfolio placement）

本产品是 Automotive 组质量优先的非收费开发项目（组合真源 `PORTFOLIO.md`）：协议正确性、实测证据、开放格式优先，不做商业化工作流。家族分工：Crucible 管烧录，Canal 管总线观测/仿真/诊断，Vernier 是标定与测量（XCP/A2L）的工作台座位。共享协议库按标准包依赖复用，不在本仓内复制。

## Documentation languages

Public default documentation is English; maintain complete Chinese user paths in `*.zh-CN.md`, with reciprocal links. Update both languages when installation, recovery or supported platforms change. API/protocol identifiers and commands remain unchanged; do not maintain a second normative protocol or implementation. Follow the [family language policy](https://github.com/turlamai-labs/turlamai.github.io/blob/main/docs/DOCUMENTATION-LANGUAGES.md). Existing internal notes are not a claim that every document is bilingual.
