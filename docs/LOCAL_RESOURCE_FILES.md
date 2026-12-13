# 原生本地附件与显式延后准备导入

v0.35 实施记录，2026-12-12。基于[附件准备版本联动](LOCAL_RESOURCE_PREPARATION.md)增加正式宿主操作入口。本阶段在本地完成验证和审阅修正；完整平台和一期验收仍以主计划未完成项为准。

## 操作结构

入口为「配置 → 配置详情 → 配置资源 → 本地资源附件」，只在实际资源声明包含 file 输入、服务具备对应能力时显示。页面按规范路径分组，显示关联声明、最严格文件上限、已保存字节和缺少的路径数量。输入来源只由系统文件面板中的明确选择提供，不访问配置声明路径。

导入表单增加默认关闭的「导入后再准备资源」。开启时只执行可离线核对的结构/资源计划检查，保存原始 YAML 后仍需补齐输入并完整准备；不声称协议、资源内容或连接已经可用。本地文本、系统选择的配置文件和订阅首次导入均可显式选择该模式；默认严格校验保持原有行为。离线校验不通过、校验器不具备能力或取消时，不追加未确认资料。原有资料和源类型不被改写。

## 逐项替换与状态

选择或替换一条规范路径时，界面只读取当前选中的文件；实际服务负责在源/附件版本核对后合并其他路径的私有字节。同一路径别名一起替换，不保留相互冲突的副本。读取旧输入时跳过正要替换的路径，允许修复该输入损坏，同时仍核对其他路径的长度和哈希。未选择的其他附件不因替换而丢失。

「已保存」只说明字节进入本机附件库；「准备资源」才执行完整依赖准备、实际内核编译和缓存发布。页面分别显示缺失输入、未准备状态、核对的准备时间和读取时间。失败保留并标明上次核对记录；准备成功只供下次连接使用，不热替换当前会话。移除采用含取消入口的原生破坏性确认，仅移除当前源版本的本机输入，并使对应准备缓存退出命中。

所选 URL 仅在受控读取期间持有安全范围访问。读取使用公开文件接口，拒绝最终文件链接和非常规文件，以非阻塞打开避免 FIFO 挂起；分块最多 64 KiB，总量按该路径最严格容量限制。取消在读取前、分块间和返回前检查；不保留外部路径或长期书签。真实云端文件提供方和物理 I/O 的响应时间仍需独立验收。

## 生命周期

文件选择记录固定资料、源版本、原文摘要、附件版本与页面操作代次。页面退出、真正进入后台、源变化或过期选择会使后续/迟到回复无效；所属工作取消后排空，再接手后续工作。源变化要求返回重开，附件变化清除旧记录并允许重新读取；其他失败保留明确标记的上次读取。取消提示要求重新核对结果，不把“发出取消”当作已回滚成功。

附件仍是设备本地私有输入，不加入既定 iCloud 或备份载荷。保存、准备和移除不改变原始配置、同步归属或独立 active SnapshotStore。

## 验证记录

完整 Swift 回归为 323 项（Tunnel 63、Sync 55、Configuration 205），包括新增的文件读取/链接/FIFO/容量/取消、逐项合并/共享路径、错误状态拒绝、控制器排空/迟到回执/版本失效，以及显式延后导入、默认严格模式、来源保留和取消保护。六个产品构建和包结构检查通过。实际模拟器探针的 15 项本地检查通过；新增核对实际严格导入失败与显式延后成功、共享路径逐项替换、保留其他路径及所选损坏输入修复。

原生夹具仅限 DEBUG 模拟器、合法隔离资料库 UUID 和显式本地附件测试标志。合成测试文件经过真实系统保存面板和文件选择器，不替代成功服务回复；准备使用实际资料库、文件读取、编译和缓存。取消场景只在实际读取前提供五秒窗口，不声称中断了实际 C 调用或阻塞磁盘调用。

