# 配置错误诊断与原文行定位

v0.38 实施记录，2026-12-12。对应 F11 / P3-04。本阶段已完成模拟器验证与独立审阅指定修正；不代表完整 P3-04 已完成。

## 诊断来源

只在实际校验失败后解释本次不可变原文。新增薄桥接 `VeluneExplainConfigurationFailure` 不改变既有 ABI 或 Mihomo 上游；不保存全局“最后错误”。报告使用 schema 1，包含原文 SHA-256、有限代码、结构类别、可选条目序号和可选位置，输出最多 16 KiB。不输出原文片段、动态名称、地址、认证信息或内核原始错误文本。

YAML 使用实际 yaml/v3 解码器和既有展开检查；解析器只报告行时不编造列。语义定位独立检查可以确认的重复名称、策略组目标/节点资源引用及主规则的目标/规则资源/子规则引用，规则拆分复用固定 Mihomo 的接口；组引用复用实际弱类型解码器，包含全部资源时遵循内核覆盖手写 use 列表的规则，避免把其他错误误定位到已被忽略的引用。位置来自原始 YAML 节点，不使用冻结后重新排序的行号，也不从内核错误字符串猜测引用对象。别名可定位到使用该别名的源条目。其他内核错误明确没有可确认位置；报告不是独立的“配置有效”判定。

Swift 只接受来源摘要一致、schema/代码/类别合法、位置在实际原文范围内的报告；未知字段、越界行列及互相矛盾的字段拒绝。行列使用解析器语义，行定位保留原始 CRLF/CR/LF 与 YAML Unicode 换行，不将 Unicode 标量列混为 UTF-16 偏移。草稿修改按精确 UTF-8 字节判定，视觉等价但编码不同的 Unicode 变更仍会失效旧诊断并形成待保存修改。

## 原生操作

本地失败后可使用“定位到第 N 行”，由原生 [TextSelection](https://developer.apple.com/documentation/SwiftUI/TextSelection) 选择当前草稿对应整行，再由用户修改。编辑器使用可滚动的稳定视口，正文继续遵循 Dynamic Type；键盘全选和完成动作仍由详情 Form 单一拥有。普通输入保留原生选择更新，只有明确提交或重新读取才主动清除选择。定位不自动修改原文，也不自动保存或切换连接。

只有当前本地草稿与诊断摘要一致才保留定位资格。编辑会清除旧定位操作；源变化与取消使对应回执失效。正在取消时，即使不合作的校验器随后返回诊断，界面也在排空后保留取消结果，不发布迟到定位。

订阅导入/更新的诊断标记为“下载的新原文”，失败保留原有版本、ETag、原文和同步待办。它不把下载候选的位置套到仍显示的旧原文，不提供定位旧内容的按钮。未知位置说明“未获得可确认的位置”，不显示猜测的第 1 行或任意字段位置。

## 验证进度

当前完整 Swift 回归 350 项通过；新增格式/位置/来源范围、Unicode 整行范围、下载候选隔离、本地草稿失效和取消优先测试。完整 Go race/vet 通过，包含新增诊断检查及 64 个并发子场景。三种归档已重建，Mac 三个产品与包结构构建通过。

实际 ABI 探针 16 项本地检查已通过，新检查包含正向结果、短缓冲区不写入、空指针拒绝、16 个不同请求摘要、真实语法/引用/未知位置/编码失败及资料保全。两端共六个产品构建与宿主包结构通过，三平台内核归档与当前桥接源码/四份既有补丁的哈希逐项核对一致。

原生首批为 5/2/0：普通字号定位后直接替换整行、实际校验保存和重开通过，下载候选隔离和三个既有回归通过；最大字号输入全选菜单查找失败，无位置场景的输入与预期不一致。集中保留原生选择更新、提供键盘全选并断言输入/替换字节对应的完整字符串后，确认批次为 6/1/0。普通及深色最大字号定位、替换、保存和重开、下载候选隔离、本地严格失败/显式保存、草稿冲突及唯一键盘完成动作通过。

独立审阅确认剩余用例的 YAML `rules: [MATCH,DIRECT]` 实际是两条规则，诊断器正确指出规则错误；只将该夹具改为 `rules: ['MATCH,DIRECT']`，不放宽生产诊断。限定补测 1/0/0 通过，未知协议明确无可确认位置、不输出测试凭据、不显示定位按钮，重开后仍是有效旧原文。七个不同场景分批通过（确认六项加限定补测一项），不宣称单批整组 7/0。

确认批次保留六条布局运行时警告，限定补测仍有一条。实际诊断显示警告在首次点击编辑器时发生；导出的 61 帧调用栈中 60 帧没有符号且地址为 0，唯一应用帧是 `__debug_main_executable_dylib_entry_point`，位置为 VeluneApp.swift:0。无法由该入口归因到布局调用，也没有证明应用传入了负尺寸；仅凭 SwiftUI 日志类别不能断言框架缺陷。原始栈保留，运行时归因待办，不声明无警告验收，也不做猜测性的布局改写。

原始批次见[首批](evidence/v038-first-native-summary.json)、[确认批次](evidence/v038-confirmation-native-summary.json)与[限定补测](evidence/v038-reviewed-native-summary.json)；[实际服务报告](evidence/v038-local-probe.txt)、[布局警告原始栈](evidence/v038-frame-warning.json)、[独立审阅](evidence/v038-finish-review.md)及[完整机器记录](evidence/p3-configuration-diagnostics.json)可分别复查。九张原始截图含一张明确标记的失败夹具，不把它当作未定位通过证据；逐图来源/时间/哈希见[截图清单](evidence/v038-screenshots.json)。

| 场景 | 未修改原图 |
| --- | --- |
| 普通字号 | [诊断](evidence/screenshots/v038-configuration-issues/local-source-issue.png)、[原生整行选择](evidence/screenshots/v038-configuration-issues/local-native-selection.png)、[保存](evidence/screenshots/v038-configuration-issues/local-correction-saved.png) |
| 深色最大字号 | [诊断](evidence/screenshots/v038-configuration-issues/dark-large-source-issue.png)、[原生选择](evidence/screenshots/v038-configuration-issues/dark-large-native-selection.png)、[保存](evidence/screenshots/v038-configuration-issues/dark-large-correction-saved.png) |
| 来源与未知位置 | [下载候选保全](evidence/screenshots/v038-configuration-issues/downloaded-candidate-protection.png)、[未知位置实际补测](evidence/screenshots/v038-configuration-issues/unlocated-core-rejection.png) |

## 边界

不提供全部内核语义错误的精确位置。未知协议参数、DNS 等尚未独立确定的位置保留无位置反馈；嵌套子规则内容、外部资源文件内部错误位置及大配置编辑压力继续待办。真机 TUN、真实订阅网络、Mac 视觉/扩展激活、完整英文/VoiceOver 和跨设备 CloudKit 未由本阶段验证。最终使用说明仍按 P8-06 交付。

执行期间有一次自动审批服务因额度不足未能完成审核，相关界面写入和 iPhone 归档命令未执行。超过服务提示恢复时间并核对文件/进程状态后，经正常审批通道重试成功；没有绕过审批。
