# 开发与验证

当前目录为 velune，Git main 已初始化。没有远程地址，无法 pull；配置远程后继续修改前先拉取。

范围：[主计划](../VELUNE_PLAN.md)。证据：[P1 记录](P1_FEASIBILITY.md)。

## 环境

- Xcode 27.2 / 27B52，Swift 6.4.2，Go 1.26.5，SDK 27.2。
- 最低 iOS/macOS 26，仅 arm64。
- 显式设置 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer，不修改全局设置。
- Team ID：B6AA23TY3H；Bundle ID 与 CloudKit 容器为候选，未验证注册。
- .build、artifacts 与 Config/Local.xcconfig 忽略，不提交秘密或签名文件。

## 构建入口

在项目根目录执行：

    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    swift test
    (cd CoreBridge && go test -race -tags no_easytier,with_low_memory ./...)
    scripts/build-core-probe.sh macos
    scripts/build-core-probe.sh ios-simulator
    scripts/build-core-probe.sh ios
    python3 scripts/generate-prototype-project.py

然后打开 [VelunePrototype.xcodeproj](../VelunePrototype.xcodeproj)，选择 Velune-iOS-Probe 或 Velune-Mac-Probe。先构建对应静态库；静态库不提交，脚本打印 SHA-256。CoreBridge go.mod/go.sum 锁定依赖。

命令行模拟器构建：

    xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-iOS-Probe -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/xcode CODE_SIGNING_ALLOWED=NO build

Mac 构建：

    xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-Mac-Probe -configuration Debug -derivedDataPath .build/xcode-mac CODE_SIGNING_ALLOWED=NO build

原型是技术验证页面，尚未实现最终产品界面。C ABI 仅用于协议栈启停，不提供生产隧道接口。

## 模拟器

已创建 Velune iPhone 15 Pro Max / iOS 26.5，在 DeviceHub 可选择运行。启动后自动测试，结果在界面及应用 Documents/probe-result.txt。未操作真实手机。

## CloudKit 探针

默认不执行 CloudKit。启用 VELUNE_CLOUDKIT_PROBE 编译条件并使用 Config/CloudProbe.entitlements，可出现账号检查和合成配置往返按钮。

实际执行前，需在用户团队确认 Bundle ID、iCloud.dev.velune.prototype 容器与 CloudKit/Keychain 能力，配置匹配签名，并在测试环境登录同一 Apple Account、启用 iCloud 钥匙串。仅编译成功不证明具备资格。

测试只使用合成配置；云端记录已到但密钥未到时报告等待，不覆盖。需要在第二台测试环境验证解密，才能确认跨设备同步。尚未完成真实往返、并发首次建库协调和生产 CKSyncEngine。

## 下一步

继续 P1 系统 PacketFlow 适配、配置加载、路由环路防护和云端能力验证。真机功耗、锁屏、联网在用户允许真实设备测试后验收。当前不满足 P1 全部退出条件。
