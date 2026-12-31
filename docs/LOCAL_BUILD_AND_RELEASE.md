# 本地编译、打包与发版指南

本文档说明如何在 Apple Silicon Mac 上本地编译 Velune（macOS / iOS）的 Go 内核静态库、开发态应用、成品安装包（DMG / 未签名 IPA），以及直接发布到 GitHub Release。

> 所有命令均通过 `DEVELOPER_DIR` 指定 Xcode，不修改机器全局 `xcode-select` 设置；本地发版脚本不修改本机登录钥匙串搜索列表。

## 环境要求

| 用途 | 要求 |
| --- | --- |
| 宿主机 | Apple Silicon Mac（macOS 26+） |
| 开发工具 | Xcode 26+、Swift 6.2+、Go 1.26+、Python 3 |
| GitHub Release 直推（可选） | 已安装并登录 `gh` CLI（`gh auth login`） |
| iOS 真机 TUN 签名（可选） | 付费 Apple Developer 账号（免费账号无法签发 Network Extension 权限） |
| macOS 独立分发签名与公证（可选） | 登录钥匙串中存在 `Developer ID Application` 证书，以及 App Store Connect Notary API Key（`.p8`）或已保存的 `notarytool` keychain profile |

建议先在当前终端会话中指定 Xcode 路径：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

---

## 一、编译 Go 内核静态库与内置 Geo 资源

Velune 通过独立构建副本对固定版本 Mihomo（1.19.34）应用 `patches/mihomo/` 中已审计的补丁，**不会修改 Go 模块缓存**。

```bash
# 按需编译目标平台（可分别执行或全部执行）
./scripts/build-core-probe.sh macos          # GO_TAGS="no_easytier,with_gvisor"
./scripts/build-core-probe.sh ios            # GO_TAGS="no_easytier,with_low_memory,with_gvisor"
./scripts/build-core-probe.sh ios-simulator  # GO_TAGS="no_easytier,with_low_memory,with_gvisor"
```

产物与哈希清单位于 `artifacts/core/<target>/`（已忽略，不入库）：

- `libVeluneCore.dylib`（macOS）：共享动态库，打包时嵌入 `Velune.app/Contents/Frameworks/` 由 `Velune`、`VeluneCoreWorker` 与 `VeluneTunDaemon` 通过 `@rpath/libVeluneCore.dylib` 共享，避免重复静态链接膨胀体积
- `libVeluneProbe.a`（iOS / iOS Simulator）：对应平台/架构的 C 静态库
- `build-manifest.json`：记录上游版本、补丁、桥接源码与产物 SHA-256

（可选）拉取默认 Geo 数据库基线资源：

```bash
python3 scripts/fetch-geo-baseline.py
```

---

## 二、开发态本地编译与运行

### 方式 A：使用 Xcode GUI

1. 打开 [`VelunePrototype.xcodeproj`](../VelunePrototype.xcodeproj)。
2. 选择对应 Scheme 后直接 Build / Run：
   - `Velune-Mac`：正式 macOS 宿主（含 `VeluneProxyAgent`、`VeluneCoreWorker`、`VeluneTunDaemon` 与 Sparkle 2）。
   - `Velune-iOS`：正式 iOS 宿主（内嵌 `Velune-iOS-Tunnel.appex` 与 `Velune-iOS-Widget.appex`）。
3. 如需在本地开发构建中配置 Sparkle 公钥，可复制 [`Config/Local.xcconfig.example`](../Config/Local.xcconfig.example) 为 `Config/Local.xcconfig`（已加入 `.gitignore`）。

### 方式 B：使用 `xcodebuild` 命令行

