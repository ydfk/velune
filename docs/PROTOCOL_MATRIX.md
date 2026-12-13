# 协议与平台验证矩阵

更新：2026-12-13，v0.48。基线：Mihomo v1.19.34 + 七份已记录必要补丁，含 TUIC／会话排空及 v0.43 MMDB 所有权；本轮不增加补丁，见[补丁 ADR](CORE_PATCH.md)。

## 当前本机受控测试

Mac arm64 实际运行 CoreBridge/protocol_test.go、protocol_modern_test.go 与 node_uri*_flow_test.go。每个流量场景经过虚拟 IP 包、Mihomo 路由、真实出站协议与本地协议服务，再由独立 echo 后端返回，不以 YAML 解析成功代替流量验证。

表中的 IPv4/IPv6 是虚拟包栈与协议内目标地址；外层节点仍监听 IPv4 回环。后端回显，不拨号保留测试目标或公网，不能外推节点外层 IPv6、真实互联网或系统 TUN。

| 协议变体 | TCP 虚拟目标 | UDP 虚拟目标 | TLS 校验 | 测试范围 |
| --- | --- | --- | --- | --- |
| SS AES-128-GCM | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 不适用 | 含 URI 生成配置 |
| VLESS TCP | IPv4 通过 | IPv4 通过 | 不适用 | 本地明文测试显式允许无 TLS |
| VLESS TCP + TLS | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | 临时根证书，含 URI 生成配置 |
| Trojan + TLS | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | 临时根证书／SNI，含 URI 生成配置 |
| VMess TCP / alterId 0 | IPv4 通过 | IPv4 通过 | 不适用 | 既有受控服务 |
| VMess TCP + TLS / alterId 0 | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | JSON／AEAD URI 两种生成形式，JSON 显式 Firefox 指纹 |
| AnyTLS + TLS | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | URI 完整密码，本机实际服务／UDP over TCP |
| SS 2022 Blake3 AES-128-GCM | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 不适用 | 随机合成 16 字节密钥 |
| SS 2022 Blake3 AES-256-GCM | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 不适用 | 随机合成 32 字节密钥 |
| SS 2022 Blake3 ChaCha20-Poly1305 | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 不适用 | 随机合成 32 字节密钥 |
| Hysteria2 | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | HTTP/3，本地临时证书 |
| Hysteria2 + Salamander | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | 显式合成混淆密码 |
| TUIC v5 / native UDP relay | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | UUID/密码，关闭 0-RTT |
| TUIC v5 / quic UDP relay | IPv4/IPv6 通过 | IPv4/IPv6 通过 | 开启，通过 | UUID/密码，关闭 0-RTT |

新增组合各检查 37 与 4096 字节回传，包含 UDP 重组。服务端只绑定回环，不启动第二个全局 Mihomo 运行时，不使用真实订阅或用户凭据。

v0.47–0.48 增加 URI 生成配置的 52 个明确双栈 TCP／UDP 子场景，包含保留符号／中文的 Hy2 和 TUIC 认证值，详见 [URI 扩展记录](NODE_URI_EXTENDED_PROTOCOLS.md)与 [机器证据](evidence/v048-go-test-summary.json)。该增量不把本地正向握手扩写为所有参数、拒绝或 Apple 实机验收。

## 拒绝、信任与停止

新增 7 个拒绝组合、14 个虚拟 IPv4 TCP/UDP 负向流量子场景。直接出站先确认错误服务器名、不可信证书、Hysteria2 HTTP 认证拒绝、TUIC AuthenticationFailed 和 SS 错误密钥后的 TCP 关闭，再断言后端没有收到错误候选的数据。SS UDP 没有认证错误回执，不能单凭超时证明认证拒绝。

挂起 QUIC/DNS、自动健康检查、旧包栈回调、DNS 64 并发容量释放及源间证书池重置均有专项检查。停止后立即加载不同 hosts/IPv6 配置，完整 race/vet 通过；新协议和停止相关检查五轮重复确认通过。完整过程、早期失败和范围见[实现记录](MODERN_PROTOCOLS_AND_LIFECYCLE.md)与[机器证据](evidence/p3-modern-protocols-and-lifecycle.json)。

