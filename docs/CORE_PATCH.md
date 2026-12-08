# ADR：Mihomo 必要并发修复

日期：2026-12-08。状态：固定上游 v1.19.34，四处补丁已应用并通过竞争检测。当前产物不能描述为“零修改内核”。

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

## 固定上游与校验边界

| 文件 | 未修改上游 SHA-256 |
| --- | --- |
| log/log.go | 5ed821bf17536b7a012506baa1fe00550451c81b7f36e291799234ccdd7940df |
| tunnel/tunnel.go | bd0818dddd04779aad3f078819b3ca050bd8bdce29ba57e5a377770539278596 |
| adapter/outboundgroup/selector.go | db50ca838305e1fef4cad4b1d2a070b7043af6a61ef1192bf5516cb9553b6019 |
| common/queue/queue.go | dce56d5c8e57c4a5df35c2960ced52ee19b4441864e9908692c3321be84e71de |

scripts/core_patches.py 记录每个文件的固定哈希、替换文本及准确出现次数。scripts/prepare-core-source.py：

1. 从固定模块读取原文，逐文件验证上述哈希。
2. 保留原有 EXPECTED_HASH 锚点并检查其与日志补丁规则一致。
3. 验证生成 diff 与已提交 patch 完全相同。
4. 在 .build/core-source 生成独立副本，比较全部文件摘要；只有列出的补丁可以不同。
5. 通过独立 modfile 构建，不修改 Go 模块缓存或原始研究检出。

构建清单列出全部四份 patch 的哈希与产物哈希。任何上游源文件、替换条件或补丁内容发生未审查变化，构建都会拒绝继续。没有删除、跳过或放宽原始源码哈希检查。

## 验证与撤回

回归覆盖日志原失败路径、模式/选择与健康历史队列并发访问、三种模式的实际 TCP 路径、选择 REJECT 后阻断及切回恢复、真实 HEAD 测试与停止取消，以及已有 TCP/UDP/DNS 和受控主流协议。

升级上游时逐项检查是否已有修复。已修复的项应删除对应补丁规则与 patch，经同样回归后再更新固定版本与哈希；不能先接受未知哈希再补验。

历史 p1/p2/p3 构建清单保留当时的补丁范围，当前构建以最新清单为准。

## 封装路线与许可

继续采用固定上游、外置薄桥接及必要最小补丁。没有采用完整第三方 Apple 内核 fork，也没有依赖私有 utun fd。

GPL 义务不因补丁很小或使用独立模块而消失。公开分发前仍需完成整体许可与对应源码交付评估；当前未公开发布。
