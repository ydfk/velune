# ADR：Mihomo 必要并发修复

更新：2026-12-13。状态：固定上游 v1.19.34，七份必要补丁已应用；原六份补丁字节与 v0.42 保持不变。当前产物不能描述为“零修改内核”。

## 问题与证据

### 日志级别

TestInvalidParsedConfigurationThenRestart 包含有效 SS 节点，但规则引用错误。解析失败后的节点 finalizer 读取日志级别，随后 executor.ApplyConfig 同时写入级别，Go race 报告竞争。桥接锁不能保护内核自己的 finalizer。

[0001 日志补丁](../patches/mihomo/0001-atomic-log-level.patch) 将普通整数改为原子读写；不改变日志等级与公开函数签名。

### 分流模式与手动选择

TestConcurrentControlStateReadsAndWrites 在固定原始模式/选择代码上，实际复现 tunnel.SetMode 与 Mode 的竞争，以及 Selector.Set 与 selectedProxy 的竞争。相同测试应用补丁后通过。桥接锁只能串行化宿主调用，无法阻止处理流量的内核读取这些字段。

- [0002 模式补丁](../patches/mihomo/0002-atomic-tunnel-mode.patch)：模式改为已有 atomic.Int32Enum，路由与日志通过 Mode() 原子读取。
- [0003 选择补丁](../patches/mihomo/0003-atomic-selector-choice.patch)：手动 Selector 的选择字符串改为已有 atomic.TypedValue，初始化、Set、ForceSet 与读取使用相应操作。

仅修复共享字段的同步，不增加协议实现或定制路由算法。自动策略组仍由内核选择，本客户端当前不对它们调用强制选择接口。通过这些测试不代表所有上游并发问题已被穷尽。

### 健康历史队列

一次未缓存的完整 Go race 在 TestControlPagesSelectionModeAndTraffic 中发现 URLTest.Now 读取 LastDelayForTestUrl 的同时，健康检查向历史队列 Put，Queue.Last 在加读锁前读取切片长度，产生竞争。

新增 TestDelayHistoryQueueConcurrentAccess 不启动网络，直接并发写入历史与读取最后一项，在原始队列上稳定复现；GORACE=halt_on_error=1 保留首个报告而不生成失控日志。应用补丁后，相同测试、实际策略组控制路径和 20 次针对性重复回归通过。

[0004 队列补丁](../patches/mihomo/0004-lock-queue-empty-check.patch) 将 Last 的判空移入读锁，并将存在同类问题的 Pop 判空移入写锁；判空与索引访问保持在同一次持锁期间。Put、Copy、Len 和队列数据结构不变，不修改协议、测速算法或代理选择算法。宿主锁无法保护健康检查自己的写入，因此不能仅通过桥接串行调用规避此问题。

### TUIC 关闭与会话生命周期（v0.40）

真实 TUIC v5 UDP 回环在读取 inputConn 时，与停止连接将该指针置空发生竞争。其 bool closed 也会由写入路径并发访问。[0005 补丁](../patches/mihomo/0005-tuic-packet-close-race.patch) 将关闭标志改为已有原子布尔，构造后的 inputConn 保持不可变；底层连接仍由 sync.Once 关闭。

错误 QUIC/UDP 请求还复现 Stop 返回后继续拨号，与下一次解析/应用 hosts、IPv6 等全局字段竞争。外层 DNS 取消后，上游 singleflight、缓存刷新和重试监视器也可能继续运行。[0006 补丁](../patches/mihomo/0006-packet-session-drain.patch) 提供可选 PacketSession，登记入队/拨号/转发/读回；DNS 上下文绑定后台任务，健康检查在构造时固定会话并登记整批执行。工作跟踪仅在启用该上下文时生效；v0.41 另外修正普通 DoT 请求的活动连接取消，见下文。薄桥接固定包栈回调归属、取消和排空后才释放旧配置/应用新状态，不采用延迟睡眠规避竞争。

QUIC 的自定义根信任顺序在桥接层通过公开 ca 接口修正，无需额外协议补丁。8 项新增顶层 Go 检查、28 个现代协议双栈正向流量子场景、14 个负向流量子场景，以及挂起 QUIC/DNS、自动健康、旧回调和容量释放均验证；原始失败、五轮确认与平台边界见[阶段记录](MODERN_PROTOCOLS_AND_LIFECYCLE.md)。

### DoT 借出连接与内部工作（v0.41）