## 加密 DNS

以下 Go 流量使用 Mac arm64 虚拟 IPv4 UDP/TCP 查询，分别检查 A/AAAA 答案和重复查询缓存。外层上游均为 IPv4 回环，证书校验开启。

| 上游 | UDP/TCP 查询、A/AAAA 和缓存 | 不可信根/错误服务器名 | 响应挂起/握手挂起后的停止重启 | iOS 模拟器 Swift/C/Go |
| --- | --- | --- | --- | --- |
| DoT | 通过 | 明确 x509 错误 | 两种虚拟传输均通过 | IPv4 UDP A 通过 |
| DoH HTTP/2 | 通过，服务端核对 HTTP/2 | 明确 x509 错误 | 两种虚拟传输均通过 | IPv4 UDP A 通过 |
| DoH HTTP/3 | 通过，显式强制并核对 HTTP/3 | 明确 x509 错误 | 两种虚拟传输均通过 | IPv4 UDP A 通过 |
| DoQ | 通过，核对 ALPN/帧/零 ID | 明确 x509 错误 | 两种虚拟传输均通过 | IPv4 UDP A 通过 |

共 40 个 Go 功能子场景，五轮 200 次通过。初测 DoT 借出连接和内部 goroutine 在停止后存活，已通过第六补丁修复并重新确认。未完成 QUIC 握手时只核对有效 Initial、停止和下一配置 race，不宣称 UDP 对端已观察到关闭。模拟器侧只测表列 UDP A，其他专项来自 Go；真实系统 DNS/TUN、外层 IPv6 和网络变化待验。详见[实施与复现](ENCRYPTED_DNS_AND_DOT_DRAIN.md)、[机器证据](evidence/p3-encrypted-dns-and-dot-drain.json)。端点类型参见 [Mihomo DNS](https://wiki.metacubex.one/config/dns/type/)。

## 其他集成场景

| 场景 | 结果 | 说明 |
| --- | --- | --- |
| IPv4 TCP/UDP DIRECT | 通过 | 合成域名映射本地 echo |
| IPv6 TCP/UDP DIRECT | 通过 | 双栈虚拟包路径 |
| DNS | 通过 | 虚拟 DNS 地址接力到本地受控解析器，新增取消排空 |
| 外部 MRS domain/ipcidr 规则 | 本机双栈 TCP/UDP 通过；模拟器准备/缓存/读取/加载通过 | 受有界冻结限制，详见 [MRS 准备](MRS_RULE_PREPARATION.md) |
| 无效规则配置后重启 | 通过 | 实际节点及异步清理，race 回归 |
| Swift C ABI 加载/超时/停止/重启 | Mac 与模拟器通过 | 通用本地运行时，未接管系统路由 |
| Apple 三平台核心归档 | 构建通过 | arm64 macOS、iOS Simulator、iOS；不等于设备流量已通过 |

## 保持未验证

- SS 多用户、其他加密及插件组合。
- VLESS Reality、Vision、WS、gRPC；Trojan WS/gRPC、VMess 其他传输。
- Hysteria2 端口跳跃、Realm、Gecko 及其他速率/负载组合。
- TUIC v4、0-RTT 和其他拥塞组合。
- AnyTLS 的明确认证／证书拒绝、长时会话复用及其他传输／参数组合。
- 真实服务商配置、外层 IPv6、IPv6-only/NAT64、长时负载、移动网络变化。
- 新增协议的真实 iPhone 系统 Packet Tunnel 与签名 Mac 扩展端到端流量。

不能将具体组合的本机验证写成全部协议参数或全部 Apple 平台完整支持。主计划 P3-05 保持未完成。

既有配置参考：[Shadowsocks](https://wiki.metacubex.one/config/proxies/ss/)、[Hysteria2](https://wiki.metacubex.one/config/proxies/hysteria2/)、[TUIC](https://wiki.metacubex.one/config/proxies/tuic/)。实际服务构造仍以固定上游源码和测试结果为准。
