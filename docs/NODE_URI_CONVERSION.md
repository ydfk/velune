# 节点 URI 转换底座

v0.47 实施记录，2026-12-13。承接[URI 导入设计](URI_IMPORT_DESIGN.md)，本阶段只完成 Go／C／Swift 底座、取消隔离和实际资料库往返探针，尚未在正式宿主增加节点链接导入入口。不要把本记录当作已经可点选的功能说明。P5-04 保持未完成；最终操作文档在 P8-06 汇总。

## 已实现范围

输入为原始 URI 按行列表，或其标准／URL-safe、有填充／无填充 Base64 列表。只去除行外空白和空行，保留参数与凭据的实际值。错误行号对应解码后文本的原始行号，包括其中的空行。

| 类型 | 本阶段转换范围 |
|---|---|
| SS | 明文 userinfo、SIP002 Base64 凭据、旧式完整 authority Base64；上游可校验的 cipher，包括三种 SS2022 |
| SS 插件 | obfs-local／simple-obfs 的 http／tls；v2ray-plugin 的 websocket、Host、Path 与明确 tls 标志 |
| VLESS | 明确 UUID；TCP、HTTP header、H2、WS、HTTP Upgrade、gRPC；none／TLS／Reality；已知参数按下述约束预检查 |
| Trojan | 无密码分隔歧义的完整 password userinfo；TLS TCP、WS、HTTP Upgrade、gRPC |
| 地址 | 显式有效端口和常规域名／IPv4／IPv6；不接受 zone ID、文件路径或未知 scheme |

VMess、Hysteria2、TUIC v5、AnyTLS 及更多变体继续实施。当前不接受 XHTTP／额外 JSON 扩展、未知参数、重复参数或无法确认语义的参数组合，不悄悄忽略后生成一份不同含义的配置。主流协议在现有 Mihomo YAML 中的能力不受本阶段 URI 子集限制。

VLESS 支持 encryption=none；flow 仅接受已确认的 vision 形式并限制 TCP。Reality 公钥要求正确编码与 32 字节长度，short-id 为不超过 8 字节的十六进制。证书、指纹、TLS 与传输参数按实际使用分支检查；例如 WS early data 必须为 0…65535 的整数，不能把 gRPC／TCP 上无效的 WS 参数默默丢弃。支持常用的 chrome、firefox、safari、ios、android、edge、360、qq、random、randomized、none 指纹名称；未知指纹拒绝，不进入上游动态警告。

固定上游转换器没有传递 Trojan WS Host，桥接按已确认的输入补齐；VLESS 的 allowInsecure 亦明确写入生成配置。SS 插件采用逐项解析的明确 tls 标志，避免上游按整个插件字符串包含“tls”而误判带该字样的主机名。所有补齐均在桥接层完成，不更改 Mihomo 上游。

## 数据、错误和生命周期

- 输入最多 1 MiB、256 条非空节点，每条最多 16 KiB；编码、解码和单条完整结构先检查，再调用公开的 `common/convert.ConvertsV2Ray`。结果 JSON 与 YAML 各自有 4 MiB 上限。Swift 在复制草稿为 Data 或计算快照摘要前先检查源大小。
- 全批预检查完成后逐条转换，要求每条恰好得到一个匹配类型的节点。任何失败均无部分结果；普通 HTTP(S) 订阅地址不当成 HTTP 节点。
- 在 VLESS／VMess 上游会记录原始 URI 的已知失败路径之前拒绝无 userinfo、无主机／端口和坏 early data 等输入。本阶段只调用已检查的三个分支；不临时修改全局日志级别。
- 错误只含有限代码与行号，不输出原始 URI、参数值或第三方错误；最外层异常边界也只返回固定代码。异常恢复不是正常输入验证的替代。
- 名称去除控制字符与格式控制符，按完整 UTF-8 字符限制长度；与内建节点、默认组或其他输入重名时生成不冲突的编号。使用 YAML 编码器生成节点、一个 Velune select 组和 MATCH 规则，默认选择第一条节点。
- 结果经实际离线 Mihomo 校验后才返回，不应用 executor、不创建资料、不选节点、不连接或测速。若同进程内核正运行，返回 busy，不能抢占运行状态。
- C ABI 输入指针、长度、输出容量先校验；成功／失败使用带 schema 的有界 JSON，短输出缓冲区返回容量错误，不能得到被截断的成功快照。
- Swift 快照绑定**原始输入字节**的 SHA-256，包含生成 YAML、节点名称／类型和实际 skip-cert-verify 标志。拒绝错误 schema、错摘要、重复／保留名、未知类型、同时含成功与失败或非法错误代码的回执。
- 控制器修改输入即使只是 Unicode 规范等价、但 UTF-8 不同，也立即清除旧预览；取消、关闭和新转换增加代次并隔离迟到回复。关闭清除其持有的输入和预览；不宣称对所有内存做物理清零。
- 每次 Apple 转换使用独立私有工作目录；等待实际 C 调用结束后才清理。取消可阻止结果发布，不承诺在任意内核指令中断。此底座没有日志、剪贴板、外部 URL、同步或分享入口。

