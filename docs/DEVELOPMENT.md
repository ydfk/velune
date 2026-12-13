# 开发与运行

项目目录 velune，Git main 已初始化。当前没有远程；配置远程后，继续修改前先拉取并保留本地改动。

范围：[主计划](../VELUNE_PLAN.md)。进度与限制：[P1 记录](P1_FEASIBILITY.md)。

## 一次执行本机验证

    scripts/verify-local.sh

该命令执行 Swift 测试、独立 Go/Python 加密备份向量、Go race/vet、三平台 arm64 静态库、iOS/Mac App 和隧道扩展构建，以及 Mac CLI 实际调用。不会安装真实设备、激活系统 VPN 或上传配置。

首次需要下载固定依赖。只读原始模块，通过独立源码副本应用 [必要并发补丁](CORE_PATCH.md)。不要把直接 go test 的原始上游结果当成补丁版结果。

## 单项命令

    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    python3 scripts/test-swift.py
    python3 scripts/verify-backup-vector.py
    scripts/core-go.sh test -race -tags no_easytier,with_low_memory ./...
    scripts/core-go.sh vet -tags no_easytier,with_low_memory ./...
    scripts/build-core-probe.sh macos
    scripts/build-core-probe.sh ios-simulator
    scripts/build-core-probe.sh ios
    python3 scripts/generate-prototype-project.py

构建清单位于 artifacts/core/<target>/build-manifest.json，包含源与产物哈希。构建产物、源码副本和本机签名均不提交。

## Xcode 目标

打开 [VelunePrototype.xcodeproj](../VelunePrototype.xcodeproj)，先构建对应静态库：

| Scheme | 用途 |
| --- | --- |
| Velune-iOS-Probe | iOS 技术验证页面 |
| Velune-Mac-Probe | macOS 技术验证页面 |
| Velune-iOS | 正式 iPhone 宿主，嵌入 Packet Tunnel |
| Velune-Mac | 正式 Mac 宿主，嵌入 system extension |
| Velune-iOS-Tunnel | iOS Packet Tunnel app extension，可独立构建 |
| Velune-Mac-Tunnel | macOS system extension，可独立构建 |

隧道已嵌入正式宿主并检查包结构；真实签名与系统激活尚待验证。正式宿主和连接模块见 [宿主说明](HOST_AND_TUNNEL.md)。当前扩展要求启用 DNS，接受静态配置与准备完成的 inline provider 配置；外部 provider 必须先经宿主冻结，详见 [资源准备](PROVIDER_RESOURCES.md)。

最低系统 26、arm64；当前 Xcode 27.2、Swift 6.4.2、Go 1.26.5。通过 DEVELOPER_DIR 指定 Xcode，不修改全局设置。

## 配置快照 API

VeluneConfiguration 提供 SnapshotStore 和 SnapshotReader：

1. 先通过核心检查原始 YAML 与资源。
2. 创建 RuntimeSnapshot，使用 saveCandidate 保存完整候选。
3. YAML 与资源一起保存；用户应用时调用 activate，此调用本身不会启动或重启 VPN。
4. 扩展从共享容器 active-snapshot.json 读取版本并校验正文。
5. 失败时调用 rollback 恢复上一有效版本，再由宿主处理连接。

不直接修改已保存快照的 config.yaml，不把活跃连接状态写进同步资料。

## 模拟器

已创建 Velune iPhone 15 Pro Max / iOS 26.5。原型启动自动测试，结果显示于界面及 Documents/probe-result.txt。真实 iPhone 暂不操作。

模拟器 Keychain 探针需要本地签名，可在构建参数使用 CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-；项目的 ProbeHost.entitlements 指定候选访问组。已完成合成条目保存、读取与删除，不代表真实证书或 CloudKit 能力开通。默认不放宽 ATS；明文 HTTP 可能被系统拒绝。

显式加密 DNS 探针使用仅调试环境开关 VELUNE_PROBE_ENCRYPTED_DNS=1，需先启动独立回环夹具并传入绑定 runID 的合成清单；普通启动不加载它。iOS 模拟器已实际经过 Swift/C/Go 完成 DoT、DoH2、DoH3、DoQ 的 IPv4 UDP A 查询。宿主标签、运行顺序、双端证据确认和取消方法见[加密 DNS 复现步骤](ENCRYPTED_DNS_AND_DOT_DRAIN.md)。不要在原生 UI 测试运行时安装或启动另一个 App。

外部 MRS 的 domain/ipcidr 准备已接入现有本地附件、HTTP 下载、快照、缓存和规则读取；常规探针的 Resources 项同时生成 mrs-probe-result.json，四项明细在独立报告中核对。输入格式、解压/结构/总量边界、专项和变异检查命令见[MRS 规则准备](MRS_RULE_PREPARATION.md)。

## 签名与 iCloud

Team ID：B6AA23TY3H。正式 Bundle ID dev.velune / dev.velune.tunnel，探针 dev.velune.prototype；App Group group.dev.velune.shared、容器 iCloud.dev.velune.prototype 均为候选，注册和能力未验证。

可选编译条件 VELUNE_CLOUDKIT_PROBE 与 Config/CloudProbe.entitlements 用于合成配置探针。真正执行需要匹配签名、CloudKit/Keychain 能力，以及测试环境登录同一 Apple Account 并启用钥匙串。跨设备读回成功前不能记为同步完成。

Config/Local.xcconfig 已忽略，可覆盖本机设置；不得提交订阅、令牌、私钥、证书或描述文件。

