# 同步设置与宿主会话

v0.18 将正式设置页接入空间引导、资料归属、出站/入站协调和网络会话。默认构建仍不访问真实 CloudKit；正式容器和签名能力尚待验证，模拟器只运行明确标记的本机合成流程。

## 日常流程

设置 → iCloud → 说明同步范围 → 检查账号与已有空间 → 选择本机配置 → 创建或加入。

已有资料不会默认全选，也可以不选择本机配置、只接收其他设备资料。已经加入的资料显示“已加入”；其他账号/空间的资料不可直接重新归属，需要先复制为新配置。启用后新导入的资料按导入开始时的空间加入。

状态分别表达：已关闭、构建尚未可用、等待创建、等待加密密钥、可以加入和已启用。错误不直接显示底层对象或订阅信息；账号不可用/变化、缺失空间、密钥不可用/不匹配、资料验证失败、旧格式、网络、配额、版本冲突和队列容量分别说明。

“立即同步”执行实际传输接口和本地确认链路；普通构建没有可用能力时不提供云端写入按钮。合成模式始终显示“本机同步流程测试，不访问 iCloud”，使用真实资料库、CryptoKit、SDK 记录和合成上传回执，不把本机结果声称为真实云端成功。

进度显示待上传、待应用、未关联回执和阻塞版本。待上传采用队列数与本机待办数的较大值，避免同一资料重复计数；候选按资料组计数，不能把保留的已应用密文当作新待办。

“最近检查”是本次会话成功完成手动传输后的时间，不保证实时或代表所有设备已经读回；目前不跨 App 重启持久保存。只有相关待办为零且没有错误时才显示本次无待处理资料。自动变化交给 CKSyncEngine 调度，前台协调刷新负责应用持久候选与确认回执。

停止先取消并等待会话结束，再关闭活动空间。资料、归属、待办、云端记录和密钥继续保留；停止不等于删除。选择资料的提交期间可以“取消并停止”，但不撤销可能已提交的云端引导记录或删除密钥。后续重新加入使用明确的用户动作。

## 模块与所有权

- SyncSettingsController：MainActor/Observation，管理操作中的状态及迟到结果；挂载服务前的前台刷新直接跳过，避免初始化竞争跳过启用状态恢复。
- DeferredLibrarySyncManager：没有持久同意且用户未检查时，不创建 CloudKit 对象。恢复在解析延迟工厂前检查取消和代次，停止后的旧任务不能重新创建云端服务。
- LibrarySyncManager：串行控制检查、创建、加入、手动同步和刷新；停止可使旧操作失效并等待其退出。启动只有已有相同空间的持久归属才恢复，否则等待明确加入。
- LibrarySyncSession：拥有出站、入站、发件箱与传输驱动，以及正在执行的启动/协调 Task。停止会取消 Task、使出站操作失效、停止驱动，并等待 Task 结束。
- HostCloudTransport：把已验证空间连接到 CloudSyncEngineDriver；不把缺失的既有资料区自动重建为空库。

一次协调先处理持久上传回执、冻结/排队本机修改，再刷新 SDK 待发送版本。手动流程执行获取/发送，再确认回执、校验并应用远端候选。若确认期间又生成下一份冻结版本，可继续发送；每次手动检查最多三次往返，避免持续编辑导致无限等待。未完成部分保留为待办。

队列满额属于背压。LibrarySyncCoordinator 保留超出预算的变更并结束本轮排队，允许当前已入队批次先发送；不能因为第 129 份资料准备失败而永远不发送前 128 份。全球冻结预算仍跨账号累计，旧空间满额时显示容量状态；完整的旧账号队列管理入口仍待实现。

前台通过宿主刷新协调本机结果，配置改动成功后也触发一次刷新；SDK 接收仍先持久保存候选/回执再允许检查点推进。后台接收和完整 App 生命周期仍需真实 CloudKit/系统调度验证。

同步操作结束或失败都会重读资料库，因为某些远端资料可能已经成功提交。只更新资料列表与本机所选配置，不调用连接/断开或修改运行快照。真实账号变化时重新检查绑定；新账号不自动接收旧资料，合成模式不响应真实账号通知。

## 首次资料区创建

CloudBootstrapDirectory 在发布新候选引导记录之前，先创建候选 UUID 对应的资料区，再用固定记录的条件保存选出空间。这样正式驱动不必在每次启动时自动建区。

已有描述对应的区缺失时停止并保留本机资料；不自动创建空区替代丢失历史。竞争失败或模糊提交可能留下未选中的候选区和钥匙串密钥，当前保留它们，统一回收协议仍待完成。该云端顺序已实现并编译，尚未通过真实网络竞争验收。