初次加密 DNS 停止测试发现外层返回后，DoT 内部 goroutine 和借出的 TLS 连接仍活动；旧拨号读取 hosts 与下一次 ApplyConfig 竞争。空闲池重置无法结束借出的连接。现有 [0006 补丁](../patches/mihomo/0006-packet-session-drain.patch) 扩展至 dns/dot.go，内部工作登记会话租约，以不可变 activeConn 安装取消关闭回调，等待已启动的回调结束，已取消连接不归还池。普通无跟踪上下文无需 PacketSession，但活动 DoT 交换现在也响应其请求取消；不能概括为所有普通行为完全不变。

四种加密上游的查询/缓存、明确证书拒绝、握手与响应挂起时停止重启均通过，含模拟器实际 DNS 包；原始失败、五轮重复和边界见[加密 DNS 阶段记录](ENCRYPTED_DNS_AND_DOT_DRAIN.md)。补丁仍为六份，0001–0005 字节与 v0.40 相同。

### Geo 读取器所有权（v0.43）

原 Reload 不关闭旧 MMDB，ASN 懒加载失败会终止进程。[0007 补丁](../patches/mihomo/0007-embedded-mmdb-readers.patch) 仅追加可选 BindReaders，接受桥接已验证读取器，拒绝活跃覆盖，返回唯一且幂等的释放函数；原懒加载实现保持。桥接在旧会话排空后释放并清空缓存、删除目录，退休 release 不影响新绑定。详见 [Geo 实施记录](GEO_RESOURCE_PREPARATION.md)。

## 固定上游与校验边界

| 文件 | 未修改上游 SHA-256 |
| --- | --- |
| component/mmdb/mmdb.go | dbd44b54b7cf672e80f9c2d229ecd5a4e0441b1a1e2fd74cf6fd07c059f75c63 |
| log/log.go | 5ed821bf17536b7a012506baa1fe00550451c81b7f36e291799234ccdd7940df |
| tunnel/tunnel.go | bd0818dddd04779aad3f078819b3ca050bd8bdce29ba57e5a377770539278596 |
| adapter/outboundgroup/selector.go | db50ca838305e1fef4cad4b1d2a070b7043af6a61ef1192bf5516cb9553b6019 |
| common/queue/queue.go | dce56d5c8e57c4a5df35c2960ced52ee19b4441864e9908692c3321be84e71de |
| transport/tuic/v5/packet.go | 714cc1e86fa9b4af2527f6badc614ed0faa95914d95daf435dff1dfc78324825 |
| component/resolver/resolver.go | b3c418fa65fce62a71a73bad7544831d0ca6b7b470a7b809825124a84f8bc9f3 |
| dns/resolver.go | 400765c7dde15950c324ab8fce1a7dc1d7730b3c7f3bff6a85fd64e4238e2b48 |
| adapter/provider/healthcheck.go | b3108ef1530c2bb28ff75928c64dc7150e68e2bb38f4f82e110ebdaff1801c64 |
| dns/dot.go | 0c018bc055d511c0e87dfdc36c64cc4a1dcd88b6f07251a37864820749a62049 |

scripts/core_patches.py 及 core_packet_session_patch.py 记录每个文件的固定哈希、替换文本及准确出现次数。scripts/prepare-core-source.py：

1. 从固定模块读取原文，逐文件验证上述哈希。
2. 保留原有 EXPECTED_HASH 锚点并检查其与日志补丁规则一致。
3. tunnel.go 显式验证 0002 后的链式基准 4293b2570867fa0d9270697dd99cb76e75a9023f14e58e8ccf06b90dcd7a2ce0；同一补丁按显式源列表聚合多个文件，验证完整 diff 与已提交 patch 一致。
4. 在 .build/core-source 生成独立副本，比较全部文件摘要；只有列出的补丁可以不同。
5. 通过独立 modfile 构建，不修改 Go 模块缓存或原始研究检出。

构建清单列出全部七份 patch 的哈希与产物哈希。任何上游源文件、替换条件或补丁内容发生未审查变化，构建都会拒绝继续。没有删除、跳过或放宽原始源码哈希检查。

## 验证与撤回

回归覆盖日志原失败路径、模式/选择与健康历史队列并发访问、三种模式的实际 TCP 路径、选择 REJECT 后阻断及切回恢复、真实 HEAD 测试与停止取消，以及已有 TCP/UDP/DNS 和受控主流协议。

升级上游时逐项检查是否已有修复。已修复的项应删除对应补丁规则与 patch，经同样回归后再更新固定版本与哈希；不能先接受未知哈希再补验。

历史 p1/p2/p3 构建清单保留当时的补丁范围，当前构建以最新清单为准。

## 封装路线与许可

继续采用固定上游、外置薄桥接及必要最小补丁。没有采用完整第三方 Apple 内核 fork，也没有依赖私有 utun fd。

GPL 义务不因补丁很小或使用独立模块而消失。公开分发前仍需完成整体许可与对应源码交付评估；当前未公开发布。
