# 已准备规则资源成员浏览

v0.32，2026-12-12。入口为「配置 → 配置详情 → 配置资源 → 规则资源详情 → 查看准备的规则条目」。此阶段在[冻结规则读取底座](FROZEN_RULE_READER.md)上接入原生单页列表、完整条目搜索和 UTF-8 文本分段。不重新定义运行规则列表，也不把准备内容当作正在使用的资源。

## 数据范围

打开时固定资料 ID、源版本、准备快照 ID 和资源标识。读取实际校验缓存中的 inline 冻结数组，保留原始条目顺序与序号。搜索匹配完整文本，预览最多 256 UTF-8 字节；缩短或替代不可见字符会显示提示。完整条目按最多 1024 字节分段，控制/格式字符显式转义；显示当前字节范围并提供上一段/下一段。

列表每次只保留一页，默认 16 项；匹配数与资源总数分别显示。上一页/下一页替换当前页，不把所有成员累积到 UI 内存。返回列表恢复原页与搜索条件；搜索输入改变时立即取消旧请求并清除旧结果，短暂防抖后读取新查询，旧结果不能套到新的输入。空搜索结果与读取失败分开表达。

未准备的资源只提示先准备，没有伪造空成员入口。已准备的内联和外部 YAML/text 规则资源共用读取路径；节点 provider 仍通过已有离线节点目录查看，不把节点认证数据放进此列表。当前准备器不支持的 MRS/Geo 等格式没有借此变成支持。

## 生命周期与失败

`PreparedRuleReadQueue` 为同一准备服务串行执行重型文件校验及 C 读取；等待中的旧请求只保留闭包，最新等待请求接手，不提前加载资源。新请求不替别人取消仍有效的工作，取消由所属调用者传播；即使底层忽略取消，也需等实际任务结束再开始下一次重型读取。

页面控制器同样取消、等待前一次读取结束，并用代次拒绝迟到回执。退出页面或进入后台使所属读取失效；返回前台/页面后核对同一绑定，不主动切换到新的准备快照。完整条目也固定原始索引和预期总字节，翻段不拼入另一个版本。

源被编辑/删除、缓存更新或淘汰后，读取会清除旧列表/文本及读取时间，显示准备记录已变化并要求返回配置资源重新读取。其他失败保留并标明上次成功读取的页/段。取消不制造成功页面，可重新读取；重新读取不下载或发布资源。

此浏览不修改配置、缓存、同步归属、当前节点或运行快照，不调用 provider 热更新、实际匹配或网络测速。规则文本没有加入诊断导出或新的云端载荷。所有输入/回复预算沿用底座；串行化限制同时读取的峰值，不等于已经通过物理设备内存压力验收。

## 原生界面与证据

沿用既有 SF 语义文字、玉色交互、分组表单、原生搜索、导航和系统玻璃栏。深层页面使用 inline 标题，页码/范围与上一页/下一页置于内容前，正文自然换行，不设置 Dynamic Type 上限。

控制器/队列的八项测试覆盖单页替换、搜索原序、返回保留页、文本范围、通用失败保留、源/准备变更清空、错误身份、新搜索清空、退出后迟到结果、等待请求替代及忽略取消任务排空。完整检查通过 283 项 Swift（Tunnel 63、Sync 55、Configuration 165）、Go race/vet、三平台核心库、六个产品和包结构；最终 Mac 构建及实际 iOS 26.5 模拟器服务/C ABI 探针的 14 项检查均通过。完整检查后增加“新搜索立即清空旧结果”的控制器调整，八项控制器/队列测试再次通过。详见[机器记录](evidence/p5-prepared-rule-browser.json)和[实际服务探针](evidence/v032-local-probe.txt)；构建与模拟器不代替真实 TUN、CloudKit、Mac 视觉或完整无障碍验收。

模拟器夹具仅在 DEBUG、合法隔离资料库 UUID 和显式标志下生效：合成下载仍使用实际编译、缓存与 C ABI；版本变化场景真实重新发布缓存；取消场景只在第一次实际读取前提供五秒可取消窗口，不冒充实际 C 调用中断的证据。物理内存、真实联网、跨进程更新、Mac 视觉、完整英文/VoiceOver 与完整 F09/P3-02/P5-03 保持独立待验收。


## 原生验收记录

最终原生批次为 8/0/0：[持久摘要](evidence/v032-final-native-summary.json)。六个成员场景覆盖浅色分页/完整搜索/返回原页、深色最大辅助字号、1332 字节完整条目的第二段尾部、内联单条资源、实际准备缓存重新发布后的失效、未准备入口以及取消后重试；另两项回归检查更新失败保留有效缓存和重开后的完整文件校验值。首批为 7/1/0：最大字号下统计行尚未滚入视口，测试等待超时；仅修正测试滚动/截图判断后整组通过，未修改产品以迎合测试。

14 张最终原始附件的测试、时间、SHA-256 和来源保存在机器记录中，未修改图片。最大字号允许自然滚动，控制、全文尾部和首屏分别拍摄；截图不表示所有字段可同时放进一个视口。成员通用读取失败保留、源删除转场有控制器测试，尚未分别执行原生场景。

| 场景 | 原始截图 |
| --- | --- |
| 单页与下一页 | [首屏](evidence/screenshots/v032-prepared-rules/frozen-members-light-first-page.png)、[第二页](evidence/screenshots/v032-prepared-rules/frozen-members-light-second-page.png) |
| 空搜索 | [没有匹配](evidence/screenshots/v032-prepared-rules/frozen-members-light-search-empty.png) |
| 完整条目尾部 | [浅色](evidence/screenshots/v032-prepared-rules/frozen-full-text-light-tail-viewport.png)、[深色最大字号](evidence/screenshots/v032-prepared-rules/frozen-full-text-dark-large-tail-viewport.png) |
| 深色最大字号 | [首屏](evidence/screenshots/v032-prepared-rules/frozen-members-dark-large-first-viewport.png)、[完整搜索命中](evidence/screenshots/v032-prepared-rules/frozen-members-dark-large-full-search-match.png)、[分段操作](evidence/screenshots/v032-prepared-rules/frozen-full-text-dark-large-controls.png) |
| 版本与取消 | [实际准备版本已替换](evidence/screenshots/v032-prepared-rules/frozen-members-actual-preparation-replaced.png)、[读取前取消](evidence/screenshots/v032-prepared-rules/frozen-members-cancelled-before-read.png) |
| 内联与未准备 | [完整内联条目](evidence/screenshots/v032-prepared-rules/frozen-inline-resource-full-entry.png)、[未准备提示](evidence/screenshots/v032-prepared-rules/frozen-members-unprepared-resource.png) |

最终用户使用说明继续按 P8-06 在完整计划完成后交付；本页为当前实现及验证记录。

独立完成审阅结论为 **ship**、无实质修正，详见[审阅记录](evidence/v032-finish-review.md)；后续 documenter 已仅追加 DESIGN.md 本阶段说明，保留原有设计世界。
