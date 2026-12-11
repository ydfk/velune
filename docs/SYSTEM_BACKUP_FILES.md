# 系统备份文件流程

v0.23，2026-12-11。接续 [备份实现](BACKUP_RESTORE_IMPLEMENTATION.md)，补齐实际 iOS 文件面板的本地链路。测试使用 iOS 26.5 模拟器与合成配置，不操作真实 iPhone，也不创建 CloudKit 容器。

## 修复的问题

v0.22 的受控测试替代了系统文件面板，没有执行 FileDocument 的实际文件封装回调。首次直接导出触发 Foundation 的 NSInvalidArgumentException：给 FileWrapper 设置权限时，替换了整个属性字典，丢失 NSFileType；系统要求同时保留文件类型和 POSIX 权限。崩溃发生在文件面板呈现之前，不是密码或原文校验失败。

现在读取系统默认属性、仅更新 POSIX 权限为 0600，再交还 FileWrapper。真实文件面板已能打开、保存并重新选取导入。未改变 v1 加密格式、KDF、恢复事务或 Mihomo。

导出入口同时改用支持独立 onCancellation 的重载：用户取消时清除待导出文档及控制器持有的密文，保持未保存状态，不将取消显示为业务失败。成功与失败仍由 onCompletion 处理。该重载自 iOS 17 / macOS 14 可用，兼容最低系统 26；不要求最低系统升级到 27。[Apple FileDocument 导出 API](https://developer.apple.com/documentation/swiftui/view/fileexporter(ispresented:document:contenttypes:defaultfilename:oncompletion:oncancellation:)-34bd6)

## 实际通过的流程

BackupSystemFilesTests 只设置隔离资料库与离线合成配置，不设置 VELUNE_UI_TEST_BACKUP，因此不会进入受控备份选择或导出分支。

- 两次生成密文并实际打开系统导出器，向下拖动取消；取消后没有保存反馈或错误，下一次可重新生成。随后实际打开并取消导入器，重开应用资料仍只有一份。
- 实际导出器编辑唯一文件名并保存至“我的 iPhone”的本地文件提供方；从实际导入器最近项目选择该文件，输入口令、预览、追加恢复，重开后保留两份资料。
- 系统导出物另外通过独立 Go 标准库认证解密；验证文件头与参数、JSON 清单、单份合成资料和原始 YAML 摘要。摘要与原生夹具源码独立计算的值一致，不以解密结果自作期望值。
- 本次本地提供方保存的文件权限为 0600；这是指定模拟器和本地提供方的实测结果，不能外推至所有 iCloud Drive／第三方提供方。

系统导出器与导入器的可访问性结构不同，测试使用实际面板导航栏确认出现和消失；取消代理不固定被识别为 Button。中间的选择器查询失败与初始真实崩溃分别记入证据，不能将中间失败称为整组通过。

## 复现

先构建固定内核，再运行签名模拟器测试：

    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-iOS -configuration Debug -destination 'id=98532245-FB05-4C1F-A857-F8C865697A64' -derivedDataPath .build/backup-system-ui -resultBundlePath .build/backup-system-manual.xcresult -only-testing:Velune-iOS-UITests/BackupSystemFilesTests CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test

结果目录每次使用新的名称。实际文件名见测试导入器层级附件，形如 Velune System <UUID>.velunebackup。保持模拟器运行，指定该精确文件名验证：

    python3 scripts/verify-system-backup.py --simulator 98532245-FB05-4C1F-A857-F8C865697A64 --filename 'Velune System <UUID>.velunebackup'

尖括号 UUID 必须替换为本次测试文件名，不能直接照抄。脚本只接受命名的合成备份，使用固定公开测试口令，不接收真实口令；定位本地提供方中的精确文件并只读验证，不改动其他文件或提供方数据库。它会报告密文摘要、YAML 摘要、数量与权限，不输出解密正文或系统容器完整路径。原固定 Go/Python 向量的验证命令保持不变。

## 证据与边界

[机器可读证据](evidence/p4-system-backup-files.json)记录逐轮结果。最终整组 15 项中 14 项通过，已有上传碰撞深色最大字号流程未找到入口；补上滚动末尾复查与失败截图/层级诊断后，该流程单独补测通过。产品可执行文件与动态库摘要在补测前后完全一致。共 15 个不同场景已有通过证据，但不能称为一次整组全绿，该大字测试的长整组稳定性继续跟踪。

最终截图：[系统保存面板](evidence/p4-system-backup-save.png)、[实际文件恢复完成](evidence/p4-system-backup-restored.png)。Swift 229 项和 14 项本机核心探针是 v0.22 的历史证据，本轮未改动其产品模块；本轮新增的是实际系统文件面板测试、独立导出物复核和 Mac 构建。

尚待：真实设备上的 sandbox/security-scoped 权限约束、iCloud Drive 和第三方文件提供方、下载中断与网络变化、系统缓存清理保证、Mac 保存/选择面板与实际文件互导、VoiceOver 人工遍历、新设备迁移及大文件内存压力。系统可能为导出创建受管的密文临时文件；应用不生成明文临时文件，也不宣称能清理所有系统缓存。P4-05 整体保持未完成。

后续先补空资料库恢复、容量及升级边界，再继续旧空间队列保留包与管理。真实设备、iCloud 和 Mac 面板的验收仍各自保留，不能用本地提供方结果代替。

v0.24 已补 [空资料库恢复与软件容量边界](BACKUP_CAPACITY_AND_EMPTY_RESTORE.md)。本文件的 v0.23 回归失败和补测记录保持历史原样。
