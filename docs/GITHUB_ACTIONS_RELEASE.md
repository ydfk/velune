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
  - 根据 Apple TN3134，macOS 上的传统 Packet Tunnel `.appex` 不允许用于 Developer ID 独立分发，因此 `scripts/release-macos.sh` 会移除 `Velune-Mac-Tunnel.appex`，仅提供**系统代理模式**（`VeluneProxyAgent` + `VeluneCoreWorker`）。
  - 在无 App Group / Data Protection Keychain 权限时，运行时自动回退至 `~/Library/Application Support/Velune/shared` 与标准 macOS 登录钥匙串。
- **本机 Xcode 开发构建**：
  - 保留 `Config/Velune-macOS.entitlements` 与 `Velune-Mac-Tunnel.appex`，完整支持系统代理与 TUN 双模式。
