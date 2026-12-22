# 正式宿主与连接控制

状态：已完成双端架构重构（R0–R8），包含不可变确定性运行版本、双目标配置适配（`apple-tunnel` / `mac-local-proxy`）、统一尝试追踪诊断、Mac 隔离校验进程（`VeluneCoreWorker`）及代理助手细粒度状态闭环。真实 iPhone TUN 流量、Mac 真实后台授权与网络偏好写入、真实订阅网络对照及跨设备 CloudKit 同步仍待真机与用户授权实测。

## 工程与包

| Scheme / Target | 产物与角色 |
| --- | --- |
| Velune-iOS | `Velune.app` (`dev.velune`)，内嵌 `PlugIns/Velune-iOS-Tunnel.appex` (`dev.velune.tunnel`) |
| Velune-Mac | `Velune.app` (`dev.velune`)，内嵌 `Contents/PlugIns/Velune-Mac-Tunnel.appex` (`dev.velune.tunnel`)、`Contents/MacOS/VeluneProxyAgent`、`Contents/Library/LaunchAgents/dev.velune.proxy.plist` 与无特权隔离计算进程 `Contents/MacOS/VeluneCoreWorker` |
| Velune-iOS-Tunnel / Velune-Mac-Tunnel | `dev.velune.tunnel`，Apple `appex` Packet Tunnel 扩展 |
| VeluneProxyAgent | `dev.velune.proxy`，Mac 用户级系统代理助手（`SMAppService` + 双向签名 XPC） |
| VeluneCoreWorker | `dev.velune.coreworker`，Mac 无特权、无网络权限的短生命周期校验/编译/目录构建 Helper |
| Velune-iOS-Probe / Velune-Mac-Probe | 保留技术探针，与正式 App 资料分开 |
| Velune-iOS-UITests | iPhone 模拟器操作测试 |

> 注：`Apple/Host/MacExtensionActivator.swift` 当前仅作未来 Developer ID `systemextension` 部署参考保留，正式开发包使用 `appex`（参见 Apple TN3134）。

运行 `scripts/verify-app-bundle.py ios|macos /path/to/Velune.app` 可核验扩展、Helper、LaunchAgent、标识及 `arm64` 架构。打包校验不等同于签名激活或真实联网验证。

## 双执行路径

1. **配置变化路径（构建与发布）**：下载或读取原文 → 解析依赖与本地附件 → 滑动窗口 4 并发去重下载（默认公共 Geo 优先命中本地校验基线，绝不覆盖自定义 `geox-url`）→ 按目标（`apple-tunnel` 或 `mac-local-proxy`）编译与校验并输出脱敏 `AdaptationReport` → 独立构建离线节点目录（目录失败不阻挡运行版本）→ 以确定性 `RuntimeVersionKey` 原子发布到 `PreparedProfileCache`（`schemaVersion: 3`，兼容读取 `1/2`）。
2. **点击连接路径（只读快启动）**：按当前配置和目标只读调用 `readySnapshot`（零远程下载、零全量重编译、零离线目录重建；缓存超过 1 小时仍立即连接并在稳定后异步后台刷新候选）→ `saveCandidateFromLocations` 复用已存在不可变目录（零复制）→ 提交 `attemptID` 与 `revisionID` → 平台接入与会话确认 → 原子写入 `last-known-good-snapshot.json` 并调用 `SnapshotStore.prune()` 回收孤儿与暂存目录。

## 平台接入边界

- **Mac 系统代理**：与 TUN 彻底解耦，系统代理路径零 VPN API 调用。连接前执行只读冲突预检，启动回环内核后执行本地 `CONNECT` 探针自检，再由 `VeluneProxyAgent` 事务内二次核对、持久化租约、写入/提交/应用并独立回读确认。断开时先恢复并回读确认再关闭监听，恢复失败保持监听防止断网；监听主网络服务切换并安全恢复旧服务代理。
- **Mac 同进程隔离**：`VeluneCoreWorker` 在独立子进程内运行规划、编译、校验、目录构建与 URI 转换，宿主运行配置 A 的系统代理期间可并发校验配置 B 而不触发 `ErrAlreadyRunning`。
- **iPhone 隧道 / Mac TUN**：`SystemTunnelDriver` 监听 `.NEVPNConfigurationChange` 并细分读、多份配置冲突、保存、重载、启动错误码（保留脱敏错误域与数值码）。扩展优先按 `options["revisionID"]` 受控读取候选快照，无参数恢复读 `last-known-good-snapshot.json`，并在每阶段写入含 `attemptID` 与单调耗时的 `TunnelStartupTrace`。

## 复现命令

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
python3 scripts/generate-prototype-project.py
python3 scripts/test-swift.py
scripts/core-go.sh test -race -tags no_easytier,with_low_memory ./...
scripts/core-go.sh vet -tags no_easytier,with_low_memory ./...
```

相关证据见 [redesign-delivery.md](evidence/redesign-delivery.md)。
