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

## 三、统一入口

从项目根目录运行。自测命令构建独立 Debug 包并核对结构，不安装、不启动应用，也不修改代理。首次构建需要完整的 Xcode、Go 和依赖缓存。校验通过的内核文件可以复用，`VELUNE_REBUILD_CORE=1` 强制重建。

```bash
./scripts/release ios test
./scripts/release macos test
make release-dry
```

`make release-dry` 只预览六条命令。新一轮发布前，先提交并推送业务代码，保持工作区干净。确认当前分支跟踪同名上游，检查该远端的所有推送地址。下面以 iOS 先发私有版、按需补发公开版为例。

```bash
./scripts/release ios private --bump --plan
./scripts/release ios private --bump
./scripts/release ios public
```

macOS 用 `./scripts/release macos private --bump` 开始新一轮。也可以用 `public --bump` 先发公开版。两个平台各自递增，同平台的两个渠道必须使用相同提交。需要补发时先完成该平台两个渠道，再递增另一平台。若已手动更新并提交[版本表](../release/versions.json)，发布时不加 `--bump`。

推送版本提交失败时，核对远端后在同一 HEAD 重跑原命令。脚本会识别该平台的版本提交，复用原编号。推送成功后若构建或上传失败，核对已上传内容后可直接去掉 `--bump` 重试。发布记录保存在本机 Git 公共目录下的 `velune-releases/`，新克隆不会带入历史记录，换机须先核对已发布版本。

| 选项 | 行为 |
| --- | --- |
| `--plan` | 读取当前工作区版本与提交状态，不构建、不签名、不联网 |
| `--bump --plan` | 只读预览已提交版本对应的下一版或重试版本 |
| `--bump` | 仅限 private 和 public。补丁号和 Build 各加一，仅提交版本表并推送，再构建分发。不能与 `--build-only` 同用 |
| `--build-only` | 在干净提交上完成打包和验收，不分发。私有渠道会探测 NAS，iOS 可能更新签名资料，macOS 会向 Apple 提交公证 |
| 无选项 | 自测只构建。私有与公开渠道会实际分发 |

输出位于 `.build/distribution/<平台>/<版本>-<Build>/<渠道>/`。同一个提交可复用通过摘要检查的原始文件。版本、提交、来源或摘要不一致时先排查 `receipt.json`，不要清除已分发版本的记录来强行覆盖。只有显式指定 `--bump` 才会递增。

## 四、首次配置与发布

### 私有站点

在本机安装 apple-release Skill 并完成站点配置。Mac 挂载 SMB，共享由 VM 的下载服务只读提供。NAS 路径、私有地址、设备信息和签名文件均不得放进仓库。

```bash
NAS_TOOL="$HOME/.codex/skills/apple-release/scripts/nas.py"
python3 -B "$NAS_TOOL" probe
python3 -B "$NAS_TOOL" register velune --ios dev.velune --macos dev.velune
./scripts/release ios private --plan
./scripts/release macos private --plan
```

确认目标后选择其中一条去掉 `--plan` 执行。iOS 需要为宿主、Tunnel 和 Widget 配置可分发的签名及共同登记设备。私有版内置清单地址，打开或回到前台时按六小时间隔检查，可手动检查，安装需要系统确认。macOS 私有版使用独立的 Sparkle 地址。首次从公开版切换时需手动安装私有版。

以下命令分别复制 iOS 安装页或 Mac 更新清单地址。Mac 首装使用本轮的已公证 DMG。链接持有者可以下载该项目的文件，不能在公开日志、仓库或发布说明中粘贴。服务端回退只切换更新清单，已升级设备应通过新 Build 修复。

```bash
python3 -B "$NAS_TOOL" link velune ios | pbcopy
python3 -B "$NAS_TOOL" link velune macos | pbcopy
```

### GitHub Releases

先确认 `origin` 指向 `ydfk/velune`，默认分支已包含本轮提交和工作流移除变更，`gh` 已登录且有写权限。不加 `--bump` 时脚本不会推送分支。确认目标后选择其中一条去掉 `--plan`。

```bash
./scripts/release ios public --plan
./scripts/release macos public --plan
```

入口创建或核对 `ios-vX.Y.Z`、`macos-vX.Y.Z` 标签，使用草稿上传固定附件，比对摘要后发布并回读。失败时核对标签、草稿和本机文件，重跑同一命令只补缺失附件。macOS 固定版验收通过后才切换 `macos-appcast` 中的 `appcast.xml`。重命名并非原子操作，切换异常时先检查候选清单和上一版备份，必要时将上一版恢复为 `appcast.xml`。

### macOS 本机签名

将个人配置放在 `~/.config/velune/release.env` 或同目录的 `release-metadata.env`，权限设为 600。环境变量优先。公证使用 `APPLE_NOTARY_KEYCHAIN_PROFILE` 或同时配置 `APPLE_NOTARY_API_KEY_PATH`、`APPLE_NOTARY_KEY_ID` 和 `APPLE_NOTARY_ISSUER_ID`。签名团队默认来自工程，匹配到多个签名身份时显式指定 `MACOS_SIGNING_IDENTITY`。

Sparkle 签名密钥由本机钥匙串维护，默认账号 `dev.velune`。设置与现有用户版本一致的 `SPARKLE_PUBLIC_ED_KEY`。打包时在签名前注入当前渠道的更新源与公钥，生成清单后用公钥校验 DMG 签名。避免把私钥写入项目、命令参数或日志。

## 五、本地测试与全量验证

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# 发布流程离线测试
python3 -B scripts/test-release.py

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
