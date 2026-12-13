# 二维码图片识别与订阅导入

v0.46 实施记录，2026-12-13。承接[订阅链接与二维码生成](SUBSCRIPTION_LINK_AND_QR.md)，继续 P5-04 的接收路径。二维码相机扫描、节点 URI 转换与系统外部接收入口继续待办；最终使用说明在 P8-06 统一整理。

## 原生操作

在“导入配置”的“订阅”方式中选择“读取二维码图片”，通过系统文件面板选择图片。图片仅在本机识别，选择和识别都不下载订阅、不创建资料、不修改当前选择或连接。

识别后可展开“查看完整地址”，再明确选择“使用这条订阅地址”。若输入框已有不同地址，必须在系统确认中选择替换；取消保留原草稿。选择候选仅更新地址草稿，名称、其他导入方式和已有资料不变；仍需点击原有“导入”才进行订阅下载、Mihomo 校验和资料保存。

空白或无二维码的图片给出重新选择／粘贴建议。不支持的内容不打开网址、不执行其他动作，也不暴露任意原始内容。当前只将符合 HTTP/HTTPS 来源规则的内容作为订阅候选；节点 URI 或其他格式没有被当作订阅下载。多码图片列出不同内容，由用户选择，不自动取第一项。

## 数据和生命周期

- `LocalResourceFileReader` 只读取用户明确选择的常规本机文件，拒绝符号链接、网络 URL 和无界数据；在本次操作内持有并释放 security-scoped 访问，不保存外部路径或书签。
- 文件最多 16 MiB；先读取 Image I/O 头部，要求单帧、正尺寸、单边不超过 16384 像素及总计不超过 4000 万像素，再生成最长边 2048 像素、应用方向变换的缩略图，避免直接渲染完整大图。
- iPhone 硬件和 Mac 使用 Vision `DetectBarcodesRequest`，只检测 QR；模拟器因已确认的条码后端创建失败，显式使用平台限定的 Core Image QR 检测器。模拟器结果不等于 iPhone Vision／相机验收。
- 最多 16 个二维码结果，按完整文本去重；每个结果最多 16384 UTF-8 字节，以 SHA-256 形成稳定标识。解析仅接受无原始空白／控制字符的 HTTP/HTTPS 订阅内容，禁止 URL 用户名密码；地址仍经资料库已有的来源验证。
- 来源验证抽为 `SubscriptionAddress`，资料库和链接导出继续沿用原来的 URL 对象规则。严格的原始文本检查只用于新识别内容，不改变既有资料的来源行为。
- 图片读取和识别在工作任务执行，页面退出、切换导入方式、后台及取消识别时取消所属任务、清空候选并增加代次。识别器或文件提供方迟到返回不能重新填回旧页面。CPU 框架调用以调用前后取消检查为界，不宣称可以在任意点中断系统解码。
- QR 候选不进入资料库、同步、备份、日志或剪贴板；仅明确导入后的订阅地址按原有规则保存到钥匙串。本阶段不读系统剪贴板，不申请相机或照片库权限。

## 验证记录

Swift 共 378 项通过（Tunnel 63、Sync 55、Configuration 260）。新增 8 项覆盖实际 Vision 单码／多码与去重、方向 JPEG、大图缩略、有效灰度大尺寸图片的解码前拒绝、编码体积／多帧／空白限制、来源分类及取消／关闭／新旧文件隔离。

早期两轮尺寸测试试图修改 PNG／TIFF 头部，Image I/O 已先拒绝不自洽图像；最终改用有效的单边 20000 像素及 4001 万像素灰度 PNG，先核对真实头部尺寸再确认应用限制生效。无效文件的零帧分类已修正，不再提示“多帧”。

iOS 与 macOS 的 Debug 宿主、扩展及探针构建通过，两端 Release 宿主与扩展构建和包结构检查通过；Release 的两个 Mach-O 文件分别扫描，合成测试标识不在其中，见 [Release 记录](evidence/v046-release-validation.json)。Release 未验签／激活，不等于物理安装。Go、上游七份补丁及三个平台核心归档未改，沿用 v0.43 已有验证，不重复宣称本轮重测。

标准 Xcode ad-hoc 签名的 iOS 26.5 模拟器探针实际执行 [16 项本地检查](evidence/v046-local-probe.txt)。两组 66／524 字节地址经实际资料库、钥匙串、文本／PNG Transferable、二维码生成和新的生产图片读取器往返，均 `imageReaderExact=true` 且资料库不变，见 [往返结果](evidence/v046-subscription-link-probe.json)。Swift 单元测试的 Mac Vision 与模拟器 Core Image 是不同后端，不能替代 iPhone 硬件 Vision 验证。

原生测试使用指定的 Velune iPhone 15 Pro Max／iOS 26.5 模拟器。合成 PNG 通过真实系统保存面板写入本地文件提供方，再通过真实图片选择面板读入；测试订阅响应固定在进程内提供，资料库、Mihomo 校验及钥匙串采用实际实现，不访问真实订阅或 CloudKit、不启动系统隧道。

- [首轮](evidence/v046-first-native-summary.json)为 2 通过／2 失败／0 跳过。深色最大辅助字号的替换取消／确认、文件选择取消和退出后保全通过；不支持的 QR 内容保全通过。浅色已完成实际导入、钥匙串和重开，之后的计数定位失败；空白图片流程停在测试夹具的系统保存面板。诊断见 [首轮记录](evidence/v046-first-native-diagnostic.md)。
- 将 DEBUG 测试夹具的文件导出面板移出惰性 Section，由根表单持有；测试保存助手等待面板真实关闭，并改进滚动定位。生产 QR 界面、读取器和导入逻辑未改。
- [确认轮](evidence/v046-confirmation-native-summary.json)为 3 通过／1 失败／0 跳过：浅色完整导入／重开／再次进入无自动请求通过；空白图像恢复和不支持 QR 内容保全通过。深色在夹具保存后、选择 QR 图片之前，测试助手定位已有地址输入框失败；此前首轮同一产品路径已完整通过。两轮分别保留，不合并成整组 4／0。
- 两轮各有 3 条 `Invalid frame dimension (negative or non-finite)` 布局警告，源指向应用入口，没有可归因栈；当前原因未确定，不宣称无警告。首轮只读线程采样没有显示正在解码，不能据此宣称不存在所有挂起或作性能基准。

[17 张权威原始截图及摘要清单](evidence/v046-screenshots.json)保留原始像素和来源：深色六张来自首轮通过场景，浅色七张、空白两张、不支持内容两张来自确认轮通过场景。[独立完整审阅](evidence/v046-finish-review.md)逐张核对 17 张原图后给出 `ship`，无需产品修正、重建或深色重拍；认可生产实现未变的分轮证据适用于本次窄路径。剩余测试助手可继续调查，不作为已证实的产品缺陷。Mac 视觉、真实第三方文件提供方、相机／照片、真实订阅、iPhone 硬件 Vision、系统 TUN 和跨设备 CloudKit 继续待验收。

## 参考

图片读取使用 [Apple Image I/O 缩略图](https://developer.apple.com/documentation/imageio/cgimagesourcecreatethumbnailatindex(_:_:_:))及[方向变换选项](https://developer.apple.com/documentation/imageio/kcgimagesourcecreatethumbnailwithtransform)；实际设备／Mac 的二维码识别使用 [DetectBarcodesRequest](https://developer.apple.com/documentation/vision/detectbarcodesrequest)。模拟器专用检测器为 [CIDetectorTypeQRCode](https://developer.apple.com/documentation/coreimage/cidetectortypeqrcode)。
