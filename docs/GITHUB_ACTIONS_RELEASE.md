# GitHub Actions 双端自动发版与自动更新指南

Velune 的 macOS 与 iOS 发布流程**完全拆分**，各自使用独立标签触发、独立版本号管理、互不干扰：

| 平台 | 工作流文件 | 触发标签 | 产物 | 自动更新机制 |
| --- | --- | --- | --- | --- |
| **macOS (arm64)** | [`.github/workflows/release-macos.yml`](../.github/workflows/release-macos.yml) | `macos-v*.*.*` | `Velune-<ver>-macOS-arm64.dmg` + `appcast.xml` | Sparkle 2 读取专用 `macos-appcast` 滚动标签 |
| **iOS (arm64)** | [`.github/workflows/release-ios.yml`](../.github/workflows/release-ios.yml) | `ios-v*.*.*` | `Velune-<ver>-iOS-arm64-unsigned.ipa` + `.sha256` | 应用内检测 GitHub Releases 中的 `ios-v*` 正式标签 |

## 1. 触发发版

```bash
# 仅打包并发布 macOS 版本
git tag macos-v0.1.0
git push origin macos-v0.1.0

# 仅打包并发布 iOS 未签名 IPA
git tag ios-v0.1.0
git push origin ios-v0.1.0
```

也可在 GitHub **Actions** 中分别选择 `release-macos` 或 `release-ios` 手动触发 `workflow_dispatch` 并填写对应 `tag`。

> 为什么 macOS 与 iOS 使用独立 tag？
> - 两个平台可以按各自节奏迭代版本号。
> - macOS 的 Sparkle `SUFeedURL` 指向固定地址 `https://github.com/ydfk/velune/releases/download/macos-appcast/appcast.xml`，因此发布新的 `ios-v*` 版本绝不会覆盖或打断 macOS 自动更新。

## 2. iOS 发版（零 Secret 依赖）

`.github/workflows/release-ios.yml` 仅编译**未签名** IPA，**不需要任何 Apple 证书或 GitHub Secret**，推送 `ios-v*.*.*` 标签即可自动完成。

下载未签名 IPA 后，可参考 [IOS_IPA_SIGNING.md](IOS_IPA_SIGNING.md) 使用纯 Xcode 官方工具链（`./scripts/resign-ios-ipa.sh`）重签名安装。

## 3. macOS 发版所需的 Variables 与 Secrets

仓库路径：`Settings → Secrets and variables → Actions`。

### Variables（非敏感）

| 名称 | 说明 |
| --- | --- |
| `APPLE_TEAM_ID` | Apple Developer Team ID（如 `B6AA23TY3H`） |
| `APPLE_NOTARY_KEY_ID` | App Store Connect Notary API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect Notary API Issuer ID |
| `SPARKLE_PUBLIC_ED_KEY` | Velune 专用 Sparkle Ed25519 公钥（与 `SPARKLE_PRIVATE_KEY` 配对） |

### Secrets（敏感）

| 名称 | 说明 |
| --- | --- |
| `SPARKLE_PRIVATE_KEY` | Velune 专用 Sparkle Ed25519 私钥（用于签名 `appcast.xml`） |
| `MACOS_CERTIFICATE_P12_BASE64` | Developer ID Application 证书 `.p12` 的 Base64 编码 |
| `MACOS_CERTIFICATE_PASSWORD` | 上述 `.p12` 文件的导出密码 |
| `APPLE_NOTARY_API_KEY_P8` | App Store Connect `AuthKey_<KEY_ID>.p8` 完整文本内容 |

手动补齐 3 个证书/公证 Secret 的命令：

```bash
# 1. 上传 Developer ID 证书（Base64，无换行）
base64 -i /path/to/DeveloperID.p12 | tr -d '\n' | gh secret set MACOS_CERTIFICATE_P12_BASE64 -R ydfk/velune

# 2. 设置 .p12 密码（运行后按提示输入）
gh secret set MACOS_CERTIFICATE_PASSWORD -R ydfk/velune

# 3. 上传 Notary API Key (.p8 原始内容)
gh secret set APPLE_NOTARY_API_KEY_P8 -R ydfk/velune < /path/to/AuthKey_XXXXXXXXXX.p8
```

## 4. macOS 自动更新（Sparkle 2）

- 宿主 `Info.plist` 配置：
  - `SUFeedURL`: `https://github.com/ydfk/velune/releases/download/macos-appcast/appcast.xml`
  - `SUPublicEDKey`: 构建时通过 `Config/Local.xcconfig` 注入 `SPARKLE_PUBLIC_ED_KEY`
  - `SUEnableAutomaticChecks`: `true`
