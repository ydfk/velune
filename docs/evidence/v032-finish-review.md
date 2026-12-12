# v0.32 原生规则成员浏览完成审阅

2026-12-12；fresh-role handoff：prepared_rules_finish_reviewer。审阅顺序为全部 14 张最终原生附件在前，再核对方向合同、产品/设计记录、SwiftUI 页面、控制器、队列与服务。范围为 iPhone；没有操作模拟器或真实设备。disposition: **ship**；material_fixes: **无**。

## persistence

Pass。PRODUCT.md、方向合同、DESIGN.md 和功能文档均存在，既有设计基线与实现一致。该阶段明确为 code-led Operate 扩展，无 comp、seed 或产品 raster 义务。DESIGN.md 的本阶段专段交由后续 documenter 追加。没有提供独立 QUALITY BAR card 或 critique-reference comp；依据既有原生世界、方向合同、iOS reference 和 craft floor 审阅，不另行声称对缺失输入评分。

## fidelity

- TYPE：match；SF 语义文字、inline 深层标题，完整规则使用等宽正文，最大字号自然换行。
- MATERIAL：match；原生 Form、搜索、导航与系统玻璃栏。
- GROUND：match；语义浅色分组底与深色黑底，玉色承担交互。
- 层级与操作：match；范围与分页位于内容前，完整条目独立分段，返回、重读、取消为原生控件。
- 最大字号首屏：adaptation；说明占据较多首屏，符合不限制 Dynamic Type、通过原生滚动到达分页的方向合同。
- 状态与真实性：match；合成数据明确标记，取消、空搜索、未准备、准备替换及资源失败分别表达；源码核对绑定身份、迟到结果拦截、串行读取与失败保留。

14 张指定截图有效。浅色和深色最大字号尾部完整露出 `token$`，正文终点可滚动至 Tab 栏上方。取消截图仅证明实际读取前取消，不证明 C 调用中断。Mac 视觉、完整英文与 VoiceOver 不在已验证范围。

## ceiling

达到本次 iPhone 原生扩展范围；保留系统层级、语义字号、原生状态和分段阅读。未发现值得增加的装饰或自定义控件。Mac 视觉继续未验证。

## material_fixes

无。

## keep

保留冻结准备内容与运行状态的区分，每次仅一页／一段，以及准备变化后清除旧内容并要求重开的行为。

## 证据边界

[机器记录](p5-prepared-rule-browser.json)保留 283 项 Swift、14 项实际本地服务检查、最终原生 8/0/0，以及首批 7/1/0 的测试滚动失败与更正来源。成员通用读取失败保留和源删除仅有控制器测试；不扩大为原生验证。没有真实 TUN、CloudKit、物理内存压力或 Mac 视觉证据。PNG 原图未修改，逐图来源和 SHA-256 在机器记录中。
