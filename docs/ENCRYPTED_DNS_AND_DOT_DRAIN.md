# 加密 DNS 与 DoT 活动连接排空

v0.41 实施记录，2026-12-13。对应 F10、P2-04、P3-05 和 P7 的受控本地部分。仍使用固定 Mihomo v1.19.34 与六份必要补丁；本次扩展第六份补丁，不增加依赖、不改变公开 C ABI，也不修改产品界面。

## 真实查询与缓存

加密上游分别为 DoT、DoH HTTP/2、强制 HTTP/3 的 DoH，以及 DoQ。协议端点使用 tls://、https:// 和 quic://；字段定义参见 [Mihomo DNS 协议说明](https://wiki.metacubex.one/config/dns/type/)。强制 HTTP/3 使用固定版本实现支持的 #h3=true，不能把普通 https:// 自动视为 HTTP/3。

每个夹具仅监听 127.0.0.1 的临时端口，各自生成仅测试用的短期自签证书和对应私钥，将公共证书作为该夹具的显式信任。配置使用 resolver.velune.test 与显式 hosts 映射，bootstrap DNS 也由独立回环套接字控制，不依赖本机 53 端口、公网 DNS 或真实订阅。证书校验始终开启，不安装系统根证书。

Go 实际虚拟包栈分别发送 UDP DNS、TCP DNS 的 A 和 AAAA 查询，四种上游共 16 个正向子场景。每次查询重复两次，共 32 次虚拟查询；每种上游恰好收到四次查询，验证缓存命中与事务 ID 恢复。答案精确核对 203.0.113.77 或 2001:db8::77。服务端检查 HTTP 版本、DoQ ALPN、DNS 长度帧和规定的零事务 ID，不只断言客户端返回成功。

## 明确拒绝与停止

八个证书拒绝子场景分别使用不可信根和错误服务器名；从实际解析器取得 x509.UnknownAuthorityError 或 x509.HostnameError，并确认服务端未收到 DNS 查询。超时不计作证书拒绝证据。

每种上游与虚拟 UDP/TCP 组合分别验证两种停止阶段，共 16 个停止子场景：

- 握手已完成、查询已到达，但服务端暂不响应。
- 已实际发送 TLS ClientHello 或 QUIC Initial，握手被受控端挂起。

收到实际请求/握手后才停止，随后立即启动 hosts、IPv6 不同的配置。已建立连接的服务端必须观察到请求取消或连接关闭；TCP 未完成握手也检查对端关闭。未建立的 QUIC 只证明已发送有效 Initial、停止与下一配置的竞争回归，不宣称 UDP 对端可观察到连接关闭。受控本地停止小于一秒不是所有网络条件的时延保证。

## DoT 必要修复

初次检查发现 Stop 已返回，但 DoT 借出的 TLS 连接仍等待答案。随后该旧 goroutine 的拨号读取 hosts，与下一份配置写入竞争。关闭空闲连接池无法关闭正在借出的连接，取消外层 ExchangeContext 的等待也不能代表内部工作结束。

第六补丁扩展到 dns/dot.go：

1. 内部 goroutine 启动前登记实际工作的会话租约，结束时释放。
2. 交换开始时安装 context.AfterFunc，取消时关闭这一轮借出的连接。
3. 回调捕获不可变的 activeConn，等待已启动的关闭回调完成后再处理结果，避免与局部 conn 重新赋值竞争。
4. 已取消的连接不归还空闲池；原会话排空后才允许下一份全局配置写入。

普通无跟踪上下文仍无需建立 PacketSession；DoT 的活动连接现在也响应其请求上下文取消。不能将这项变化描述为所有非嵌入行为完全不变。协议编码、成功响应、缓存策略和证书校验未更换。固定原始哈希、替换次数、聚合 patch 与全部构建副本继续校验，见[补丁 ADR](CORE_PATCH.md)。

## Apple 调用链

