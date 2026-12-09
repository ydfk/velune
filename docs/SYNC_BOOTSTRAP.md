# 同步空间与密钥引导

状态：已实现同步空间描述、固定云端记录的条件创建、可同步 Keychain 密钥存储和引导状态。132 项 Swift 测试、11 项模拟器合成探针及两端构建通过。正式宿主尚未启用生产同步；实际 CloudKit 创建竞争、共享访问组和跨设备钥匙串到达仍待验证。

## 使用流程

1. 宿主在用户明确启用同步后创建目录和引导协调器；inspect 只读取已有空间，不生成密钥、不上传资料。
2. 没有描述记录时返回 unconfigured，等待用户明确选择创建；不把网络、权限、未知格式或账号错误当作空空间。
3. 只有显式 create 才生成 256 位密钥与新的 spaceID/keyID。先保存可恢复的 Keychain 项，再提交固定云端描述记录。
4. 云端已有记录时使用已有空间；密钥还没到达返回 waitingForKey，保持本机资料与连接可用。即使再次调用 create，也不会生成替代密钥。
5. 密钥到达后，inspect 验证密钥证明并返回 ready。ready 只代表空间与密钥匹配，不代表配置已经同步。

关闭同步或切换账号只撤销会话，不自动删除密钥或云端资料。资料归属和加密发件箱协调已另行实现，见 [资料库协调器](LIBRARY_SYNC_COORDINATOR.md)；远端配置应用继续按 P4 实施。

## 空间描述与密钥证明

SyncAccountIdentity 在内存中保留容器标识和 CloudKit 账号记录名。Keychain 查询使用包含容器与账号的 SHA-256 命名空间，不把原始账号记录名放入项目日志或描述记录。现有配置发件箱继续按账号摘要和 spaceID 隔离。

描述格式 1 只包含容器标识、账号摘要、spaceID、keyID 和 32 字节证明。证明使用 CryptoKit HMAC-SHA256，认证上下文绑定格式、容器/账号命名空间及两个 UUID；不保存原始密钥。错误密钥、被修改的身份、未知格式和账号不匹配均报错，不能降级为新建空间或明文同步。

OpenedSyncSpace 只在验证通过后由协调器返回。它在内存中提供对称密钥，供后续加密/解密使用；不能写进 SwiftData、运行快照、诊断或同步描述。扩展仍从设备准备好的受保护快照启动，不依赖云端密钥。

## CloudKit 创建竞争

引导区 velune.bootstrap.v1，固定记录 space，记录类型 VeluneSyncSpaceV1；与配置版本所在的 velune.v1.<spaceID> 区分开。描述字段严格检查类型、大小、记录 ID、账号和格式。

创建始终使用全新的无 changeTag 记录以及 ifServerRecordUnchanged、原子保存。不会用服务端标签或 allKeys 覆盖已有描述。竞争失败或响应丢失后重新读取固定记录，认可服务端已有结果；原先保存的密钥不被删除，以便提交成功但回执丢失后恢复。

两台设备同时提议不同空间时，只认可一个云端结果。落败设备若尚未收到胜出的钥匙串项目，就等待该密钥，而不是用自己的密钥重写描述。未被选中的候选密钥目前保留，显式清理策略仍待完成。

SDK 的条件保存按记录 changeTag 检测冲突；本阶段竞争验证使用受控目录实现，真实服务端竞争尚未执行。[Apple 保存策略](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/savepolicy)

CloudBootstrapDirectory 在每次网络读取和写入前后检查账号。协调器另有代次与取消检查，旧账号或已撤销的读取不能返回成新的 ready。已发出的云端写入可能完成，因此取消不会删除密钥或回滚已提交记录；后续 inspect 恢复实际状态。

## Keychain 存储

生产 service：dev.velune.sync-keys.v1。每项查询绑定账号/容器命名空间、spaceID 与 keyID，使用 Generic Password 的 32 字节值、Data Protection Keychain、kSecAttrSynchronizable=true 和 AfterFirstUnlock；没有 ThisDeviceOnly，也不保存持久引用。

写入只使用 SecItemAdd。遇到同一项目，使用标准 HMAC 验证是否为同一密钥：一致时允许幂等重试，不一致时拒绝；没有自动 SecItemUpdate。读取失败、设备尚未解锁或签名能力不可用都保留已有项目，不回退到不可同步项目。

调用者必须为正式 iPhone/Mac 配置同一签名团队下的公共 Keychain Access Group。当前 nil 参数只使用 App 默认组，模拟器证明的是默认组中的本机属性及操作，不代表正式共享组或跨设备能力已验证。不能未经注册就把候选组当作可用能力。

删除可同步项目会影响其同步副本；deleteKey 仅用于明确的密钥删除操作。本阶段探针使用随机 service、虚构账号命名空间和随机密钥，结束前删除并确认读回为空，不访问真实同步密钥。[Apple 可同步项目说明](https://developer.apple.com/documentation/security/ksecattrsynchronizable)

tvOS 不同步 App 的钥匙串项目，后续 Apple TV 仍需安全配对或密钥传递方案，不沿用本阶段的跨设备到达假设。

## 验证

八项新增 Swift 测试覆盖描述证明、严格 SDK 记录、已有空间等待密钥、双设备初始化竞争、Keychain 保存失败、错误密钥/未知格式、提交响应丢失恢复，以及账号切换的迟到结果。总计 132 项：41 隧道、32 同步、59 配置。

iOS 26.5 专用模拟器实际验证同步 Keychain 属性、首次解锁后属性、重复添加、拒绝错误密钥覆盖、重新创建 vault 后读回、账号命名空间隔离、等待密钥到 ready、描述记录编码和合成项目清理。与既有技术探针合计 11 项通过。没有创建 CKContainer 或读取真实账号；密钥到达由合成写入模拟，没有据此宣称 iCloud 钥匙串已跨设备同步。

完整本地脚本包含 Go race/vet、三平台核心静态库、六个 Apple 产品目标、嵌入扩展检查和 Mac C ABI。正式界面未修改，原生 UI 最近三项回归来自 v0.13，不重复计为本阶段验收。

## 后续接入顺序

1. 注册/验证正式容器与共享 Keychain 组，并用实际签名在 iPhone/Mac 上完成同一密钥读回。
2. 实现用户同意、检查/创建/加入空间界面，接入已实现的本地资料归属；新账号不自动接收旧账号资料。
3. 接通变更日志、父版本、加密导出、CKSyncEngine 传输和持久回执确认。
4. 解密远端候选，核对文档身份并通过实际核心校验，处理冲突副本和墓碑；保持当前运行会话独立。
5. 实现密钥备份/恢复预览、错误密钥修复、未选中候选清理、账号/锁屏/断网回归及真实双设备验收。

旧 CloudProbe 的测试记录与钥匙串命名空间保持独立，不作为新空间或生产能力的验证证据。P4 仍未整体完成。证据见 [阶段记录](evidence/p4-sync-bootstrap.json)，相关协议见 [同步日志](SYNC_JOURNAL.md)与[传输层](CLOUDKIT_TRANSPORT.md)。