```bash
# 编译 macOS 应用（无签名校验）
xcodebuild -project VelunePrototype.xcodeproj \
  -scheme Velune-Mac \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build

# 编译 iOS 模拟器应用（无签名校验）
xcodebuild -project VelunePrototype.xcodeproj \
  -scheme Velune-iOS \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

---

## 三、本地打包成品包（仅本地出包，不上传）

### iOS 未签名 IPA

使用 `Makefile`（推荐，自动识别最新 `ios-v*` 标签并复用未变更的 Go 静态库）：

```bash
make release-ios ARGS="--dry-run"
```

或直接调用打包脚本：

```bash
RELEASE_VERSION=0.1.1 RELEASE_BUILD_NUMBER=1 ./scripts/release-ios-unsigned.sh
```

输出产物位于 `.build/release-ios/output/`：

- `Velune-<version>-iOS-arm64-unsigned.ipa`
- `Velune-<version>-iOS-arm64-unsigned.ipa.sha256`

下载或生成未签名 IPA 后，可参考 [iOS 未签名 IPA 重签名指南](IOS_IPA_SIGNING.md) 使用纯 Xcode 工具链脚本 `./scripts/resign-ios-ipa.sh` 重签并安装到真机。

### macOS Developer ID DMG 与 `appcast.xml`

使用 `Makefile`（跳过公证与上传，仅做本地打包、Developer ID 签名与验签校验）：

```bash
make release-mac ARGS="--skip-notarize --dry-run"
```

也可直接调用底层脚本 [`scripts/release-macos.sh`](../scripts/release-macos.sh)：

```bash
./scripts/release-macos.sh --help
```

常用参数：`--skip-notarize`（跳过 Apple 公证）、`--skip-appcast`（跳过生成 `appcast.xml`）。

输出产物位于 `.build/release-macos/update/`：

- `Velune-<version>-macOS-arm64.dmg`
- `appcast.xml`（启用 Sparkle 签名时生成）

---

## 四、本地一键打包并直推 GitHub Release

当 GitHub Actions 的 macOS arm64 Runner 拥堵时，可在本机通过 [`Makefile`](../Makefile) / [`scripts/publish-local-release.sh`](../scripts/publish-local-release.sh) 一键完成打包并直推 GitHub Release：

```bash
# 一键打包并发布双端（macOS + iOS，自动取本地最新 macos-v* / ios-v* 标签）
make release

# 单独发布 macOS（正式版同步更新滚动 macos-appcast Release）
make release-mac

# 单独发布 iOS 未签名 IPA（零密钥依赖）
make release-ios

# 在最新本地/远端 tag 上自动 patch +1、推送分支与新 tag 并发布
make release-bump          # 双端自动 +1
make release-mac-bump      # 仅 macOS 自动 +1
make release-ios-bump      # 仅 iOS 自动 +1
make release BUMP=minor    # 指定按 minor 递增（支持 patch / minor / major）

# 指定版本号发布双端（自动补齐 macos-v / ios-v 前缀）
make release V=0.1.2

# 仅本地干跑双端打包校验，不上传 GitHub Release（配合 BUMP=1 仅模拟递增，不打真实 tag）
make release-dry
make release-dry BUMP=1

# iOS 无线覆盖安装到已配对实体 iPhone（方案三，无需服务器）
make ios-install
make ios-install ARGS="--build --launch"

