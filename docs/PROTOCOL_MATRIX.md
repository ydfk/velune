# 协议与平台验证矩阵

更新：2026-12-08。基线：Mihomo v1.19.34 + 单文件日志原子读写补丁。

## 当前本机受控测试

测试函数：CoreBridge/protocol_test.go 的 TestMainstreamProtocolsOverPacketFlow。每个场景都经过原始 IP 包、Mihomo 路由、出站协议和本地协议服务，不以 YAML 解析成功代替联网。

| 协议变体 | TCP | UDP | TLS 校验 | 测试范围 |
| --- | --- | --- | --- | --- |
| SS AES-128-GCM | 通过 | 通过 | 不适用 | 本机受控服务 |
| VLESS TCP | 通过 | 通过 | 不适用 | 本地明文测试服务显式允许无 TLS |
| VLESS TCP + TLS | 通过 | 通过 | 开启，通过 | 临时本地证书 |
| Trojan + TLS | 通过 | 通过 | 开启，通过 | 临时本地证书，显式 SNI |
| VMess TCP / alterId 0 | 通过 | 通过 | 不适用 | 本机受控服务 |

服务端 echo 使用独立测试后端，未启动第二个全局 Mihomo 运行时。目标为保留测试网段，服务器仅监听回环地址。未访问互联网代理或使用用户凭据。

## 其他集成场景

| 场景 | 结果 | 说明 |
| --- | --- | --- |
| IPv4 TCP/UDP DIRECT | 通过 | 合成域名映射到本地 echo |
| IPv6 TCP/UDP DIRECT | 通过 | 同上，验证双栈数据包 |
| DNS | 通过 | 虚拟 DNS 地址转发到本地受控解析器 |
| 无效规则配置后重启 | 通过 | 包含实际节点和异步清理，race 回归 |
| Swift C ABI 加载/超时/停止/重启 | Mac 与模拟器通过 | 尚未接管系统路由 |

## 保持未验证

- SS 2022、其他加密及插件组合。
- VLESS Reality、Vision、WS、gRPC 等组合。
- Trojan WS/gRPC、VMess 其他传输。
- Hysteria2、TUIC。
- 真实服务商配置、IPv6-only/NAT64、长时负载与移动网络变化。
- 系统 Packet Tunnel 与签名扩展的端到端连接。

后续按实际需要补齐有效组合。不能根据上表宣称所有协议参数或所有 Apple 平台已经完整支持。
