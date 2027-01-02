<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/logo.svg">
    <source media="(prefers-color-scheme: light)" srcset=".github/logo.svg">
    <img alt="Velune Logo" src=".github/logo.svg" width="112">
  </picture>

  <h1>微澜 · Velune</h1>
  <p>面向 iOS 与 Apple Silicon macOS 的原生 Clash / Mihomo 客户端</p>
</div>

<div align="center">

[![Platforms][platform-shield]][releases-url]
[![Swift][swift-shield]][package-url]
[![Go][go-shield]][gomod-url]
[![Mihomo][mihomo-shield]][mihomo-url]
[![Releases][release-shield]][releases-url]

</div>

<div align="center">
  <a href="#功能亮点">功能亮点</a> &middot;
  <a href="#快速开始">快速开始</a> &middot;
  <a href="#发版与重签名">发版与重签名</a> &middot;
  <a href="#文档导航">文档导航</a>
</div>

---

微澜（Velune）采用原生 SwiftUI 构建，内置固定版本 Mihomo（1.19.34）内核与薄 Go 桥接层，聚焦 iPhone 与 Apple Silicon Mac 上的订阅管理、代理控制、核心参数覆写与跨设备资料同步。

## 功能亮点

- **双端原生体验**：iOS 26+ 提供 Packet Tunnel 与系统小组件；macOS 26+ 提供独立原生窗口、菜单栏快捷控制、实时流量统计与开机启动，通过 `VeluneProxyAgent` 与 `VeluneTunDaemon`（`SMAppService.daemon`）支持系统代理与原生 TUN 双模式。
- **丰富的核心设置覆写**：概览页下方与设置页均可直达「核心设置」，支持直接覆盖配置中的 IPv6、日志等级、Unified Delay、TCP 并发握手与保活、TLS 指纹、进程匹配模式、Geo 数据格式、DNS 覆写（Fake-IP / Redir-Host / 上游 DNS / 过滤域名）及域名嗅探（Sniffer）协议开关，也支持单项「跟随配置」。
- **完整的订阅与规则生态**：支持 HTTPS 订阅链接、二维码扫描/导入、本地 YAML 文件与主流节点 URI 转换（SS / VLESS / Trojan / VMess / Hysteria2 / TUIC v5 / AnyTLS），编译期预处理外部规则集（YAML / text / MRS）与 Geo 数据库。
- **活跃连接、日志与诊断**：支持实时活跃连接检索与单条断开、脱敏诊断报告导出，以及 iOS 扩展生命周期与内存黑匣子记录。
- **加密备份与 iCloud 同步**：支持 `.velunebackup` 加密备份导出恢复与基于 CloudKit 的跨设备资料同步（同步资料不直接改动其他设备的连接状态）。
- **独立双端发版与更新检查**：macOS 通过 Sparkle 2（Ed25519 验签）自动检查 `macos-appcast` 滚动更新；iOS 公开版检查 `ios-v*` 正式标签，私有版通过 Ad Hoc OTA 更新。两端都支持独立私有源。

## 环境要求

| 用途 | 要求 |
| --- | --- |
| 运行环境 | iOS 26+ 或 Apple Silicon macOS 26+ |
| 源码构建 | Xcode 26+、Swift 6.2+、Go 1.26+、Python 3 |
| iOS 真机 TUN 签名 | 付费 Apple Developer 账号（免费账号无法签发 Network Extension 权限） |

## 快速开始

### 使用预编译包

