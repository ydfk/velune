# 正式宿主与连接控制

状态：正式 App、扩展嵌入、宿主控制器、消息协议与原生配置管理基础已实现。系统 VPN、真实签名资格与 Mac 视觉验收尚未通过，不等同于可日用版本。

## 工程与包

| Scheme | 产物与角色 |
| --- | --- |
| Velune-iOS | Velune.app，dev.velune，内嵌 iOS Packet Tunnel |
| Velune-Mac | Velune.app，dev.velune，内嵌 Mac system extension |
| Velune-iOS-Tunnel | dev.velune.tunnel，iOS app extension |
| Velune-Mac-Tunnel | dev.velune.tunnel，Mac system extension |
| Velune-iOS-Probe / Velune-Mac-Probe | 保留技术探针，与正式 App 资料分开 |
| Velune-iOS-UITests | iPhone 模拟器操作测试，由 Velune-iOS Scheme 的 TestAction 驱动 |

工程暂沿用 VelunePrototype.xcodeproj 文件名，正式 App 的产品名和 Bundle ID 已独立。App Group 候选仍为 group.dev.velune.shared。配置中的标识与 entitlement 不代表开发者后台已注册或设备签名已验证。

iOS 扩展位于 PlugIns/Velune-iOS-Tunnel.appex，Mac 扩展位于 Contents/Library/SystemExtensions/dev.velune.tunnel.systemextension。运行 scripts/verify-app-bundle.py 可检查实际文件、标识、入口与 arm64 架构，不检查真实激活。

## 连接流程

1. 只读取本 App 对应 provider Bundle ID 的 VPN 配置；不修改其他客户端配置。
2. 先准备并校验选中的 YAML 与资源，期间再次检查资料版本。
3. 将候选运行快照完整保存后激活，启动请求携带 profileID 与运行 revisionID。
4. iOS 保存并重新加载 NETunnelProviderManager；Mac 先通过公开 SystemExtensions API 请求扩展激活，再保存 VPN 配置。
5. 系统启动扩展，扩展检查本次请求的版本与快照一致，创建核心和路由。
6. 系统报告 connected 后，宿主通过 provider message 查询会话。必须回报 running、sessionID 与匹配的配置身份，才能显示“隧道已连接”。
7. 连接失败或取消时，只有当前指针仍属于本次候选、系统也未保持活动状态，才尝试条件回滚；旧失败不能回滚更新的候选。

“隧道已连接”不承诺服务商端点或互联网健康已验证；真实网络健康与恢复仍在主计划验收中。

依据：[Apple NETunnelProviderManager](https://developer.apple.com/documentation/networkextension/netunnelprovidermanager)与[扩展部署要求](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment)。真实运行还依赖匹配的 Network Extension、App Group、签名与系统授权。

## 状态与并发

VeluneTunnel 是可独立测试的 Swift Package 模块，使用 MainActor + Observation 管理界面状态，底层驱动通过协议注入。

- 准备、保存权限和启动分阶段检查请求代次；取消后的迟到启动会立即停止。
- 上一个启动未收尾前拒绝新启动。
- 系统还未报告首个活动状态时，等待最多 30 秒并阻止重复启动。
- 每次状态刷新带序号；旧回复不能覆盖新状态。
- 重开 App 只恢复观察，不自动发起连接。
- 原生宿主在前台按状态刷新，退到后台取消界面观察；UI 进程不负责维持数据转发。

单次扩展状态消息超时为 3 秒，JSON 上限 16 KiB，带协议版本与请求 UUID。已开放 status 与有界的节点控制命令，不提供任意文件路径或配置读取接口。节点能力见 [节点控制](NODE_CONTROL.md)；连接和日志命令仍待接入。

当前的 30 秒限制针对启动后首个系统活动状态；长期 verifying、网络恢复与断线原因处理仍需进一步完善。

## 配置界面

已有文本/文件/订阅导入、多配置选择、删除、排序、重命名、订阅更新、复制为本地、本地 YAML 校验保存、额度和到期展示。

编辑保存携带打开时的版本，旧编辑不能覆盖已更新的原文。远程资料正文只读，可复制为本地再改。完整错误定位、离开编辑器的持久草稿、附件选择、分享/二维码与完整本地化仍待实施。

## 模拟器验证

模拟器明确禁用系统隧道控制，避免用界面状态冒充系统 VPN 验证。UI 测试使用 DEBUG 且仅模拟器可用的 VELUNE_UI_TEST_ROOT UUID，在独立目录内创建合成资料，不接触用户配置。

当前通过：
- 114 项 Swift 测试，其中连接/消息/节点控制/本机恢复及预选 41 项、同步 14 项、配置资料 59 项。
- 3 项 Xcode 原生 UI 测试：页面导入 YAML、重启保留、页面删除，以及合成配置中的实际核心模式切换、节点选择及 App 重开后的本机选择恢复、收藏、固定与过滤；另验证离线目录准备、收藏与缓存重开。
- iPhone 浅色、深色、最大辅助字号截图检查。
- iPhone/Mac 正式宿主构建与扩展包结构检查。

早期 Mac 宿主曾启动，本阶段新版界面仅完成构建；CUA 辅助进程不可用，系统窗口截图与 ScreenCaptureKit 返回捕获错误，因此没有将 Mac 视觉结果记为通过。未点击 Mac 连接、未提交系统扩展激活请求，也未操作真实 iPhone。

## 复现

    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    python3 scripts/generate-prototype-project.py
    python3 scripts/test-swift.py
    xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-iOS -destination 'id=98532245-FB05-4C1F-A857-F8C865697A64' -derivedDataPath .build/formal-ios CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
    xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-Mac -derivedDataPath .build/formal-mac CODE_SIGNING_ALLOWED=NO build

上面 iOS destination 是当前专用模拟器标识；在其他 Mac 上替换为实际模拟器 UDID，不能替换为真实设备后沿用本阶段的验证结论。代码签名为本地 ad hoc 的模拟器结果，不等同于开发证书签名。

## 界面证据

- [iPhone 浅色概览](evidence/p2-host-iphone-light.png)
- [iPhone 配置导入后](evidence/p2-host-iphone-profile.png)
- [深色与最大辅助字号](evidence/p2-host-iphone-dark-large.png)
- [机器可读测试与源码摘要](evidence/p2-host-and-tunnel.json)

## 下一步

1. 验收实际扩展的预选生命周期与升级；[离线预选](OFFLINE_PRESELECTION.md)本地实现已完成；[准备缓存与离线目录](PREPARED_CATALOG.md)已接入；[收藏/固定/排序](NODE_COLLECTIONS.md)及[本机恢复](DEVICE_ROUTING.md)已实现本地流程。
2. 扩展准备缓存的资源格式与更新策略，补齐 MRS/Geo 等常见配置依赖。
3. 接入 CKSyncEngine、加密载荷与持久离线队列，完成一期同步。
4. 完成真实签名、Mac 扩展激活与系统 TUN 验收，再验证重连、锁屏、睡眠和网络切换。