首批原生为 4/3/0：导出结果行尚未滚入视口，且测试点击了外层 Toggle 行。集中修正行定位、实际开关及读取取消边界后，确认批次为 5/2/0。独立审阅判定展示符合原生世界，但完整文件旅程仍缺验收；两项修正限于测试的双向有界滚动和系统 File View Cell 查询范围，避免误点面板背后同名导出提示。审阅修正后批次为 6/1/0，owned-read 取消/重试通过；主流程仅剩未滚入视口就查询节点字节行的断言失败。按同一审阅者要求明确滚入该行并检查仍为 46 字节，完整主流程单独复验 1/0/0。七个不同场景因此分批通过，不宣称一批 7/0/0；全部失败和补测摘要保留。

当前进展：v0.37 已接入[原生编辑/更新选项、取消与草稿冲突恢复](PROFILE_REVISION_OPERATIONS.md)，接口底座见[显式延后校验](DEFERRED_RESOURCE_UPDATES.md)。以下保留 v0.35 的完成范围。

## 剩余边界

本阶段不完成资源型配置编辑/订阅更新的延后准备选项、逐条移除输入、全部历史私有附件回收、跨设备文件迁移、更多格式或完整 F09/P3-02/P5-03 验收。MRS/Geo、大型文件型运行资源、物理压力、Mac 文件交互/视觉、完整英文/VoiceOver、真实 TUN/CloudKit 继续按主计划推进。最终用户使用说明仍按 P8-06 在完整计划完成后交付。


独立审阅最终将两个指定修正均评为 resolved、disposition 为 **ship**，仅覆盖这两项所评分修正，见[审阅记录](evidence/v035-finish-review.md)。documenter 仅追加 DESIGN.md 的本阶段说明。机器结果、12 张未修改的 XCTest 原图及逐图 SHA-256/来源见[本阶段证据](evidence/p3-local-resource-files.json)。

| 场景 | 原始截图 |
| --- | --- |
| 保存后仍需实际校验 | [无效资源失败](evidence/screenshots/v035-local-resources/local-input-saved-but-invalid-provider.png) |
| 准备成功与替换 | [准备时间](evidence/screenshots/v035-local-resources/local-attachments-prepared-light.png)、[替换后需重新准备](evidence/screenshots/v035-local-resources/local-attachment-replacement-needs-new-preparation.png)、[保留节点46字节](evidence/screenshots/v035-local-resources/local-single-file-replaced-retains-other-input.png) |
| 移除与取消 | [移除后缺失](evidence/screenshots/v035-local-resources/local-attachments-removed.png)、[读取前取消](evidence/screenshots/v035-local-resources/local-file-read-cancellation-before-access.png)、[系统面板取消](evidence/screenshots/v035-local-resources/local-system-picker-cancellation.png) |
| 显式延后导入 | [默认之外主动开启](evidence/screenshots/v035-local-resources/explicit-deferred-import-option-enabled.png)、[导入后仍缺输入](evidence/screenshots/v035-local-resources/explicit-deferred-resource-import.png) |
| 深色最大字号 | [首屏](evidence/screenshots/v035-local-resources/local-attachments-dark-large-first-viewport.png)、[文件操作](evidence/screenshots/v035-local-resources/local-attachments-dark-large-file-action.png)、[移除确认](evidence/screenshots/v035-local-resources/local-attachment-removal-confirmation-dark-large.png) |

原生延后导入场景使用文本模式；新的配置文件及订阅变体由共享接口单元测试覆盖，未分别扩充原生端到端场景。系统文件场景是本地提供方，未外推为 iCloud Drive 或第三方提供方已经通过。

## v0.42 MRS 后续进度

上述历史验证范围保留。[外部 domain/ipcidr MRS](MRS_RULE_PREPARATION.md)已接入有界准备、原二进制保存、准备缓存、格式元数据与只读规范规则成员；不改变原有私有附件不同步/不随备份迁移的边界。Geo、文件型大资源、Mac 文件交互、真实系统 TUN/CloudKit 和完整平台验收仍待办。
