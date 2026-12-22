# 微澜 Velune 双端重构交付证据表

日期：2026-12-22（Asia/Shanghai）  
基线：`97099a7` 加当时工作区 70 个修改文件与 14 个未跟踪文件（全部保留，未执行 `reset`/`clean`/强拉）。  
工具链：Xcode 27.3 (`27C47`) · Go `1.27.5 darwin/arm64` · Mihomo `v1.19.34`（7 份既有补丁未增改）。

## 1. 交付点与核心变更

| 里程碑 | 关键变更 | 验证状态 |
| --- | --- | --- |
| R0 基线保全 | 保存 [redesign-baseline.json](redesign-baseline.json)，确认基线测试全部通过 | 已验证 |
| R1 统一尝试追踪 | 新增 `ConnectionAttemptTrace.swift`；升级 `TunnelIdentifiers.swift`、`TunnelController.swift`（`attemptID`、`onSessionConfirmed`、`onAttemptFinished`、单调耗时、首个失败保留）、`DiagnosticReport.swift`（`recentAttempt` 与 `clipboardSummary()`） | 已验证（21/21 Swift 测试通过） |
| R2 最小合成配置边界 | 扩展 `CoreBridge/local_proxy_test.go` 覆盖 DIRECT、SS/VLESS/Trojan 代理、REJECT（502 拦截）及 mode 切换 | 已验证（Go `-race` 1.723s 通过） |
| R3 快启动与不可变版本 | 新增 `RuntimeAdaptation.swift`（`RuntimeVersionKey` 确定性 UUID v5、`AdaptationReport`）；升级 `RuntimeSnapshot.swift`（`last-known-good`、零复制 `saveCandidateFromLocations`、`prune()`）、`PreparedProfileCache.swift`（`schemaVersion: 3` 兼容 `1/2`、`loadRuntimeBuild` 只读最小集、隔离损坏目录）、`CoreConfigurationPreparer.swift`（滑动窗口 4 并发去重、进度上报）、`PreparedConfigurationService.swift`（拆开只读入口与同输入去重构建入口） | 已验证（Swift 24/24 缓存/快照测试 + 20 次热路径基准） |
| R4 Mac 隔离校验与代理闭环 | 新增无特权 `VeluneCoreWorker`（`app-sandbox` + `inherit`，无网络权限）与 `MacCoreWorkerExecutor.swift`；重构 `MacProxyIPC.swift`、`ProxyAgent/main.swift`、`MacProxyDriver.swift`（15 项细化错误码、只读启动检出遗留租约、回环 `CONNECT` 探针、恢复确认前不关监听、主网络服务切换安全恢复） | 自动化与隔离实测通过；真实 `SMAppService` 授权与写网络设置**待用户实测** |
| R5 iPhone/Mac TUN 驱动与扩展 | 重构 `SystemTunnelDriver.swift`（`.NEVPNConfigurationChange` 重载、多份 VPN 冲突、保留 NSError 域/码）与 `PacketTunnelProvider.swift`（按受控 `revisionID` 读取候选、无参数读 `last-known-good`、全阶段耗时 `TunnelStartupTrace`） | 双端构建与 bundle 校验通过；真实 iPhone VPN/TUN **待用户真机实测** |
| R6 双目标适配与 Geo 基线 | `CoreBridge/resource_compile.go` 拆分 `apple-tunnel` / `mac-local-proxy` 适配与脱敏 `AdaptationReport`；新增 `VeluneCompileResourcesForTarget` 并重编三端 `libVeluneProbe.a`；新增 `GeoBaselineStore.swift`（绝不覆盖自定义 `geox-url`） | 已验证（Go `-race` 与 `vet` 全部通过） |
| R7 双端界面重构 | 移除大面积渐变波纹横幅与冗余教学文案；紧凑状态与主按钮、节点、分流、配置选择、轻量网络活动；Mac 顶栏接入切换、宽屏两列/空态居中、三组菜单栏；失败仅就地展示一次并带恢复按钮与一键复制脱敏诊断；导入遮罩实时显示阶段进度 | 双端构建通过；核心 iOS UI 回归结果见下 |

## 2. 自动化测试与基准结果