前往 [GitHub Releases](https://github.com/ydfk/velune/releases) 下载对应平台产物：

- **macOS**：下载 `macos-v*` 下的 `Velune-<version>-macOS-arm64.dmg`，拖入「应用程序」即可使用（通过内置 `VeluneTunDaemon` 与 `VeluneProxyAgent` 支持原生 TUN 与系统代理双模式，并支持 Sparkle 2 自动更新）。
- **iOS**：下载 `ios-v*` 下的 `Velune-<version>-iOS-arm64-unsigned.ipa`，使用你自己的 Apple Developer 证书重签名后安装，步骤见 [iOS 重签名指南](docs/IOS_IPA_SIGNING.md)。

### 从源码构建

1. 克隆仓库并构建目标平台 Go 内核静态库（通过独立构建副本应用已审计的必要补丁，不修改 Go 模块缓存）：

```bash
git clone https://github.com/ydfk/velune.git
cd velune
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# 按需选择目标：macos / ios / ios-simulator
./scripts/build-core-probe.sh macos
./scripts/build-core-probe.sh ios
```

2. （可选）拉取默认 Geo 数据库基线：

```bash
python3 scripts/fetch-geo-baseline.py
```

3. 本地编译并运行：

   - **Xcode GUI**：打开 `VelunePrototype.xcodeproj`，选择 `Velune-Mac` 或 `Velune-iOS` Scheme 进行构建与运行。
   - **命令行编译**（无签名校验）：

```bash
# 编译 macOS 应用
xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-Mac -configuration Debug -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build

# 编译 iOS 模拟器应用
xcodebuild -project VelunePrototype.xcodeproj -scheme Velune-iOS -configuration Debug -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

如需在本地开发构建中配置 Sparkle 公钥，可复制 `Config/Local.xcconfig.example` 为 `Config/Local.xcconfig`（已加入 `.gitignore`）。

→ [完整本地编译、打包与发版指南](docs/LOCAL_BUILD_AND_RELEASE.md)

## 发版与重签名

在开发 Mac 上运行 `./scripts/release <ios|macos> <test|private|public>`。每次只执行一个平台和渠道。先用 `--plan` 查看版本和目标。

| 渠道 | iOS | macOS |
| --- | --- | --- |
| `test` | 模拟器 Debug 应用 | 本地签名的 Debug 应用 |
| `private` | Ad Hoc IPA、安装页和 OTA 清单 | 已公证 DMG 和私有 Sparkle 源 |
| `public` | GitHub 未签名 IPA 和 SHA-256 | GitHub 已公证 DMG 和公开 Sparkle 源 |

```bash
./scripts/release ios test
./scripts/release macos test
./scripts/release ios private --plan
./scripts/release macos public --plan
```

同平台私有和公开版本共用 [版本表](release/versions.json) 与提交。分发前检查 [本地发布指南](docs/LOCAL_BUILD_AND_RELEASE.md) 中的签名、站点、GitHub 和回退条件。去掉 `--plan` 会执行相应分发。

### iOS 未签名 IPA 重签名

下载或本地生成未签名 iOS IPA 后，可使用纯 Xcode 工具链脚本重签并安装（无需第三方签名软件）：

```bash
./scripts/resign-ios-ipa.sh \
  --ipa ~/Downloads/Velune-0.1.0-iOS-arm64-unsigned.ipa \
  --identity "Apple Development: Your Name (TEAMID)"
```

→ [iOS IPA 重签名与安装](docs/IOS_IPA_SIGNING.md)

## 本地验证

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# Swift 单元测试
python3 scripts/test-swift.py

# Go 桥接与补丁内核测试（race + vet）
./scripts/core-go.sh vet -tags no_easytier,with_gvisor ./...
./scripts/core-go.sh vet -tags no_easytier,with_low_memory,with_gvisor ./...
./scripts/core-go.sh test -race -tags no_easytier,with_gvisor ./...
./scripts/core-go.sh test -race -tags no_easytier,with_low_memory,with_gvisor ./...

# 生成工程与本地全量验证脚本
python3 scripts/generate-prototype-project.py
./scripts/verify-local.sh
```

## 项目结构

| 路径 | 说明 |
| --- | --- |
| `Apple/` | SwiftUI 宿主界面、iOS Packet Tunnel、iOS Widget、macOS ProxyAgent / CoreWorker / TunDaemon 与共享逻辑 |
| `Sources/` | Swift Package 模块（`VeluneConfiguration`、`VeluneTunnel`、`VeluneSync`） |
| `CoreBridge/` | Go 桥接层、配置编译覆写与内核生命周期管理 |
| `patches/mihomo/` | 针对固定上游 Mihomo 1.19.34 的必要补丁集 |
| `Config/` | Xcode 构建配置、Info.plist 与 Entitlements 模板 |
| `scripts/` | 工程生成、内核构建、发版打包、重签名与验证脚本 |
| `Tests/` | Swift 单元测试与 UI 测试 |

## 文档导航

- [本地编译、打包与发版指南](docs/LOCAL_BUILD_AND_RELEASE.md)
- [使用指南](docs/USER_GUIDE.md)
- [开发与验证说明](docs/DEVELOPMENT.md)
- [宿主与隧道架构](docs/HOST_AND_TUNNEL.md)
- [iOS 未签名 IPA 重签名指南](docs/IOS_IPA_SIGNING.md)
- [项目范围与阶段计划](VELUNE_PLAN.md)

## 内核与致谢

- 网络内核基于 [MetaCubeX/mihomo v1.19.34](https://github.com/MetaCubeX/mihomo/tree/v1.19.34)（GPL-3.0 协议全文见 [`docs/licenses/Mihomo-GPL-3.0.txt`](docs/licenses/Mihomo-GPL-3.0.txt)）。
- macOS 自动更新基于 [Sparkle 2](https://github.com/sparkle-project/Sparkle)。

[platform-shield]: https://img.shields.io/badge/Platform-iOS%2026%2B%20%7C%20macOS%2026%2B-0b605e?style=flat&logo=apple&logoColor=white
[swift-shield]: https://img.shields.io/badge/Swift-6.2-F05138?style=flat&logo=swift&logoColor=white
[go-shield]: https://img.shields.io/badge/Go-1.26-00ADD8?style=flat&logo=go&logoColor=white
[mihomo-shield]: https://img.shields.io/badge/Mihomo-1.19.34-2B3137?style=flat&logo=github&logoColor=white
[release-shield]: https://img.shields.io/badge/Releases-macOS%20%26%20iOS-181717?style=flat&logo=github&logoColor=white
[releases-url]: https://github.com/ydfk/velune/releases
[package-url]: Package.swift
[gomod-url]: CoreBridge/go.mod
[mihomo-url]: https://github.com/MetaCubeX/mihomo/tree/v1.19.34