# iOS 生成 Ad Hoc OTA 安装包与 manifest.plist（方案一，配合 itms-services://）
make ios-ota
make ios-ota ARGS="--dry-run"
```

> iOS 无线安装与私有 OTA 的完整配置说明（含 `IOS_OTA_DOWNLOAD_URL_PREFIX`、`IOS_OTA_UPLOAD_CMD`、`IOS_DEVICE_ID`）见 [iOS 签名、无线安装与 OTA 更新指南](IOS_IPA_SIGNING.md)。

常用追加参数通过 `ARGS` 传入，例如：

```bash
make release-mac ARGS="--rebuild-core"              # 强制重新编译 Go 内核静态库
make release-mac ARGS="--skip-geo --skip-notarize"   # 跳过 Geo 拉取与公证
make release-mac-bump ARGS="--allow-dirty"           # 允许未提交改动时自动递增 tag（不推荐）
```

### 自动化行为与安全边界

- **标签与单调构建号**：默认选用本地最新 `macos-v*` / `ios-v*` 标签；传入 `--bump`（或使用 `*-bump` 目标）时会同时对比本地与远端 `origin` 最高语义版本自动递增（默认要求工作区干净），打 annotated tag 后自动推送分支与新标签。未指定 `--build-number` 时统一采用 `git rev-list --count HEAD`，macOS 打包前还会读取远端 `macos-appcast` 当前 `<sparkle:version>` 并取 `max(HEAD提交数, 远端构建号 + 1)`，确保同版本号重发或 CI/本地混发时 Sparkle 2 自动更新都能正确识别新版。
- **公证轮询进度与超时保护**：`scripts/release-macos.sh` 将公证拆分为「上传提交」与「定时轮询 `notarytool info`」。提交阶段使用默认文本输出配合 `--progress` 实时展示上传百分比并记录日志；轮询阶段实时打印 Submission ID、状态与已等待秒数，可通过 `APPLE_NOTARY_POLL_INTERVAL`（默认 `15` 秒）和 `APPLE_NOTARY_TIMEOUT_SECONDS`（默认 `2400` 秒）调整。
- **增量复用内核**：通过比对 `CoreBridge/` 源码、`go.mod`、`go.sum` 与 `build-manifest.json` 的哈希，源码未变更时自动复用现有 `libVeluneCore.dylib`（macOS）或 `libVeluneProbe.a`（iOS）。
- **macOS 自动配置探测**：
  - 自动从登录钥匙串探测 `Developer ID Application` 证书并提取 Team ID；
  - 若 `gh` 已登录，自动通过 `gh variable get` 拉取 4 个非敏感仓库变量（`APPLE_TEAM_ID`、`APPLE_NOTARY_KEY_ID`、`APPLE_NOTARY_ISSUER_ID`、`SPARKLE_PUBLIC_ED_KEY`）；离线时兜底从本机钥匙串读取 Sparkle 公钥；
  - 未传入 `SPARKLE_PRIVATE_KEY` 且非 CI 环境时，直接读取登录钥匙串中 `dev.velune` 的 Sparkle Ed25519 私钥（可用 `SPARKLE_KEYCHAIN_ACCOUNT` 覆盖），**无需把私钥明文写入文件**。
- **保护本地配置**：临时注入 `SPARKLE_PUBLIC_ED_KEY` 前会自动备份已有 `Config/Local.xcconfig`，脚本退出时无条件恢复。

### macOS 本机公证配置（一次性）

iOS 本地发版无需任何额外配置；macOS 如需执行 Apple 公证，只需在本机创建私有文件 `~/.config/velune/release.env`（不入库，权限 `chmod 600`）并填写一行公证密钥路径（或改用 `APPLE_NOTARY_KEYCHAIN_PROFILE`）：

```bash
mkdir -p ~/.config/velune && chmod 700 ~/.config/velune
cat > ~/.config/velune/release.env <<'EOF'
APPLE_NOTARY_API_KEY_PATH=/path/to/AuthKey_XXXXXXXXXX.p8
EOF
chmod 600 ~/.config/velune/release.env
```

> 首次由 `generate_appcast` 读取登录钥匙串中的 `dev.velune` 私钥时，macOS 会弹出钥匙串授权框，输入登录密码并选择「始终允许」后，后续发版不再弹窗。

---

## 五、本地测试与全量验证

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# Swift 单元测试
python3 scripts/test-swift.py
# 或直接运行 SwiftPM 测试
swift test

# Go 桥接与补丁内核检查及竞态测试
./scripts/core-go.sh vet -tags no_easytier,with_gvisor ./...
./scripts/core-go.sh vet -tags no_easytier,with_low_memory,with_gvisor ./...
./scripts/core-go.sh test -race -tags no_easytier,with_gvisor ./...
./scripts/core-go.sh test -race -tags no_easytier,with_low_memory,with_gvisor ./...

# 备份向量校验
python3 scripts/verify-backup-vector.py

# 一键执行本机全量验证流水线（含三端静态库、App/扩展构建与 Mac CLI 探测）
./scripts/verify-local.sh
```
