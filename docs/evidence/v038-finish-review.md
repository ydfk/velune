# v0.38 配置诊断与原生定位完成审阅

2026-12-12。fresh-role handoff：configuration_issues_finish_reviewer。审阅者先读自身角色和八张原始确认截图，再检查方向合同、失败用例、生产代码与实际结果。主线程两轮自行 UI QA 后，只处理审阅指定修正。无网页 detector：本阶段是原生 SwiftUI 局部扩展。

## persistence

PRODUCT.md、DESIGN.md 和独立 revision-section 六块合同存在，沿用既有原生世界；code-led Operate，不需要种子或设计 comp。初次审阅时阶段文档仍待结案，因此该项要求实际补齐；主线程更新阶段记录、v0.38 计划和机器记录，fresh documenter 只在 DESIGN.md 指定边界追加一段。

## fidelity

TYPE / MATERIAL / GROUND 为 match：语义 SF、仅 YAML 使用等宽字、原生 grouped Form、选择手柄、键盘、系统玻璃、语义浅深底。源身份 → 编辑 → 失败 → 恢复、普通/最大字号整行定位修正及下载候选隔离符合合同。稳定的 280 点编辑视口在最大字号内换行滚动属于合同要求的 adaptation，未限制 Dynamic Type。

未知位置最初为 missing：实际截图是有效的规则错误定位，不能作为未知协议无位置证据。夹具写成 YAML 两条规则是原因，生产诊断器没有误报。

## ceiling

当前 iPhone 原生呈现已达到本阶段需要，不再增加装饰、字体或玻璃。确认批次六条布局警告来源不明，既有回归也出现，编辑路径只有正的 280 点 frame；VeluneApp.swift:0 不证明应用尺寸计算错误。

## material_fixes

1. 只将未知协议夹具的规则改为单条带引号标量，保留准确输入、无位置、隐私、无定位及重开断言，不放宽生产诊断。限定补测 1/0/0；同一审阅者确认 resolved。
2. 提取警告栈，修正有证据的应用原因，否则明确保留未归因。实际导出 61 帧，60 帧无符号/地址 0，唯一应用帧是入口点而非布局调用。警告仍在；同一审阅者将证据披露判定为 resolved，来源仍未验证，不宣称框架缺陷或无警告 QA。
3. 实际补齐阶段文档、DESIGN.md、v0.38 计划和最终结果。文件实际写入后，同一审阅者确认该项 resolved：结果、夹具修正、历史失败、原图来源、未归因警告及 P3-04/平台边界均准确。

初次 disposition: **fix**。三项均已在同一审阅者限定 verdict 中解决。最终 disposition 为 **ship**，只覆盖所评分修正，不表示整个界面或项目已完成。未在指定范围之外增加布局改动。

## keep

保留精确 SHA 绑定、保守无位置回退、下载源隔离、原生整行选择、无上限 Dynamic Type 和 Form 单一键盘完成拥有者。Mac 视觉、真实 TUN/网络/CloudKit、完整无障碍、语言和所有语义错误位置保持待办。

七个不同场景分批通过：确认六项加限定补测一项，不是单批七项全绿。首批/确认失败及九张原始图（含明确标记失败夹具）均保留，见[机器记录](p3-configuration-diagnostics.json)与[原图清单](v038-screenshots.json)。没有新增产品位图，截图不是产品素材。

## 最终限定 verdict

审阅者确认第三项实际文档修正 resolved，未观察到该修正的回归；三个所评分修正 clear，最终 disposition: **ship**。运行时警告来源保持明确记录的限制，不扩大到完整界面、Mac 视觉或真实系统验收。fresh documenter 仅追加 DESIGN.md 一段，移除该新增段可恢复原有 10,213 字节，未改 sidecar 或重写已有设计。
