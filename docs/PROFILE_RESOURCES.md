# 配置资源清单与下次连接准备

v0.30，2026-12-12。对应 F09 / P3-02、P5-03 的 provider 资源清单与手动准备。入口为 iPhone/Mac「配置 → 配置详情 → 配置资源」。本模块读取当前源版本的节点和规则资源声明，查看准备时间、冻结内容数量和外部文件大小/校验值，并可重新下载、编译和发布下次连接使用的准备缓存。

## 准备与运行分开

更新入口复用 `PreparedConfigurationService` 的强制准备链路：重新获取这份源配置所需的资源，逐项检查容量，编译成冻结配置，通过实际 Mihomo 校验，最后原子发布缓存指针。内联 provider 随配置保存，不制造独立下载文件。原始配置、订阅原文、选择状态和同步归属不由资源刷新更改；更新也不启动、断开或重启隧道，不改共享运行快照。要使用新的准备结果，需要下一次连接。

源版本与原文 SHA-256 绑定缓存。只有相同源版本且完整性检查通过的准备结果可读；原文编辑、订阅更新或远端应用产生新版本后，旧准备记录不会套到新版本。过期页面的预期版本在取得准备代次之前核对，校验期间若已有新任务接手，本次请求退出，不能先抢占较新任务再报错。

失败时不会宣布准备成功，页面明确保留的是**上次读取的记录**，可重新读取确认。完整编译前的失败保留原有有效缓存；提交已经完成而后续读取/取消未确认的情形，不能据此断言缓存从未变化。取消会取消所属任务并隔离迟到结果；已完成的有效发布可能仍保留。这个边界在提示、时间与重新读取入口中表达，不把失败或取消包装成“当前运行已经切换”。

## 清单与隐私

新增独立的 `VeluneDescribeResources` 接口只导出白名单元数据：由资源类别与名称生成的标识、名称、节点/规则类别、HTTP/file/inline 来源类型、YAML/text/MRS 格式、规则行为，以及声明内联条目数和已准备内容条目数。清单不带下载 URL、请求头、认证信息、本地来源路径或原始资源内容。必要的下载计划仍在原有私有准备链路内使用，不交给页面模型。

上限沿用最多 64 个 provider，元数据接口最多 256 KiB，名称最多 512 UTF-8 字节，超限明确失败，不把不完整清单当作零项成功。声明与冻结后的内容数量来自 YAML 数组长度，内核可能过滤或合并条目；它们不是运行命中数，也不表示本页已经展开资源所有成员。

外部文件信息由通过哈希校验的准备快照计算：实际字节数与 SHA-256。内联资源没有独立下载文件，界面不把它显示为零字节文件。元数据必须和准备状态一致；缺少应有外部文件、错误哈希格式、重复标识或伪造冻结计数会被拒绝。该清单只在本机内存用于显示，不加入固定代码诊断导出或 iCloud 同步。

## 原生操作与生命周期

使用原生分组表单、搜索、导航和语义文字，沿用系统玻璃导航与玉色交互。打开页面只核对本地准备记录，点击准备/更新才走下载链路；重新读取不自动下载。进度和取消入口只在任务进行时显示，失败、取消、成功、未准备和无 provider 声明分别表达。详情保存打开时的条目、准备时间与读取时间，明确这不是当前运行资源的证明。

切换源版本会取消旧页面任务并清空对应读取状态；迟到的旧版本或其他配置结果不能发布到当前页面。退出页面也使回执失效。更新成功后只刷新本机离线目录的读取，旧的预选仍需按新准备身份校验，不会主动改变当前会话节点。正文、数量、日期和校验值均自然换行，不限制 Dynamic Type 最大档位。

## 支持边界

当前使用既有准备器支持的 YAML 节点资源和 YAML/text 及 domain/ipcidr MRS 规则资源，依配置的安全传输、容量与下载路由限制执行。只更新准备缓存，不是运行内核的 provider 热更新接口。v0.32 已接入[已准备规则资源成员的单页浏览、完整搜索与文本分段](PREPARED_RULE_BROWSER.md)，不将冻结内容当作运行成员；节点仍通过离线目录查看。v0.34 已接通[本地附件声明匹配与准备版本联动](LOCAL_RESOURCE_PREPARATION.md)，v0.35 已接入[原生文件选择、逐项替换、准备/移除和显式缺附件首次导入](LOCAL_RESOURCE_FILES.md)；v0.36 已补齐[编辑/订阅更新的显式延后校验底座](DEFERRED_RESOURCE_UPDATES.md)，v0.37 已接入[原生编辑/更新选项与草稿冲突恢复](PROFILE_REVISION_OPERATIONS.md)；v0.42 已接入[有界外部 MRS 准备、元数据与冻结规则](MRS_RULE_PREPARATION.md)；Geo 数据库、文件型大规则、更多下载路由及完整 F09/P3-02 验收仍待后续完成。未声明 provider 不等于配置没有其他地理数据库依赖，空状态明确说明清单范围。