| 测试项 | 变更前 | 变更后 | 实测耗时 / 关键数据 | 证据 |
| --- | --- | --- | --- | --- |
| Swift Package 全量测试 | 274/274 | **278/278 通过（54 suites）** | 8.394s，0 失败 | `python3 scripts/test-swift.py` |
| 热连接本地路径基准（20 次） | 随机版本每次重读全量资源并复制 | **确定性版本零复制复用 + `prune()`** | `p50=2.65ms` `p95=5.03ms` `max=5.03ms` `dirs=1`（0 远程请求、0 重编译、0 目录重建） | `HOT_CONNECT_BENCHMARK` |
| Go CoreBridge `-race` 与 `vet` | 通过 | **全部通过，0 race，0 warning** | 14.160s | `scripts/core-go.sh test -race` |
| T01–T03 本地代理分流 | 仅基础 HTTP/HTTPS | **SS/VLESS/Trojan + DIRECT/PROXY/REJECT + 模式切换全过** | 1.723s | `TestLocalProxyDirectNodeAndRuleRouting` |
| T06 Mac 运行 A + 并发校验 B | 同进程直接报 `ErrAlreadyRunning` | **同进程仍保持互斥(3)；`VeluneCoreWorker` 子进程成功编译/建目录，A 转发 0 中断** | `inProcessStatus=3 workerPlan=34B workerCompiled=249B workerCatalog=690B` | `/tmp/velune-isolation-check` 实测 |
| ProxyAgent 纯字典与 IPC 编解码 | 基础字典校验 | **覆盖 5 类冲突、部分被改写保守恢复、端口边界、新回复编解码** | 通过 | `Tests/ProxyAgentTests/main.swift` |
| 备份向量一致性 | 通过 | **通过** | 通过 | `scripts/verify-backup-vector.py` |
| 双端 Xcode 全量构建 | 需重编 | **iOS 三目标 + Mac 三目标（含 `VeluneProxyAgent`、`VeluneCoreWorker`）全部成功** | 0 error | `verify-app-bundle.py ios/macos` |
| iOS 模拟器核心 UI 回归 | — | **3/3 通过**（`testDashboardRoutesAndMode` 20.280s、`testDashboardImportShortcutsDarkLarge` 19.201s、`testURLOnlyImportWithAutomaticName` 26.724s） | `TEST SUCCEEDED` | `Velune iPhone 15 Pro Max` |

### 三端静态库校验摘要

- `artifacts/core/macos/libVeluneProbe.a`: `ae02337f5afd9e34e1928fc0b40462dbace2d95634550e777761b5ecc46beedd`
- `artifacts/core/ios-simulator/libVeluneProbe.a`: `b528c84159321ae0d8afbc403db448b121b12aae4ca642d512f33eccdc4233ee`
- `artifacts/core/ios/libVeluneProbe.a`: `e9658b8994e427b563a28a5a51d87de4efe31b1758c0a90981e6338fd642b28e`

### 产物结构验证

- iOS：`Velune.app` (`dev.velune`) 内嵌 `PlugIns/Velune-iOS-Tunnel.appex` (`dev.velune.tunnel`, `arm64`)，无测试夹具泄露。
- Mac：`Velune.app` (`dev.velune`) 内嵌 `Contents/PlugIns/Velune-Mac-Tunnel.appex` (`dev.velune.tunnel`, `arm64`)、`Contents/MacOS/VeluneProxyAgent` (`arm64`)、`Contents/MacOS/VeluneCoreWorker` (`arm64`) 与 `Contents/Library/LaunchAgents/dev.velune.proxy.plist`。

## 3. 未验证项（需真机或用户授权实测）

1. **Mac 真实系统代理 6 步端到端**：开发签名安装到 `/Applications` 后，实测 `SMAppService` 注册/批准、授权弹窗、写入/回读、真实 Safari 请求经选定节点、断开与强杀恢复、Wi-Fi ↔ 有线切换恢复。
2. **iPhone 真机 Packet Tunnel 四级阶梯**：最小直连 → 单节点（SS/VLESS/Trojan）→ 规则集 → Geo 的真机启动、`TunnelStartupTrace` 耗时、峰值内存与首个请求路径。
3. **Mac TUN（`appex`）签名激活与转发**：需真机授权确认，对外分发仍按 TN3134 另行规划。
4. **T10 第三方客户端对照**：需用户在相同受控合成样例与真实网络条件下与 Clash Verge Rev / ClashMi 对照。
5. **跨设备 iCloud 同步**：需两台真实设备与已开通 CloudKit 容器验证。

## 4. 回答交接书三个核心问题

1. **导入后是否可直接连接，初次还需要什么系统授权？**  
   导入完成时已自动为当前目标构建并校验不可变运行版本，回到概览即可直接点「连接」。Mac 系统代理首次需要允许后台项目（`SMAppService`）与修改网络偏好设置（无需 VPN 配置）；iPhone 与 Mac TUN 首次需要允许添加 VPN 配置。
2. **相同配置热连接要多久，能否证明请求通过选定节点？**  
   本机 20 次基准中，热连接读取已发布版本 + 零复制复用 + 清理的本地耗时为 `p50=2.65ms`、`p95=5.03ms`、`max=5.03ms`（0 远程请求、0 重编译、0 目录重建）。Go 端已通过 SS/VLESS/Trojan 受控节点与规则/全局/直连模式真实转发验证；真实公网节点耗时与出口需真机/真实代理授权后实测。
3. **若失败或退出，能否安全恢复原网络，下一步该在哪里处理？**  
   Mac 系统代理断开或切网时先恢复并回读确认再关闭监听，恢复失败保持本地监听不令用户断网，并在概览与菜单栏就地提示「恢复系统代理」；启动时若检出遗留租约也会只读提醒。所有连接失败仅就地展示一次，提供可执行恢复按钮（登录项/VPN/网络设置/重试准备/切换节点）和一键「复制脱敏诊断」。

## 5. 回滚说明

本轮未执行任何破坏性 Git 操作，未改动 Mihomo 上游与 7 份既有补丁，且 `PreparedProfileCache` 保持对旧版 `schemaVersion: 1/2` 缓存与旧指针文件的向后兼容，`SnapshotStore` 保留 `active-snapshot.json` 与 `previous-snapshot.json` 向后兼容。如需回退，可按文件恢复修改或重新运行旧版构建包，无需清空用户资料库。
