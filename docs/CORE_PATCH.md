# ADR：Mihomo 日志级别原子读写

日期：2026-12-08。状态：已应用并通过回归。

## 问题与证据

TestInvalidParsedConfigurationThenRestart 使用包含有效 SS 节点、但规则引用错误的配置。解析失败后，节点对象由 Go finalizer 释放；随后再次启动时，上游 executor.ApplyConfig 写入日志级别，finalizer 同时通过 log.Debugln 读取该变量。

Go race 检测明确报告 log/log.go 的 SetLevel 和 print 发生竞争。仅在桥接层加锁无法保护上游 finalizer；显式释放成功解析的配置可以减少残留，但不能取得解析失败时的所有中间对象。

## 决策

保留固定上游，加入 [单文件补丁](../patches/mihomo/0001-atomic-log-level.patch)：

- 将日志级别从普通整数改为 atomic.Int32。
- 初始化、读取、设置均使用原子操作。
- 不改变日志等级定义和公开函数签名。

这是编译时的上游改动，因此当前产物不能描述为“零修改内核”。协议与路由实现没有增加定制修改。

## 构建与审计

scripts/prepare-core-source.py 从固定 Go 模块取得源文件，检查原始 SHA-256：

    5ed821bf17536b7a012506baa1fe00550451c81b7f36e291799234ccdd7940df

随后验证生成差异与已提交 patch 一致，在 .build/core-source 生成独立源码副本，并比较全部文件哈希，确保副本仅包含已记录补丁。使用独立 modfile 编译，不改模块缓存或 .build/research 的上游检出。

Go 禁止对 GOMODCACHE 使用 overlay，因此未采用 overlay 方案。正式入口是 scripts/core-go.sh 与 scripts/build-core-probe.sh。

## 回归与撤回

完整 race 测试覆盖原先失败路径、配置重启、实际 TCP/UDP/DNS 和本地主流协议。通过不代表上游所有并发问题都已排除。

升级上游时先验证该问题是否已修复。若上游已提供正确原子读写，删除本补丁与准备脚本的相关替换规则，再运行相同回归。原始源文件哈希改变时构建会拒绝继续，要求重新审查。

## 与其他封装路线的比较

| 路线 | 维护范围 | 当前决定 |
| --- | --- | --- |
| 直接启动桌面二进制 | 不能作为 iOS 扩展的进程模型 | 不采用 |
| 采用完整第三方 Apple 内核 fork | 包含额外桥接与上游差异，需逐项审计和跟进 | 暂不采用，未声称已完成审计 |
| 固定上游 + 外置薄桥接 + 必要最小补丁 | 可明确列出和重放差异 | 采用，真机性能仍待验证 |

GPL 许可义务不因补丁很小或使用独立模块而消失。项目保留上游许可证和补丁来源，公开分发前再完成整体许可评估。
