# 主流节点 URI 扩展

v0.48 实施记录，2026-12-13。扩展 [v0.47 转换底座](NODE_URI_CONVERSION.md)，不增加新 C ABI、不新增依赖，也不更改七份 Mihomo 补丁。正式宿主的节点链接预览／导入入口仍未接入；P5-04 保持未完成。

## 新增范围与保真

| 输入 | 支持子集 | 明确边界 |
|---|---|---|
| VMess JSON | V2RayN v2 JSON 的标准／URL-safe、有／无填充 Base64；TCP、HTTP header、H2、WS、HTTP Upgrade、gRPC；TLS、显式指纹和证书选项 | 拒绝重复键、尾随文档、null、未知字段、错误类型、非整数端口／alterId、无效主机及不能确认的传输组合 |
| VMess AEAD URI | UUID、auto／none／AES-128-GCM／ChaCha20-Poly1305、共用传输与 TLS／Reality 预检查 | 不接受 VLESS 专属 flow；调用上游前拒绝包含原始 URI 的已知错误日志路径 |
| Hysteria2／hy2 | TLS、SNI、ALPN、默认 443、明确 insecure、SHA-256 证书固定、up／down、Salamander | 不支持端口跳跃、Realm、Gecko；速率只接受固定上游能够表达的整数／单位，并限制运算范围 |
| TUIC v5 | UUID／密码、native／quic UDP relay、cubic／new_reno／bbr、SNI／ALPN、明确 allow_insecure | 不接受 v4 token、未知 relay／拥塞参数或 disable_sni 与显式 SNI 冲突 |
| AnyTLS | 完整 password userinfo、SNI、明确 insecure、SHA-256 证书固定 | 不接受会被内核忽略的 username:password 形式与未知字段；删除转换结果中多余 username 字段 |

SS、SS2022、VLESS 和 Trojan 保持 v0.47 子集。七个实际输出类型为 ss、vless、trojan、vmess、hysteria2、tuic、anytls；hy2 在预检查时规范为 hysteria2。协议被识别不代表全部参数或服务商实现已验收。

Hysteria2 固定转换器使用 `User.String()`，会把密码中的百分号转义保留到实际认证字符串。桥接改为使用已解码用户名及存在时的冒号／密码组合；测试同时核对 +、冒号、百分号、@、#、斜线和中文。TUIC、AnyTLS 同样要求解码后的认证文本为有效 UTF-8，不使用替代字符掩盖损失。

VMess JSON 先按键逐项检查，再构建规范 JSON 交给固定上游，确保 URI-safe 编码能被其标准 Base64 解码器读取。主机必须与构建出的 URL 主机／端口一致，不能把 JSON 主机中的 ?／# 偷换成 URL 查询或片段。WS 路径里的 ed／eh 单独检查重复、整数和控制字符；生成路径保留其余实际参数。指纹与跳过证书标志由桥接明确传递，不因为上游 JSON 分支忽略字段而静默丢失。

## 保持的边界

1 MiB 输入、16 KiB 单条、256 节点、4 MiB 有界结果，整批预检查／失败原子性、名称规范／保留名隔离、实际离线 Mihomo 校验、有限错误、原始字节摘要、取消和迟到隔离均沿用底座。普通 HTTP(S) 仍是订阅来源，不当作节点代理，也不被转换器请求。

日志测试同时订阅实际上游广播，检查畸形 VMess AEAD 与已通过现代协议校验中的合成认证标记均没有进入日志；不通过临时更改全局级别达到测试结果。JSON／查询中的未知扩展明确拒绝；没有把无法表达的功能自动降级为另一种传输或凭据。

## 已取得验证

- 387 项 Swift 全量通过，新增一项检查七种协议和证书标志；旧控制器的精确字节编辑、取消和新旧结果隔离继续通过。新增 key-path 断言最初触发 Swift Testing 宏的 rethrows 编译问题，改用普通闭包后确认通过，未为测试改变生产行为。
- 87 个 Go 普通顶层竞态测试与三个 fuzz 种子入口通过。URI 种子扩为 14 个；30 秒、两个 worker 的竞态结构变异完成 9,193 次，无崩溃。最终 vet 通过。
- URI 生成配置的实际本机虚拟 IPv4／IPv6、TCP／UDP 场景累计 52 个。新增 28 个来自 VMess JSON／AEAD TLS、AnyTLS TLS、Hy2／Salamander 和 TUIC native／quic。现代服务使用含保留符号及中文的认证值，验证真实握手而不只比较 YAML。
- TLS 流量使用本机临时 CA 并开启验证，不用 insecure 绕过。外层节点监听 IPv4 回环，后端回显保留测试目标，不能外推外层 IPv6、公网或系统 TUN。
- Mac 实际 Swift／C／Go 的八节点原文／Base64 混合列表两组往返通过，VMess JSON 与 AEAD 分列，含错误行号和私有工作目录清理。[Mac 两组 ABI 结果](evidence/v048-mac-uri-probe.json)与 [签名模拟器 16 项检查](evidence/v048-local-probe.txt)均通过；模拟器 [两组八节点结果](evidence/v048-node-uri-probe.json)确认预览不改资料库／选择／变更日志、明确保存、原文重开、无订阅 fetch 及 ABI 缓冲区边界。

[387 项 Swift](evidence/v048-swift-test-summary.json)与 [87 项 Go、三个 fuzz 入口、52 个 URI 网络子场景](evidence/v048-go-test-summary.json)均绑定本轮最终源；Go 全量没有复用测试结果缓存。三平台新归档 [Mac](evidence/v048-core-macos-manifest.json)、[模拟器](evidence/v048-core-ios-simulator-manifest.json)、[iOS arm64](evidence/v048-core-ios-manifest.json)逐项核对实际摘要与源，七份补丁与 v0.47 完全相同。两端 Probe／宿主／扩展六个 Debug 产品和两端 Release 宿主／扩展构建通过；[四组包检查](evidence/v048-bundle-validation.json)通过，Release 的两个 Mach-O 文件分别扫描且不含合成 QR／URI 探针标识。iOS arm64 仅构建，Release 未验签／激活，不证明物理安装。

最初的辅助文件生成脚本出现变量／缩进错误，造成一次缺失模块的编译失败和一次未写入源的尝试；已修复并仅以最终源的实际测试和构建结果记为通过，不把旧构建当新证据。此阶段没有产品界面变更，也不增加原生截图或新的视觉审阅结论。

## 后续

接入正式原生文本与 QR 候选入口：先转换预览，再明确导入为本地资料。输入编辑使旧预览失效，完整生成 YAML 默认隐藏，证书选项必须可见。相机／照片、系统外部接收、快捷指令、Mac 窗口／菜单栏、完整辅助功能与最终使用说明继续推进。
