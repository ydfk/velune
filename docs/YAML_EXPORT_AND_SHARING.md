# YAML 原文导出与系统分享

2026-12-13，v0.44 实施记录；本地和 iPhone 模拟器已验证，12 张原图获独立 [ship 审阅](evidence/v044-finish-review.md)，限本次 iPhone 窄范围。P5-04 的订阅地址分享与二维码生成已继续接入，见[实现记录](SUBSCRIPTION_LINK_AND_QR.md)；二维码接收、URI 与快捷指令等继续实施；此记录不是最终使用说明。

## 入口与行为

配置 → 配置详情 → 导出与分享。打开页面读取保存的原文版本，显示文件名、实际字节数、读取时间和 SHA-256；保存与分享分别使用系统 FileExporter 和 ShareLink。取消不宣布保存成功，打开分享面板不代表内容送达；保存回执显示系统返回的实际文件名。

导出是读取时的 YAML 原文字节，保留注释、换行、BOM 与原始编码，不能替换成经过端口/DNS/provider 适配的运行 YAML。未保存的编辑草稿不在副本内。原文可能包含节点密码、资源 URL 等；页面指出加密副本应使用既有“备份与恢复”。外部文件附件不打包，接收端仍需导入并准备资源。钥匙串内单独保存的订阅地址不会额外加入 YAML；若地址本来就在原文中，则保留原文字节。

## 实现边界

- ProfileLibrary 在同一 actor 临界段取得记录及经摘要验证的原文，核对预期 profile/revision/source。只读取；不下载、重新校验/编译资源、更新选择或同步日志，也不读取来源凭据。
- ProfileYAMLExport 是内存值，不新增持久 schema。单份沿用 4 MiB；文件名从有限 Unicode 标量中生成，去除路径分隔符、控制/格式字符，限制 UTF-8 长度并加 Velune 前缀与 yaml 后缀。
- 控制器核对返回身份；关闭、后台或绑定其他源会清除界面中的明文引用，取消所属读取，拒绝迟到结果。文件面板已接手的副本仍是用户发起时的快照，不热换成后来版本。
- FileDocument 原样返回 Data，按既有模式保留 FileWrapper 属性并请求 0600 权限；文件提供方的存储与访问策略由系统管理。
- ShareLink 使用 Core Transferable DataRepresentation 与建议文件名，不为分享在 App 中另建明文暂存目录。没有自造“分享成功”回执，也不自动写入剪贴板或选择接收方。
- 原生页面沿用 grouped Form、SF 语义层级、玉色交互和系统玻璃导航；不预览原文正文。测试专用合成说明只在 DEBUG 模拟器、显式开关和合法隔离 UUID 下出现。

## 验证

| 层级 | 结果 |
| --- | --- |
| Swift | 363 项通过：63 Tunnel、55 Sync、245 Configuration；包含原文字节、编码、文件名边界、只读副作用、过期/删除拒绝和迟到读取隔离 |
| Apple API/实际核心 | UTF-8 BOM、UTF-16 LE/BE BOM 三组，经实际 Mihomo 校验、资料库、Transferable 导出及重新导入保持相同字节；选择和变更日志不因导出改变，旧版本拒绝 |
| 模拟器整套探针 | 标准 Xcode 模拟器签名下 16 项通过，Library 项包含上述三组导出 |
| 原生系统面板 | 确认整组两条通过（2/0/0）：本地系统文件保存、实际文件选择导入、摘要一致、重开、重复取消保存面板和分享弹出框 |
| 截图 | 12 张未修改原图、原始附件名/时间/结果包及 SHA 见 [清单](evidence/v044-screenshots.json) |
| 构建 | 六个 Debug 产品分组件通过；额外两端 Release 宿主/扩展与包结构通过，正式宿主中未发现本轮测试标识；不代表签名安装/激活 |
| 核心 | Go、依赖和补丁未改，沿用 v0.43 的三平台归档、七补丁、74 项常规 Go 竞态及 fuzz 证据 |

首轮原生 0/2：最大字号下导航栏含搜索框，原拖动落入搜索区域；系统分享实际是 popover，没有测试假设的关闭按钮。只修测试定位，分别从面板边缘取消、点击已观察到的 popover 外部区域，不选择任何接收服务，再确认两条整组通过。首轮摘要与原始结果包保留。更早的 Swift 测试将 actor 调用放在同步布尔自动闭包中、FileExporter 用错 singular contentType 重载，也在提交前修正并复验。

“系统保存面板”截图在提交前；深色两张“before-cancel”截图在取消之前，取消结果由测试断言证明，不将仍打开的面板称作已取消界面。分享截图只证明系统面板可打开和取消。合成说明不参与普通用户界面。

没有验证实际 AirDrop/第三方接收、iCloud Drive/其他文件提供方、Mac 视觉与文件交互、真实设备、全量 VoiceOver/英文。现有编辑器的 UTF-8 文本边界不作为导出转码理由；本阶段不扩充编辑器编码能力。未操作真实 iPhone、连接系统 VPN、访问真实 CloudKit 或公开发布。最终操作文档仍在 P8-06 汇总真实完成与验收情况。

## 后续

独立订阅链接分享与二维码生成已接入，见[对应记录](SUBSCRIPTION_LINK_AND_QR.md)；继续 P5-04 的二维码接收／主流节点 URI 导入及系统快捷入口；继续 P6 Mac 集成、P7 无障碍/本地化与物理设备验收。主计划保持这些事项为待办。

API 依据：[Apple ShareLink](https://developer.apple.com/documentation/swiftui/sharelink)、[Core Transferable](https://developer.apple.com/documentation/coretransferable)、[建议文件名](https://developer.apple.com/documentation/coretransferable/transferrepresentation/suggestedfilename(_:)-47rg0)。
