# 现代协议与运行会话排空

v0.40 实施记录，2026-12-12 至 2026-12-13。对应 P3-05、P2-04 与 P7 的本机受控部分。产品界面没有改动；固定 Mihomo v1.19.34，既有四份补丁逐字保留，新增两份必要并发/生命周期补丁。重复确认及签名模拟器本地探针已通过，未据此勾选完整平台验收。

## 协议验证路径

Mac arm64 的实际 Go 内核从虚拟 IP 包栈接收数据，按规则进入出站协议，经回环协议服务到独立 echo 后端，再返回原包栈。服务器只绑定 127.0.0.1；目标使用保留测试网段，后端回显而不访问目标互联网。不启动第二个全局 Mihomo 运行时，不使用真实订阅、服务商凭据或用户密钥。

新增七个组合：SS 2022 的 AES-128-GCM、AES-256-GCM、ChaCha20-Poly1305，Hysteria2、Hysteria2 + Salamander，以及 TUIC v5 的 native/quic UDP relay。每项都有 IPv4 和 IPv6 虚拟目标的 TCP/UDP，共 28 个正向流量子场景；同一连接分别检查 37 与 4096 字节实际回传，包含 UDP 重组路径。节点服务端的外层网络仍为 IPv4 回环，不能将虚拟目标 IPv6 等同于公网节点 IPv6、IPv6-only 或 NAT64 已通过。

测试函数见 CoreBridge/protocol_modern_test.go。既有五项 SS/VLESS/Trojan/VMess 受控组合保留，当前范围见[协议矩阵](PROTOCOL_MATRIX.md)。

## 信任与拒绝

QUIC 代理在解析时捕获证书池。此前桥接先解析代理，随后 executor 才装载本次自定义根证书，Hysteria2/TUIC 因此拿到旧池。现在在 prepareConfiguration 中先通过公开 ca.ResetCertificate / ca.AddCertificate 建立本次原文信任，再解析代理；无效证书直接返回有限配置错误，后续原文重新建立信任范围，不继承上一份配置的自定义根。不写入系统信任库。

七个拒绝组合包含 SS 2022 错误密钥、Hysteria2/TUIC 错误密码，以及两种 QUIC 协议的错误服务器名和不可信证书。先使用实际出站适配器确认明确拒绝，再检查虚拟 IP 的 TCP/UDP 均未到达 echo 后端，共 14 个负向流量子场景。证书检查全程开启。

直接证据分别是 x509.HostnameError、x509.UnknownAuthorityError、Hysteria2 的实际 HTTP 认证拒绝状态、TUIC 的远端 AuthenticationFailed 代码，以及 SS 错误密钥后的 TCP EOF/对端重置。SS UDP 不提供错误认证回执，其超时只作为无数据回传观察，不能单凭该超时宣称已证明认证拒绝。固定上游的 HTTP 错误前缀仅用于合成测试，不进入产品错误解析器。

## 停止与下一次启动

首批负向 UDP 流量暴露旧任务在 Stop 返回后继续拨号，与下一次 ParseRawConfig / ApplyConfig 的 hosts、IPv6 等全局写入竞争。仅关闭统计连接不能覆盖尚未形成 tracker 的拨号。

第六补丁加入可选 PacketSession：UDP 在入队前归属并登记，初步处理、拨号、转发及读回任务在同一会话中排空；TCP 处理受该会话取消控制。桥接在解析新运行配置之前创建会话，以便自动健康检查在构造时固定原会话。网卡回调另由薄桥接固定原会话，迟到的 TCP/UDP/准备/错误回调不能借用新会话。

DNS 的原始调用取消不足以结束上游 singleflight、缓存刷新、fallback 分支及重试监视器。上下文中的可选工作跟踪器把这些后台任务保留在原会话；普通单次请求取消仍允许同会话内缓存工作，会话停止则统一取消并等待。自动健康检查整批执行也登记，不能在下次配置写入时继续读取旧全局状态。未启用该嵌入会话的普通上游使用保留既有上下文行为。

原生虚拟网卡 DNS 接力通过公开 resolver.RelayDnsPacket 完成，最多 64 项并发；超额输入释放，取消后不写回。TCP DNS 继承相同会话。停止顺序为拒绝新增并取消会话、关闭 Flow/包栈、排空所属任务，再释放连接、控制任务、resolver、executor 和配置；启动失败也先排空再释放已解析对象。