iPhone 15 Pro Max / iOS 26.5 模拟器中的调试探针，实际通过 Swift PacketRuntime → C ABI → Go 内核发送 IPv4 UDP DNS 包，分别由四种加密上游返回精确 A 答案。四种服务运行在 Mac 回环端口；每份源 YAML 的 SHA-256、随机 runID 和四个独立结果写入报告，服务端也确认各自至少收到一条合法查询。

这不是 YAML 解析探针，也没有接管系统路由。四个加密 DNS 结果包含在默认 16 项探针的 Runtime 项中，另外保留机器明细；不能当成默认探针新增四个独立顶层项目。Apple 侧此次未测试 TCP DNS、AAAA、缓存、证书拒绝或停止黑洞；这些专项证据来自 Mac Go 测试。

仅 Prototypes/Apple/EncryptedDNSProbe.swift、两个 Probe 目标与 DEBUG 环境开关 VELUNE_PROBE_ENCRYPTED_DNS=1 包含此入口，正式宿主和扩展没有夹具加载入口。Go 服务端须显式编译 velune_apple_dns_fixture 标签，不进入普通回归和产品归档。私钥仅存在测试进程内存中，传入模拟器的清单只有公共根证书及合成配置。

## 复现步骤

完整本地流水线：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/verify-local.sh
```

针对性 race 重复确认：

```sh
scripts/core-go.sh test -race -json -count=5 -timeout 180s -tags no_easytier,with_low_memory -run '^TestEncryptedDNS' .
```

Apple 夹具需由开发者在已确认的模拟器上显式运行：

1. 对 Velune-iOS-Probe 使用模拟器 SDK 与本地签名构建、安装；不要选择真实设备。
2. 启动测试宿主：VELUNE_APPLE_DNS_FIXTURE_PATH 指定绝对临时路径，执行 scripts/core-go.sh test -count=1 -timeout 200s -tags no_easytier,with_low_memory,velune_apple_dns_fixture -run '^TestEncryptedDNSAppleFixtureHost$' -v .。
3. 清单生成后复制到探针 Documents/encrypted-dns-fixture.json；清理该探针的旧 probe-result.txt 和 encrypted-dns-result.json，保留其他资料。
4. 通过 simctl 以 SIMCTL_CHILD_VELUNE_PROBE_ENCRYPTED_DNS=1 启动 dev.velune.prototype；等待新报告，不并行运行原生 UI 测试。
5. 核对报告 runID、全部四份 sourceSHA256、passed=true，以及新 probe-result.txt 的 16 项通过和 Runtime 加密 DNS 标记。
6. 只有真实报告通过才把精确 runID 写入清单路径加 .done。宿主再核对全部服务端查询记录并退出。若放弃，写 runID 加 :cancel；180 秒无人确认会失败，不能用完成回执掩盖未测。
7. 保存脱敏结果和摘要，收集宿主终态后清理模拟器夹具输入/输出。

## 结果与边界

四个新增顶层 Go 检查包含 40 个功能子场景，连续五轮为 20 个顶层、200 个功能子场景通过。完整 Go 59 项顶层 race/vet、351 项 Swift、独立备份向量、三平台核心归档、六产品构建、包结构及 Mac C ABI 均通过。模拟器 16 项本地检查和四种加密上游的实际 IPv4 UDP A 查询通过。

完整摘要、早期 DoT 失败、当前归档及模拟器报告见[机器证据](evidence/p3-encrypted-dns-and-dot-drain.json)。早期失败日志按摘要保留，不把它们计作通过。

真实系统 Packet Tunnel、Mac 扩展激活、服务商网络、上游外层 IPv6/NAT64、网络切换、长期负载、物理设备内存功耗和跨设备 CloudKit 仍待验收。当前未操作真实 iPhone。MRS/Geo 等资源能力继续实施，最终操作说明按 P8-06 在实际功能完成后统一交付。
