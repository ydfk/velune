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
- **方式 B（命令行 `xcrun devicectl`）**：先查设备 UDID（`xcrun devicectl list devices`），然后加上 `--install <UDID>` 参数直接安装。

## 常见注意事项

- 三个 Target 必须使用**同一 Team** 且各自匹配对应 Bundle ID 的描述文件，并包含一致的 App Group（`group.dev.velune.shared`）。
- 若你使用 **Apple Development** 描述文件，描述文件中必须已添加目标 iPhone 的 UDID，且证书有效期满（通常 1 年）后需重新签名；若改用 **Ad Hoc** 描述文件同样需要登记设备 UDID。
- 若你是首次通过个人证书安装，安装后需在 iPhone 的「设置 → 通用 → VPN 与设备管理」中信任对应开发者证书（若使用开发证书且处于开发者模式，需先开启开发者模式）。