- `release-macos.yml` 在发布非预发布版本时，会自动创建或更新 `macos-appcast` Release 上的 `appcast.xml`（`--clobber`）。
- 本地开发构建未配置 `Config/Local.xcconfig` 时，`MacUpdaterService` 自动禁用检查更新，避免弹出配置错误提示。

## 5. Developer ID 独立分发版与本机 Xcode 构建的差异

- **独立分发版（GitHub Release DMG）**：
  - 使用 `Config/Velune-macOS-DeveloperID.entitlements`，启用 Hardened Runtime 与 Apple 公证，无需额外的 Developer ID Provisioning Profile。
  - 根据 Apple TN3134，macOS 上的传统 Packet Tunnel `.appex` 不允许用于 Developer ID 独立分发，因此 `scripts/release-macos.sh` 会移除 `Velune-Mac-Tunnel.appex`，统一通过内置的 `VeluneTunDaemon`（`SMAppService.daemon`）与系统代理助手同时提供 **TUN 虚拟网卡** 与 **系统代理** 双模式。
  - 在无 App Group / Data Protection Keychain 权限时，运行时自动回退至 `~/Library/Application Support/Velune/shared` 与标准 macOS 登录钥匙串。
- **本机 Xcode 开发构建**：
  - 同样通过 `VeluneTunDaemon` / `VeluneProxyAgent` 提供双模式能力，便于本地调试。

## 6. 应对 GitHub macOS Runner 拥堵的容错方案

GitHub 托管的 macOS arm64 Runner 在高峰期可能因容量紧张导致排队 15 分钟后被平台取消（未执行任何步骤）。项目内置两层容错：

### 6.1 云端队列超时自动错峰重跑

- 工作流文件：[`.github/workflows/release-retry.yml`](../.github/workflows/release-retry.yml)（运行在 `ubuntu-latest`，秒级启动）。
- 当 `release-macos` 或 `release-ios` 出现**无步骤报错、且存在未启动即被取消的 Job** 时，自动按 `5m → 8m → 10m` 阶梯退避（`release-ios` 额外错峰 `+90s`）调用 `rerun-failed-jobs`，最多自动重试 3 次。
- 若属于真实编译、签名或公证报错，不会盲目重跑。

### 6.2 本地一键构建并直推 GitHub Release（应急/快速发版）

当云端持续拥堵或需要立即发版时，可直接在 Apple Silicon Mac 上通过 `Makefile` 或 [`scripts/publish-local-release.sh`](../scripts/publish-local-release.sh) 一键发布（自动取最新 Tag、源码未变时自动复用 Go 内核静态库，不改动本机 Keychain 搜索列表，不执行 `sudo xcode-select`，并自动备份/还原现有 `Config/Local.xcconfig`）：

```bash
# 1. 一键发布双端（macOS + iOS，自动取最新标签）
make release

# 2. 单独发布 macOS 或 iOS（自动取最新标签）
make release-mac
make release-ios

# 3. 指定版本号发布（自动补齐 macos-v / ios-v 前缀）
make release V=0.1.1
make release-mac V=0.1.1
make release-ios V=0.1.1

# 4. 仅本地干跑打包校验，不上传 GitHub Release
make release-dry
```

macOS 本地发版会自动完成以下探测与读取，**无需手抄 ID 或明文保存 Sparkle 私钥**：
- **Developer ID 证书与 Team ID**：自动从本机登录钥匙串探测；
- **非敏感配置（`APPLE_TEAM_ID`、`APPLE_NOTARY_KEY_ID`、`APPLE_NOTARY_ISSUER_ID`、`SPARKLE_PUBLIC_ED_KEY`）**：自动通过 `gh variable get` 从 GitHub Actions Variables 拉取；
- **Sparkle 签名私钥**：直接读取本机登录钥匙串中 `dev.velune` 的 Ed25519 私钥（可用 `SPARKLE_KEYCHAIN_ACCOUNT` 覆盖），无需设置 `SPARKLE_PRIVATE_KEY`。

因此，本机只需在 `~/.config/velune/release.env`（不入库，权限 `chmod 600`）写入**一行**公证私钥路径（或 `APPLE_NOTARY_KEYCHAIN_PROFILE`）：

```bash
APPLE_NOTARY_API_KEY_PATH=/path/to/AuthKey_XXXXXXXXXX.p8
```
