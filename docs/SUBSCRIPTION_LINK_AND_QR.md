# 订阅链接与二维码

v0.45 实施记录，2026-12-13。本阶段扩展配置详情的导出入口；属于 P5-04 的一部分，二维码接收、协议 URI 导入和快捷指令另行实施。最终使用说明在 P8-06 统一交付。

## 使用路径

打开“配置”中的一份订阅，在“导出”分组进入“订阅链接与二维码”。本地配置只提供 YAML 原文导出，不显示不存在的订阅地址。

页面读取钥匙串中的当前来源地址，显示字节数和读取时间，默认隐藏完整地址。可主动显示地址、复制到系统剪贴板、通过系统面板分享纯文本，或显示二维码并分享 PNG。复制成功仅表示已写入本机剪贴板；打开系统分享面板不表示已送达。用户可随时隐藏完整链接或二维码。

地址和二维码可能包含访问令牌。本页只读取和生成，不下载订阅、不检查节点、不改变当前配置、准备缓存、连接或同步日志。需要分享保存的 YAML 时仍使用独立的“导出与分享”页面；YAML 导出继续不读取来源凭据。

## 实现边界

- `SubscriptionLinkSnapshot` 绑定 profileID 和读取时 revisionID，保留钥匙串返回 URL 的完整 `absoluteString`，不拆分或重新拼接查询参数、百分号编码与 fragment。最大 16384 UTF-8 字节，与已有订阅来源限制一致；仅 HTTP/HTTPS，禁止 URL 用户名或密码。
- `ProfileLibrary.subscriptionLink` 在同一 actor 临界段核对资料种类、版本和当前凭据引用后读取；没有 await 网络窗口。来源凭据可以在 YAML 版本不变时轮换，每次显式重读都按最新引用取值。已有快照仍表示读取时的地址。
- 读取失败、删除、种类或版本冲突都不保留可分享的旧值；泛化错误不输出地址或钥匙串原始错误。控制器对读取与二维码任务分别设代次，关闭、重读、后台和更换资料时取消任务并拒绝迟到回复。
- 仅“复制订阅链接”写系统剪贴板。应用不读取剪贴板，也不定时清空或覆盖用户之后复制的内容；测试通过明确的系统粘贴动作核对合成地址。
- 文本分享采用 Core Transferable 的 `public.plain-text` DataRepresentation，不提供 URLRepresentation，静态本机标题和 SF Symbol 作为 SharePreview；应用不为预览请求订阅地址。系统服务或接收方的后续网络与保留行为不由本页控制。
- PNG 分享使用 `public.png` DataRepresentation，不创建应用自有的明文临时文件。系统面板负责接收方与后续交付；本轮不宣称所有分享扩展或 AirDrop 已验收。
- PNG 在本机 Core Image 生成，中等纠错 M，额外四模块白色静区（生成器自带的留白也保留），每模块六个整数像素，纯黑白、不叠 Logo。显示时使用整数点数模块、关闭插值，深色模式仍保留白底。可分享原始 PNG，也可使用文本替代。
- 二维码输入上限 2048 UTF-8 字节；超过容量完整文本仍可复制或分享，二维码显示明确错误，绝不截断 URL。此限制独立于可保存的 16384 字节订阅来源上限。
- 页面后台和退出清除自己持有的地址／PNG，重新进入重新读取，完整地址和二维码恢复隐藏；这不是系统剪贴板、系统面板或第三方副本的远程撤回，也不承诺内存安全擦除。

## 验证记录

本地 Swift 测试已通过 370 项（Tunnel 63、Sync 55、Configuration 252），其中新增 7 项覆盖资料不变、无额外下载、凭据轮换、冲突／删除／缺失凭据、错误隔离、实际 PNG 静区、Vision 原文解码、2048／2049 字节边界和关闭／迟到回复。

两端 Debug 宿主／探针和 Release 宿主／扩展已构建通过，包结构与正式包测试标识隔离检查通过。指定 iOS 26.5 模拟器的 16 项默认探针全部通过，其中两组订阅链接经过实际钥匙串、Mihomo 校验资料库、纯文本／PNG Transferable 和 Core Image 解码，原文及资料选择／同步日志保持不变。

原生首轮 1 通过／2 失败；模拟器的 Vision 条码后端无法创建，且最大字号下复制提示未滚到可见位置。确认轮改用 Core Image 解码模拟器原图并修正定位后为 2 通过／1 失败：浅色完整的复制、系统粘贴、屏幕 QR、两类系统分享取消、后台重置和重开通过；长链接容量场景通过；深色最大字号已到两次分享及后台返回，但 QR 显示按钮的滚动测试仍失败，未计完整通过。独立首审要求重拍被 Tab 遮挡的长链接恢复句。修正测试滚动目标后，定向两项 2 通过／0 失败／0 跳过：深色全流程完成，容量错误及恢复建议完整显示；17 张权威原图与被替换的无效原图分别留存。浅色通过来自确认轮，深色与长链接最终通过来自定向轮，不拼成整组 3/0。完整独立复审结论为 [ship](evidence/v045-finish-review.md)，仅覆盖本次 iPhone 订阅链接与二维码路径。首次审阅调用因服务额度失败，无结论；随后 fresh 重试完成 recapture 与完整全审。

Mac 上的 Vision 对当前浅色、深色最大字号两张模拟器屏幕和两份实际 Transferable PNG 重新解码，四组地址摘要均匹配。此为 Mac 解码交叉证据，不是 iPhone Vision、相机或物理扫描验收。模块字段记录 Core Image 的输出栅格边长，含生成器自带留白，不等同于 QR 版本的符号模块数。

证据：[总体结果](evidence/v045-validation-summary.json)、[轮次历史](evidence/v045-validation-history.json)、[原生图源清单](evidence/v045-screenshots.json)、[模拟器实际探针](evidence/v045-subscription-link-probe.json)、[Mac Vision 交叉解码](evidence/v045-qr-mac-vision.json)、[Release 检查](evidence/v045-release-validation.json)。实际 TUN、物理设备、Mac 视觉、二维码相机扫描、外部接收服务、完整英文和 VoiceOver 不由本阶段结果证明。

## 参考

生成使用 [Apple CIQRCodeGenerator](https://developer.apple.com/documentation/coreimage/ciqrcodegenerator)；验证使用 [Apple DetectBarcodesRequest](https://developer.apple.com/documentation/vision/detectbarcodesrequest)。图片为功能二维码，不是生成式品牌素材；原生测试截图保留原始附件与 SHA-256 来源。

## 后续接收路径

v0.46 已接入[系统文件选择的静态二维码图片识别](QR_IMAGE_IMPORT.md)，由用户明确选择订阅候选后再执行正常导入。该增量不改变本记录的历史证据，也不表示照片／相机扫描、节点 URI 或外部系统接收已完成。