## 正式 CloudKit 构建

默认编译不定义 VELUNE_CLOUD_SYNC。普通模拟器构建不会创建真实 CKContainer；即使手动传入该条件，模拟器仍只允许独立、明确标记的合成路径。

配置范例：[CloudSync.example.xcconfig](../Config/CloudSync.example.xcconfig)。注册真实容器并取得匹配的能力后，才可将其内容放入被忽略的 Config/Local.xcconfig。范例使用候选 iCloud.dev.velune.prototype，不表示它已在开发者账号中开通。

关键配置分开保存：

| 配置 | 用途 |
| --- | --- |
| VELUNE_CLOUD_SYNC_CONDITION | 设为 VELUNE_CLOUD_SYNC 才编译真实宿主入口 |
| VELUNE_CLOUD_CONTAINER | 容器标识，必须与实际签名能力一致 |
| VELUNE_SYNC_KEYCHAIN_GROUP | iPhone/Mac 都可使用且真实签名允许的公共组 |
| VELUNE_IOS_HOST_ENTITLEMENTS / VELUNE_MAC_HOST_ENTITLEMENTS | 选择包含 CloudKit/推送/公共组的能力模板 |
| VELUNE_IOS_HOST_INFO / VELUNE_MAC_HOST_INFO | 显式注入容器与组；iOS 同时包含 remote-notification 后台模式 |
| VELUNE_CLOUD_ENVIRONMENT / VELUNE_PUSH_ENVIRONMENT | 区分开发和生产环境，不随构建方式猜测 |

自定义 Info 字段通过显式 plist 模板注入；不能仅假设 INFOPLIST_KEY 自定义设置一定进入生成产物。检查命令：

    python3 scripts/verify-cloud-build.py ios .build/cloud-config-ios/Build/Products/Debug-iphoneos/Velune.app
    python3 scripts/verify-cloud-build.py macos .build/cloud-config-mac/Build/Products/Debug/Velune.app

这只检查容器、展开后的共享组和 iOS 后台模式，不证明签名授权或跨设备访问组可用。Cloud 条件的 iOS 真机 SDK 编译仅产生 arm64 产物，不会安装/操作真实 iPhone。

HostCloudTransport 仅在启用/恢复已有同意后注册静默远程通知，不申请横幅/声音/角标授权。CKSyncEngine 的订阅和重试交给 SDK；APNs 到达、后台唤醒及真实账号变化仍需实机验证。依据：[Apple CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5)、[静默更新与后台模式](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app)、[CKContainer 容器能力要求](https://developer.apple.com/documentation/cloudkit/ckcontainer/init(identifier:))。

## 验证与接续

本轮 Swift 共 180 项通过：41 隧道、39 同步、100 配置。新增管理器测试覆盖无同意启动、延迟工厂取消、首空间创建、密钥晚到/不匹配、显式选择、手动回执、启动时停止与排空、旧 UI 结果失效、账号切换、空间缺失、配额恢复、队列分批和服务挂载前刷新竞争。

原生测试同时覆盖既有配置/节点/离线预选流程，以及同步选择、实际加入、手动检查、重开恢复、停止后重开、未配置构建和深色最大辅助字号。测试使用隔离 UITests UUID 目录、合成身份与本机 SDK 回执；没有访问真实云端账号。六项界面场景分两次结果验证：既有三项与未配置构建共四项通过，修正原生合并标签查询后两项同步流程再次通过。完整脚本、两端 CloudKit 条件构建及产物元数据检查通过。最终结果见 [阶段证据](evidence/p4-sync-settings.json)。

真实双设备往返、容器/公共组签名、Mac 设置视觉检查、后台推送、锁屏、旧空间队列管理、冲突比较/恢复操作、实验格式迁移、备份及历史回收仍待继续执行。主计划 P4 整体保持未完成。

v0.19 已接通远端收藏/固定刷新、运行资料变化提示及恢复副本入口，见 [资料库联动](LIBRARY_FEEDBACK_AND_RECOVERY.md)。v0.20 已处理相同密文上传重放和历史错误阻塞，见 [上传恢复](UPLOAD_REPLAY_RECOVERY.md)；v0.21 已接入 [不同密文碰撞的显式恢复](UPLOAD_COLLISION_RECOVERY.md)；v0.22 已实现 [加密备份和本机追加恢复](BACKUP_RESTORE_IMPLEMENTATION.md)；接续处理旧空间队列保留包、管理及真实文件/同步验收。
