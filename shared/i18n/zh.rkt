#lang racket/base

;; 中文文案。键位稳定；界面以 design/prototype/ 为准。
;; 说明文案是产品资产而不是注释，保持教学质量，与 en.rkt 键位一一对应。

(provide strings)

(define strings
  (hasheq
   ;; ---- 应用 ----
   'app-name "Vernier"
   'tagline "XCP 标定工作台：读得到、改得动、验得清"
   ;; ---- 在线更新（api/app/update-* 各状态的文案）----
   'update-idle "打开“关于”面板时会检查更新。"
   'update-checking "正在检查更新…"
   'update-available "有新版本 Vernier ~a，下载后即可安装。"
   'update-up-to-date "已是最新版本。"
   'update-downloading "正在下载 Vernier ~a…"
   'update-downloaded "Vernier ~a 已下载。运行安装包即可升级，标定文件不受影响。"
   'update-cancelled "更新下载已取消。"
   'update-error "暂时无法验证更新。请检查网络后稍后再试；没有安装任何东西。"
   'action-about "关于 Vernier…"
   'label-version "版本 ~a"
   'action-check-updates "检查更新"
   'action-download-update "下载更新"
   'action-close "关闭"
   'label-installer "安装包：~a"

   ;; ---- 描述文件 ----
   'section-description "ECU 描述"
   'label-description-file "描述文件"
   'label-module "模块"
   'label-count-measurements "测量量"
   'label-count-characteristics "标定量"
   'action-open-a2l "打开 A2L…"
   'action-load-demo "加载演示"
   'note-no-description "尚未加载描述文件。打开一个 A2L 文件，或加载演示。"
   'filter-a2l "ASAM MCD-2 MC 描述文件"
   'dialog-open-a2l "打开 A2L 描述文件"

   ;; ---- ECU 连接 ----
   'action-connect-ecu "连接 ECU…"
   'dialog-connect-title "连接 ECU"
   'dialog-connect-hint "读写将通过 XCP 发到这台 ECU，而不是内置的虚拟 ECU；已加载的描述文件保持不变。"
   'label-transport "传输方式"
   'label-host "主机"
   'label-port "端口"
   'hint-host "例如 192.168.1.10"
   'action-connect "连接"
   'action-disconnect "断开"
   'action-cancel "取消"
   'transport-virtual "虚拟 ECU"
   'transport-remote "通过 XCP 连接的真实 ECU，读写都发到它。"
   'phrase-connected "已通过 ~a 连接到 ECU。"
   'phrase-disconnected "已切回内置的虚拟 ECU。"
   'err-host-missing "请填写 ECU 的主机名或 IP 地址。"
   'err-port "端口必须是 1 到 65535 之间的整数。"

   ;; ---- 页 ----
   'label-page "页"
   'page-work "工作页"
   'page-reference "参考页"
   'page-flash "Flash"
   'note-page-work "修改写入内存中的工作页，ECU 立即使用这里的值。"
   'note-page-reference "参考页保存 ECU 启动时的值，只能查看。"
   'note-page-flash "Flash 保存掉电不丢的值。把工作页烧写进去才会更新。"
   'action-burn "烧写到 Flash"
   'action-restore "从参考页恢复"
   'phrase-burned "工作页已复制到 Flash。"
   'phrase-restored "工作页已从参考页恢复。"
   'label-checksum "校验"
   'action-checksum "核对"
   'note-checksum-none "尚未核对。"
   'note-checksum-ok "Flash 与工作页一致。"
   'note-checksum-differs "Flash 与工作页不一致，烧写后才会保存。"

   ;; ---- 测量量 ----
   'section-measurements "测量量"
   'label-name "名称"
   'label-value "值"
   'label-unit "单位"
   'label-address "地址"
   'label-type "类型"
   'label-description "描述"
   'action-start-daq "开始测量"
   'action-stop-daq "停止"
   'phrase-daq-running "正在每 ~a ms 采集 ~a 个信号。"
   'phrase-daq-stopped "测量已停止。"
   'note-no-measurements "当前描述里没有测量量。"
   'note-select-measurements "勾选要测量的信号，然后开始。"
   'label-selected "已选 ~a 个"

   ;; ---- 标定量 ----
   'section-characteristics "标定量"
   'note-select-characteristic "在左侧导航里选一个标定量进行编辑。"
   'label-raw "原始值"
   'label-physical "物理值"
   'action-write "写入"
   'action-read "读取"
   'phrase-written "已写入 ~a 个值。"
   'note-write-hint "填写物理值，旁边显示对应的原始值；表格按原始值写入。"
   'note-curve-axis "轴点"
   'label-row "第 ~a 行"
   'label-col "第 ~a 列"
   'err-value-count "数值个数与这个标定量的尺寸不符。"

   ;; ---- 错误 ----
   'err-unknown-measurement "当前描述里没有这个测量量。"
   'err-unknown-characteristic "当前描述里没有这个标定量。"
   'err-page-unknown "ECU 上不存在这个页。"
   'err-daq-empty "至少选择一个测量量才能开始。"
   'err-file-missing "描述文件不存在。"
   'err-transport-target "ECU 地址需要主机名、端口号和传输方式（udp 或 tcp）。"
   'err-no-virtual-ecu "当前连接的是真实 ECU，无法直接读取它的 Flash 内容。"
   'err-xcp "ECU 拒绝了请求：~a"))