黑洞测试先确认实际 QUIC 或 DNS 请求已经发出，自动健康测试先确认实际 HTTP 请求已到达，再执行停止和立即启动不同配置；受控环境下检查停止小于一秒。该阈值不是对所有真实网络条件的时延承诺。另有旧回调拒绝、DNS 容量释放、跨源信任清空与无效证书测试。

## 必要补丁与构建保护

- [0005](../patches/mihomo/0005-tuic-packet-close-race.patch)：TUIC v5 关闭标志使用现有原子布尔；连接指针在构造后保持不可变，关闭底层连接而不在并发读取时置空。
- [0006](../patches/mihomo/0006-packet-session-drain.patch)：会话任务取消/排空及 DNS/健康检查的原会话归属；不增加协议实现或更换路由算法。

[补丁 ADR](CORE_PATCH.md)记录八个受影响上游文件的原始 SHA-256。新脚本支持显式链式基准与同一补丁的多个文件；tunnel.go 先应用既有 0002，再以其固定摘要为 0006 的基准。全部源码、准确替换次数、聚合 diff 和构建副本逐项检查，未删除旧哈希保护。额外未列出文件和错误链式基准均有实际拒绝检查，原四份 patch 的字节与 v0.39 相同。

## 验证进度

一次完整 Go race/vet 已通过，55 个顶层 Go 检查全部通过，其中本轮新增 8 个；28 个现代协议正向、14 个负向流量、挂起 QUIC/DNS、自动健康与旧回调场景在内。完整 verify-local.sh 已通过 351 项 Swift（63 Tunnel、55 Sync、233 Configuration）、独立备份向量、Go race/vet、三平台归档、六产品构建、包结构和 Mac Swift/C/Go ABI 检查。

首轮五次重复测试有一次在创建 TUIC 测试服务前遇到 TCP/UDP 端口空间碰撞，并非协议负载或竞争错误；修正夹具只对 EADDRINUSE 有界重选端口，保持产品源码不变。重新五轮确认全部通过（7 个专项顶层检查各 5 次，共 35 次顶层通过），随后 55 项 Go 顶层检查的完整 race/vet 再次通过。签名探针在指定 iPhone 15 Pro Max / iOS 26.5 模拟器实际运行，16 项本地服务检查全部通过。历史初始失败和所有后续结果在最终机器记录中保留，不把早期部分通过写为整组通过。

## 边界与后续

这里证明固定内核在本机受控条件下的具体协议变体、信任及停止行为。Apple 三平台编译和通用服务探针另行记录，不等于新协议在真实 iPhone 系统 TUN 或服务商网络上已验收。VLESS Reality/Vision/WS/gRPC、其他传输、更多 SS 插件/多用户、Hysteria2 端口跳跃/Realm/Gecko、TUIC v4/0-RTT、DNS over TLS/HTTPS/QUIC 等其他上游传输的专项停止验收、节点外层 IPv6、NAT64、移动切换、长时负载、物理内存和跨设备 CloudKit 继续待办。

沿用 v0.38 记录的 SwiftUI frame 警告归因限制；本阶段无产品视图改动，也没有重复视觉验收。最终使用说明仍按 P8-06，在实际实现与平台验收基础上统一交付。

完整机器记录见[本阶段证据](evidence/p3-modern-protocols-and-lifecycle.json)，包含源码/归档清单、验证命令与日志哈希、早期失败、重复结果、实际探针和未验证范围。

## v0.41 后续更新

上述 v0.40 证据保持原样。其待办中的 DNS over TLS/HTTPS/QUIC 专项已由[加密 DNS 与 DoT 排空](ENCRYPTED_DNS_AND_DOT_DRAIN.md)补上受控本地范围：四种上游、缓存、明确证书拒绝、挂起停止与重启，以及 iOS 模拟器实际 IPv4 UDP A 查询。第六补丁现增加 dns/dot.go，受影响上游文件增至九个；未启用跟踪器仍无需 PacketSession，但普通 DoT 活动交换也响应取消。真实系统 TUN/移动网络等原有边界继续保留。