节点与模式控制、范围及验证见 [节点控制](NODE_CONTROL.md)。扩展启动前的本机选择恢复见 [本机选择恢复](DEVICE_ROUTING.md)。收藏、固定、重排及排序见 [收藏与排序](NODE_COLLECTIONS.md)。源版本绑定、连接缓存复用与只读离线目录见 [准备缓存与目录](PREPARED_CATALOG.md)。

## 后续任务

继续 P1 签名与云端资格验证；补齐 provider 资源、正式界面和宿主连接管理。配置业务层已建立，详见 [配置资料库](CONFIGURATION_LIBRARY.md)。已做快照基础设施不代表 P2 整阶段完成。真机联网、功耗、锁屏与系统扩展安装仍待验收。

离线预选使用带源版本的格式 3 运行快照及格式 2 本机路由记录，通过普通文件锁协调宿主/扩展，见 [协议及验证边界](OFFLINE_PRESELECTION.md)。

同步数据层与后续集成步骤见 [同步日志](SYNC_JOURNAL.md)。SyncOutboxStore 显式使用本地 SwiftData；仅导入 CloudKit 类型不等于已启用云端同步。

CloudKit 事件代理与受限资产路径见 [传输层](CLOUDKIT_TRANSPORT.md)。SDK 类型的本地传输探针不创建 CKContainer；真实引擎需宿主显式启动并完成容器、签名、账号和密钥引导。

同步空间和密钥引导见 [实现说明](SYNC_BOOTSTRAP.md)。本机可同步属性探针只验证合成钥匙串项目，不等同于跨设备到达；正式共享组须与真实签名能力匹配。

资料归属、冻结加密版本与上传回执恢复见 [资料库协调器](LIBRARY_SYNC_COORDINATOR.md)。旧宿主至新宿主的合成库升级已经实测，仍需后续完整升级矩阵与真实账号验收。

远端资料接收、认证因果时钟、冲突副本、墓碑及凭据恢复见 [远端应用](REMOTE_SYNC_APPLICATION.md)。旧宿主与新版的模拟器迁移验证入口为 scripts/verify-library-upgrade.py；需提供两个不同阶段的已签名模拟器宿主，只操作隔离的合成 UITests 目录。已有历史同步记录的插桩写库与当前原生验收使用 scripts/verify-retained-upgrade.py，产物区别、命令与边界见[历史覆盖安装记录](RETAINED_LIBRARY_UPGRADES.md)。

正式同步界面、显式加入与会话协调见 [同步设置与生命周期](SYNC_SETTINGS_AND_LIFECYCLE.md)。默认构建不访问真实 CloudKit；启用正式入口需要显式编译条件、匹配签名能力、Info 模板和公共钥匙串组。配置范例为 Config/CloudSync.example.xcconfig，产物检查入口为 scripts/verify-cloud-build.py。

同步后的收藏刷新、运行快照版本提示、恢复副本预览与保留见 [资料库联动与冲突恢复](LIBRARY_FEEDBACK_AND_RECOVERY.md)。该阶段不自动改变连接；原生合成快照验证与真实系统 VPN 验收分开记录。

上传重试及历史相同密文阻塞恢复见 [上传重放恢复](UPLOAD_REPLAY_RECOVERY.md)。

不同密文碰撞的显式恢复、退休导出与重开顺序见 [碰撞恢复](UPLOAD_COLLISION_RECOVERY.md)。

加密备份与恢复的协议、离线检查和事务见 [实现记录](BACKUP_RESTORE_IMPLEMENTATION.md)，执行顺序见 [备份方案](BACKUP_RESTORE_DESIGN.md)。Swift 固定向量由独立 Go 标准库生成，verify-backup-vector.py 同时以 Python 标准库复核 KDF；不要随意重生成并覆盖既有 v1 夹具。Probe 当前共 16 项，Backup 项执行实际核心与备份业务，原生 BackupJourneyTests 使用显式隔离文件代替系统文件面板；不将它计为 Files/iCloud Drive 实际验收。

系统导出器崩溃修复、实际保存/取消/重新选择及只读独立认证见 [系统备份文件流程](SYSTEM_BACKUP_FILES.md)。BackupSystemFilesTests 不设置受控备份替代开关；verify-system-backup.py 必须指定模拟器和本次合成文件的精确名称，不处理真实口令或设备。

备份容量、v1 字节兼容、128 份批量和空库恢复见 [验证记录](BACKUP_CAPACITY_AND_EMPTY_RESTORE.md)。容量测试命令为 `python3 scripts/test-swift.py --filter BackupCapacityTests`；实际空库流程为 `BackupSystemFilesTests/testSystemBackupRestoresIntoEmptyLibraryWithoutSelectingProfile`，测试会新建另一个隔离资料库，不卸载应用或操作真实设备。

现代协议的双栈受控流量、明确握手拒绝、DNS/健康检查排空及六份必要补丁见[现代协议与生命周期](MODERN_PROTOCOLS_AND_LIFECYCLE.md)。专项执行命令为 `scripts/core-go.sh test -race -count=5 -timeout 180s -tags no_easytier,with_low_memory -run 'TestPacketSession|TestOldStack|TestAutomaticHealth|TestModernProtocol' .`；完整流水线仍使用 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/verify-local.sh`。最新产物/源码摘要与历史失败见[阶段机器证据](evidence/p3-modern-protocols-and-lifecycle.json)，本机受控结果不替代新协议的 Apple 实际流量或系统 TUN 验收。
