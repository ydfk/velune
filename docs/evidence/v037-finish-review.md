# v0.37 原生编辑与更新完成审阅

2026-12-12。fresh-role handoff：profile_revision_finish_reviewer。独立审阅先读取八张原始 iPhone 截图，再核对方向合同、源码与失败证据。主线程已结束两轮自行检查；之后只处理审阅列出的修正。

## persistence

PRODUCT.md、DESIGN.md 与六块方向合同存在，沿用既有原生世界；本阶段为 prescribed code-led 局部扩展，没有 seed/comp 或产品位图。Mac 视觉保持单独待验收。审阅范围为 iPhone 配置原文编辑/订阅更新，不是整个项目。

## fidelity

TYPE、MATERIAL、GROUND 均为 match：SF 语义控件、等宽 YAML、原生 grouped Form、开关、导航、系统玻璃和语义浅/深色底、玉色交互。最大字号自然换行与纵向滚动属于 adaptation。资源入口、严格默认/显式延后、订阅保存/304 和取消后重新读取的状态区分符合合同。

键盘完成行为为 contradicted：确认批次两个失败层级显示六个实际 Done 按钮，占据 658 点宽工具栏，超过 430 点视口；不是同一按钮的重复包装。完整本地保存和源冲突旅程仍为 missing，早期已执行部分步骤的截图不能抵消用例失败。

## ceiling

当前原生呈现投入已足够。余下是单一键盘拥有者与完整本地旅程证据；不增加装饰、玻璃或自定义字体。

## material_fixes

1. FORM / working controls：键盘工具栏置于 Form 重复 Section/行结构之外的稳定单一拥有者。普通和最大字号均只有一个屏内“完成编辑”，收起对应编辑器焦点；保留测试唯一性要求。
2. STORY / acceptance：补齐严格本地保存失败 → 显式延后保存 → 重开原文 → 缺资源状态，以及外部源变化 → 禁止提交且保留草稿 → 重读确认 → 取消保留 → 确认加载实际新源。若该旅程仍出现可达性障碍，只修复已证明的障碍再返回 verdict。

初次 disposition: **fix**。已按指定范围把 FocusState 和键盘工具栏移到 ProfileDetailView 的 Form，Section 仅接收焦点绑定；增加普通字号唯一且可点击的断言及最大字号本地键盘场景。针对性原生补测 3/0/0 通过后，同一审阅者在限定 verdict 中将两项均评为 resolved，disposition 为 ship，仅覆盖两个所评分修正。

## keep

保留严格默认、显式延后、未保存草稿、真实取消/304 文案、可选择 YAML、语义原生控件和无上限 Dynamic Type。网页 detector 未运行，因为本阶段为原生 SwiftUI；无 Mac 截图、真实 TUN、真实订阅网络或跨设备 CloudKit 结论。

## 最终修正 verdict

普通和最大字号截图各只有一个可见“完成编辑”，唯一性及可点击断言通过，最大字号后续截图确认键盘已收起。工具栏属于详情 Form。完整本地旅程已验证重开原文及两份缺失输入；冲突旅程已验证禁止提交、保留草稿、取消仍保留和确认加载实际新源。审阅者未发现所评分修正中的可见回归。

最终目标批次为 3/0/0；此前确认批次另五项通过，八个不同场景分批通过，不能写为一批整组 8/0/0。fresh documenter 仅向 DESIGN.md 指定边界增加一段，既有文字与 sidecar 保留。原始结果与十四张原图来源见[机器记录](p3-profile-revision-operations.json)。
