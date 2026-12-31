# iOS 未签名 IPA 重签名与纯 Xcode 安装指南

GitHub Actions 发布的 `ios-v*` 产物为**未签名**安装包（`Velune-<version>-iOS-arm64-unsigned.ipa`），内含：
- `Velune.app`（`dev.velune`）
- `PlugIns/Velune-iOS-Tunnel.appex`（`dev.velune.tunnel`）
- `PlugIns/Velune-iOS-Widget.appex`（`dev.velune.widget`）

> 重要前提：iOS **Network Extension（`packet-tunnel-provider`）** 能力需要**付费 Apple Developer 账号**才能签发有效描述文件；免费 Apple ID 无法签名启用 TUN 隧道。

## 可以只用 Xcode，不装第三方签名工具吗？

**可以。** 不过需要注意一个限制：**Xcode 图形界面不能直接导入未签名 IPA 并自动替你签名**，但你可以完全只用 Apple 官方工具（Xcode + 命令行自带的 `security` / `plutil` / `codesign` / `devicectl`）完成，不需要安装任何第三方工具。

下面给出两种纯 Xcode 方案：

---

## 方案一：最省心 — 直接用 Xcode 打开工程运行安装（推荐）

如果你本地已有仓库代码，最简单的方式就是用 Xcode 直接签名安装：

1. 先确保构建过 iOS 内核静态库：
   ```bash
   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/build-core-probe.sh ios
   ```
2. 用 Xcode 打开 `VelunePrototype.xcodeproj`，选择 Scheme **`Velune-iOS`** 与你的 iPhone。
3. 在 `Velune-iOS`、`Velune-iOS-Tunnel`、`Velune-iOS-Widget` 三个 Target 的 **Signing & Capabilities** 中选择你的付费个人 Team，按 `⌘R` 编译安装。

> 小技巧：完成一次真机签名后，Xcode 会自动把三个 `.mobileprovision` 描述文件缓存到 `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`，后续升级直接用方案二即可复用。

---

## 方案二：使用 CI 下载的未签名 IPA + 官方工具链重签安装

适合不想每次都在本地重新编译 Go / Swift 的场景，**全程仅使用 macOS 与 Xcode 自带命令**：

### 1. 查看本机签名证书名称

```bash
security find-identity -v -p codesigning
```

复制形如 `"Apple Development: Your Name (XXXXXXXXXX)"` 的完整身份名称。

### 2. 一键重签名

如果本机 Xcode 已经签过一次 `Velune-iOS` 三个 Target，脚本会自动匹配描述文件：

```bash
./scripts/resign-ios-ipa.sh \
  --ipa ~/Downloads/Velune-0.1.0-iOS-arm64-unsigned.ipa \
  --identity "Apple Development: Your Name (XXXXXXXXXX)"
```

如需手动指定描述文件或修改 Bundle ID 前缀：

```bash
./scripts/resign-ios-ipa.sh \
  --ipa ~/Downloads/Velune-0.1.0-iOS-arm64-unsigned.ipa \
  --identity "Apple Development: Your Name (XXXXXXXXXX)" \
  --bundle-id-prefix com.example.velune \
  --app-profile /path/to/app.mobileprovision \
  --tunnel-profile /path/to/tunnel.mobileprovision \
  --widget-profile /path/to/widget.mobileprovision
```

### 3. 安装到你的 iPhone

- **方式 A（Xcode 图形界面）**：打开 **Xcode → Window → Devices and Simulators**，选择你的 iPhone，将生成的 `*-signed.ipa` 拖进 **Installed Apps** 列表即可安装。
- **方式 B（命令行 `xcrun devicectl`）**：直接加上 `--install auto` 自动匹配唯一已配对实体 iPhone（或传入 `--install <UDID>`）进行安装。

---

## 方案三：Mac 一键无线覆盖安装到 iPhone（零服务器）

当 iPhone 与 Mac 在同一局域网并曾通过数据线完成一次配对信任后，无需手动拖入 Xcode：

```bash
# 复用最新本地未签名 IPA 并自动完成 Apple Development 签名与 Wi-Fi 无线覆盖安装
make ios-install

# 强制先编译最新代码再无线安装，并在安装后自动启动应用
make ios-install ARGS="--build --launch"

# 仅做设备探测、签名与验签干跑，不写入手机
make ios-install ARGS="--dry-run"
```

若本机配对有多台 iPhone，可在 `~/.config/velune/release.env` 中设置 `IOS_DEVICE_ID=<你的设备UDID或名称>`，或通过 `--device` 指定。

---

## 方案四：Ad Hoc 签名 + 系统原生 OTA 无线更新（`itms-services://`）

无需上架 App Store 或依赖第三方商店，在 iPhone 上点击「立即无线安装」即可弹出系统原生确认框原地覆盖升级（不丢失配置）：

### 1. 准备一次性配置

在 `~/.config/velune/release.env` 中添加（请替换为你的实际 HTTPS 地址）：

```bash
IOS_OTA_DOWNLOAD_URL_PREFIX=https://your-host/velune-ota/
# 可选：自定义上传命令（可用变量 OTA_DIR / OTA_IPA / OTA_MANIFEST / OTA_VERSION / OTA_BUILD）
# IOS_OTA_UPLOAD_CMD="rsync -avz --progress \"$OTA_IPA\" \"$OTA_MANIFEST\" user@your-host:/var/www/velune-ota/"
```

首次使用 Ad Hoc 导出需确保 Apple Developer 账号已创建 **Apple Distribution** 证书且目标 iPhone UDID 已登记在账号设备列表中（使用 Xcode 自动签名时会按需自动生成描述文件；也可用 `--sign-mode resign` 复用已有 Ad Hoc `.mobileprovision`）。

### 2. 生成 Ad Hoc IPA 与 `manifest.plist`

```bash
# 使用 xcodebuild 自动签名导出 Ad Hoc IPA 并生成 manifest.plist（如已配置 IOS_OTA_UPLOAD_CMD 会自动上传）
make ios-ota

# 重签已有未签名 IPA
make ios-ota ARGS="--sign-mode resign"

# 仅本地生成校验，不执行上传钩子
make ios-ota ARGS="--dry-run"
```

也可与发版联动：

```bash
make release-ios ARGS="--ios-ota"
make release-ios ARGS="--ios-install"
```

### 3. 在 iPhone 上启用 OTA 通道

打开微澜 → **设置 → 软件更新 → 私有 OTA 清单地址**，填入：

```text
https://your-host/velune-ota/manifest.plist
```

点击「保存并检查」后，每次发现新版本（比较 `bundle-version` 与 `velune-build-number`）都会在概览与设置中展示「立即无线安装」按钮，点击即可唤起 iOS 原生安装弹窗覆盖升级。

## 常见注意事项

- 三个 Target 必须使用**同一 Team** 且各自匹配对应 Bundle ID 的描述文件，并包含一致的 App Group（`group.dev.velune.shared`）。
- 若你使用 **Apple Development** 描述文件，描述文件中必须已添加目标 iPhone 的 UDID，且证书有效期满（通常 1 年）后需重新签名；若改用 **Ad Hoc** 描述文件同样需要登记设备 UDID。
- 若你是首次通过个人证书安装，安装后需在 iPhone 的「设置 → 通用 → VPN 与设备管理」中信任对应开发者证书（若使用开发证书且处于开发者模式，需先开启开发者模式）。