## 验证

完整检查与机器记录见[证据](evidence/p5-profile-resources.json)。Go 新测试覆盖包含内联/外部 provider 的清单、敏感字段排除，以及冻结后的匹配与计数校验。五项 Swift 测试覆盖重复/错误形状、外部文件与准备字段一致性、失败保留、版本切换、关闭失效及错误身份。完整本地检查通过 271 项 Swift（Tunnel 63、Sync 55、Configuration 153）、Go race/vet、三平台核心库和六个产品。

实际服务探针通过 14 项本地集成验证，其中准备探针检查资源更新失败保留缓存、正确发布新校验值、过期请求不能取消进行中的有效更新、源版本失效、配置原文与独立 active SnapshotStore 不变，以及更新后仍可用旧冻结配置启动实际核心。这里的 active 是隔离的快照文件验证，不冒充正在运行的真实 NetworkExtension。其他 CloudKit SDK/传输探针使用合成数据和替代传输，不证明云端往返。

原生场景区分实际服务和替代下载：仅 DEBUG 模拟器、合法隔离 UUID 与显式资源测试标志才启用合成来源与 fetcher，编译、校验、缓存发布和读取均为真实实现，未替换成功服务回执。首批六条中五条通过，大字号测试因 helper 向错误方向滚动失败；只修正测试后补测通过，未把失败截图用作成功详情证据。最终服务并发保护落地后，六条资源场景与配置导入、离线收藏/预选两条回归整组通过（8/0/0）；随后修正截图 helper 对底部栏遮挡的判定，单独补拍实际可见的浅色校验值和空状态说明，六条资源场景再次整组通过（6/0/0）。深色完整校验值采用最终八条整组中未遮挡的原始截图；每张原图的结果包、时间、测试和 SHA-256 分别保留，不修改图片。

仍待真实 TUN/扩展往返、连接期间跨进程资源更新、物理网络与大资源压力、Mac 视觉/文件交互、完整英文/VoiceOver 和其他资源格式。没有操作用户 iPhone、访问真实 CloudKit 或公开发布。最终用户操作说明继续按 P8-06 在完整计划完成后交付。


## 原生截图与后续验收

所有截图使用合成数据。浅色元数据和校验值是不同滚动位置；大字号视口同样允许正常滚动，不要求所有字段挤进首屏。

| 场景 | 原始截图 |
| --- | --- |
| 未准备的声明清单 | [浅色](evidence/screenshots/v030-resources/resources-not-prepared-light.png) |
| 手动准备成功 | [下次连接提示](evidence/screenshots/v030-resources/resources-prepared-light.png) |
| 更新后实际文件与重开一致 | [文件与完整 SHA-256](evidence/screenshots/v030-resources/prepared-resource-file-light-checksum.png)、[重开](evidence/screenshots/v030-resources/prepared-resource-reopened-checksum.png) |
| 更新失败保留上次读取 | [反馈](evidence/screenshots/v030-resources/resource-failure-retains-last-read.png)、[保留文件](evidence/screenshots/v030-resources/resource-retained-after-failed-update-checksum.png) |
| 取消后重新读取 | [反馈](evidence/screenshots/v030-resources/resource-preparation-cancelled.png)、[保留文件](evidence/screenshots/v030-resources/resource-cache-after-cancellation-checksum.png) |
| 无 provider 与首次失败 | [空状态范围](evidence/screenshots/v030-resources/resources-empty-inventory.png)、[首次失败](evidence/screenshots/v030-resources/resource-initial-preparation-failure.png) |
| 深色最大字号 | [首屏](evidence/screenshots/v030-resources/resources-first-viewport-dark-large.png)、[操作](evidence/screenshots/v030-resources/resources-actions-dark-large.png)、[数量](evidence/screenshots/v030-resources/resource-detail-dark-large-count.png)、[完整校验值](evidence/screenshots/v030-resources/resource-detail-dark-large-checksum.png) |

v0.30 没有新增产品位图；该阶段截图只是未修改的 XCTest 验证附件，来源见机器记录。后续规则成员与附件服务进度见上文链接；文件选择、MRS/Geo 和真实设备验收继续待办。

独立完成审阅结论为 [ship](evidence/v030-finish-review.md)，仅覆盖上述 iPhone 原生资源界面；不扩展为全平台、完整辅助功能或真实隧道验收。


## v0.43 Geo 进展

[Geo 资源准备](GEO_RESOURCE_PREPARATION.md)现已复用相同事务、缓存和下次连接边界。数据库显示独立类别、DAT/MMDB、校验状态及真实大小/摘要，不冒充 provider 条目数，也不提供数据库成员入口；外部 classical 的隐藏依赖准备后补入清单。最多64份资源由 provider 与数据库共同计入。iPhone 明暗和最大字号最终32张原图获独立 [ship 审阅](evidence/v043-finish-review.md)，具体分批测试和失败历史见实施记录；不扩展为 Mac 视觉、完整辅助功能或真实 TUN 验收。
