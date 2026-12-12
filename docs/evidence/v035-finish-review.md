# v0.35 原生附件操作完成审阅

2026-12-12。fresh-role handoff：local_resources_finish_reviewer；随后由独立的 local_resources_documenter 追加 DESIGN.md 本阶段说明。此记录区分初次完整审阅与后续仅针对列出修正的 verdict。

## persistence

PRODUCT.md、DESIGN.md 和六块方向合同存在。该工作是既有原生配置导航的 prescribed code-led Operate 扩展，不引入新身份、comp、seed 或产品位图。初次审阅先逐张检查六张 iPhone 原始截图，再读合同、原生引用、源码和失败记录；没有操作模拟器或修改产品代码。

## fidelity

TYPE、MATERIAL、GROUND 均为 **match**：语义 SF、无限制 Dynamic Type、原生 Form/文件面板/警告与系统玻璃导航、既有语义浅色/深色底和玉色交互。保存输入与准备结果、当前源/设备、下次连接与当前会话边界清楚。最大字号按正常滚动阅读和操作，检查到的截图没有实质显示违规。

初次判定为 **fix**：原生确认批次仍有两个失败，完整文件故事和 owned-read 取消重试缺验收，不能仅凭另外五项通过宣布整个文件流程通过。

## ceiling

达到已检查的 iPhone 原生呈现要求；没有要求增加装饰、字形、阴影或动效。未运行网页 detector，未把 Mac 构建当成 Mac 视觉验收。

## material_fixes

1. 有界 Form 查找能反向一次，且只返回安全范围中可命中的控件。节点保存后测试返回顶端，固定向上寻找下方规则行无法到达。
2. 文件查询限制在系统 `File View` 的可见 Cell 内。全 App 的同名查询会误选被面板盖住的合成导出提示。

第一轮 verdict：第 2 项 **resolved**，实际取消/重试通过；第 1 项 **partial**，完整旅程已走到移除，但保留节点字节行的原始 exists 断言仍未滚入懒加载 Form。审阅者只要求滚到该行，断言可见并保持 46 字节，再跑完整主旅程。

第二轮 verdict：两项均 **resolved**，disposition: **ship**。原始替换截图可见节点仍为 **46 bytes**、规则变为 **57 bytes**；配套截图显示缺失为 0 但需要重新准备，最终主旅程 **1/0/0** 覆盖修复、准备、重开、替换、第二次准备、移除与重开。未发现所评分修正中的回归。

**最终 ship 仅覆盖所评分修正，不是整张表面或整个项目的全面批准。** 七个不同场景在前批六项通过与最终主流程单项通过之间分批成立，不宣称一批 7/0/0。

## keep

保留原生 Form/SF/玉色/系统玻璃/语义底色、自然大字号、合成夹具标记，以及保存输入与准备结果的区分。修正限于自动化定位及所需真实性检查，没有修改产品布局来迎合测试。

## 文档与证据

documenter 仅向 DESIGN.md 添加一段，未改既有文字或 sidecar，也未把测试定位技巧或未验证行为固化为设计规范。323 项 Swift、六个产品、15 项实际本地探针、历史失败/后续通过摘要和 12 张原图来源见[机器记录](p3-local-resource-files.json)。Mac 文件交互/视觉、完整英文/VoiceOver、真实 TUN/CloudKit、物理压力和原生“选择期间源修改”转场继续未验证。