## 验证记录

Swift 全量为 386 项（Tunnel 63、Sync 55、Configuration 268）。新增八项覆盖有界回执、精确输入摘要、证书选项、未知／歧义结果、字节编辑失效及取消／迟到／新旧结果隔离。

Go 全量竞态检查通过 83 个普通顶层测试和三个 fuzz 种子入口，新增九个普通顶层测试。矩阵覆盖三协议和 SS2022、四种 Base64、IPv6、插件／TLS／传输参数、名称碰撞、整批失败、256 条边界、畸形输入、全局日志广播的原始秘密检查和并发身份；新增 URI 结构变异完成 15,455 次，使用两个工作进程和 30 秒预算，无崩溃。最终源的 vet 与 C 导出封装检查通过，详见 [Go 汇总](evidence/v047-go-test-summary.json)；最终确认复用了内核包测试缓存，首次全量竞态为实际执行，同一底座源未变。Swift 的 [最终源摘要与计数](evidence/v047-swift-test-summary.json)保留可复核记录。

URI 生成配置已用于本机真实 SS AES-128-GCM、VLESS TLS、Trojan TLS，以及三种 SS2022 服务；每种分别完成虚拟 IPv4／IPv6、TCP／UDP 往返，共 24 个明确网络子场景。TLS 夹具只向生成文档附加测试 CA，保留生成的节点和选择组，不以跳过证书验证替代可信证书。SS2022 使用真实本机服务转发计数。

[Mac CLI 结果](evidence/v047-mac-uri-probe.json)中的实际 Swift／C／Go ABI 完成三节点原文与 Base64 两组转换、错误行号及临时目录清理。[签名模拟器探针](evidence/v047-local-probe.txt)的 16 项本地检查全部通过；新增 [URI 两组往返](evidence/v047-node-uri-probe.json)进一步核对预览不改资料库／选择／变更日志、明确本地保存、原文重开、无订阅 fetch、坏输入第 2 行拒绝，以及 nil／长度／短缓冲区等 ABI 边界。未写原始 URI 或 YAML 到证据文件。

三平台新归档已逐项核对源与实际摘要，上游固定为 v1.19.34，七份补丁与 v0.43 字节完全相同，见 [Mac](evidence/v047-core-macos-manifest.json)、[iOS 模拟器](evidence/v047-core-ios-simulator-manifest.json)与 [iOS arm64](evidence/v047-core-ios-manifest.json)清单。两端 Probe／宿主／扩展六个 Debug 产品及两端 Release 宿主／扩展构建通过；[四组包结构检查](evidence/v047-bundle-validation.json)通过，Release 两个 Mach-O 文件分别扫描，合成 QR／URI 探针标识均不存在。Release 未签名／激活，iOS arm64 仅构建，不代表物理安装。此阶段没有产品界面变更，不新增原生截图，也不沿用二维码的 ship 结论来证明 URI 界面完成。物理服务商网络、系统 TUN、Mac 视觉和跨设备 CloudKit 不由本机或模拟器证据替代。

## 后续

先扩展其余主流 URI 分支的严格语义和日志边界，再将实际转换器接入独立的文本／QR 草稿预览与明确本地导入。默认折叠完整凭据，显示实际节点数、协议与证书选项；编辑即失效、关闭即清除，不注册任意执行器。相机／照片、外部接收与快捷指令分别推进。

## 后续扩展

v0.48 已完成 [VMess、Hysteria2、TUIC v5 与 AnyTLS 严格转换底座](NODE_URI_EXTENDED_PROTOCOLS.md)，八节点混合输入通过实际 Apple ABI 和模拟器资料库往返；本记录保留 v0.47 的原始范围及历史证据。正式原生入口仍待接入。
