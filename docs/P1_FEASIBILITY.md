# P1 原型证据

日期：2026-12-08。此报告不是完整客户端验收。

## 固定基线与上游修改

- Mihomo v1.19.34，提交 0455d0d28c4526937380505153e65a843d8612e8。
- Go 1.26.5，Xcode 27.2 / 27B52，Swift 6.4.2。
- 构建标签 no_easytier,with_low_memory；EasyTier 未纳入一期。
- 研究目录 .build/research/mihomo 的 git status 为空，上游源码没有修改。
- 独立 CoreBridge 模块显式保留上游 protobuf replace，依赖固定在 go.mod/go.sum。

## 接入路线

PacketFlow 以有界队列实现上游 tun.Tun 的 Read/Write/Close。sing.NewListenerHandler、sing_tun.ListenerHandler 接入 tunnel.Tunnel，tun.NewStack 的 mips 栈处理原始 IP 包。Swift 经 C ABI 调用创建、启动、关闭。

不打开系统 utun、不提取私有 fd；后续通过 NEPacketTunnelProvider 的公开 packetFlow 适配。性能与移动端内存仍需真机检验。

固定源码：[处理器](https://github.com/MetaCubeX/mihomo/blob/v1.19.34/listener/sing_tun/server.go)、[连接处理](https://github.com/MetaCubeX/mihomo/blob/v1.19.34/listener/sing/sing.go)。下游 fork 尚未逐文件审计，没有选用。

## 实际通过

| 检查 | 结果 |
| --- | --- |
| Go 4 项测试 + race | 通过：包复制、容量/背压、关闭唤醒、输入边界、协议栈生命周期 |
| Swift Testing 7 项 | 通过：往返、随机 nonce、防篡改/记录交换、错误密钥、未知 schema、超大载荷、版本分叉 |
| 三平台 arm64 静态库 | macOS、iOS 真机、iOS 模拟器均编译通过 |
| SwiftUI 原型构建 | iOS 模拟器和 Mac 通过 |
| CloudKit 探针编译 | iOS 模拟器与 Mac 通过，未执行云端请求 |
| Swift→C→Go 调用 | Mac CLI 和 iOS 26.5 模拟器实际运行通过 |
| 工程/entitlements | plutil 格式检查通过 |

Mac CLI 输出：

    PASS: Swift → C → Go → unmodified Mihomo packet stack
    PASS: authenticated profile encryption round-trip

专用模拟器应用保存的 Documents/probe-result.txt：

    Core: 公开接口启停通过
    Cipher: 认证加密往返通过

未读取用户订阅、访问真实代理服务器或改变路由。

## 模拟器情况

已有 iOS 27.0 模拟器报告运行时 bundle 标识异常，应用未持续运行，未记为通过。没有删除或抹掉已有设备。

新建 Velune iPhone 15 Pro Max / iOS 26.5，启动、安装、运行并读取结果成功。截图命令等待显示，不能以截图存在与否代替结果验证。Xcode 27 使用 DeviceHub，旧 Simulator.app 路径不适用。未更改全局开发目录、设备集路径或真实手机。

## 同步边界

AES-GCM 认证上下文包含 keyID/profileID/revisionID；不能解密时拒绝，不降级明文。版本处理不依据设备时间，未知祖先保留两份。

CloudProbe 仅操作一条合成加密记录与可同步 Keychain。远端存在而密钥未到时报告等待，不生成新密钥覆盖。并发首次初始化可能显式冲突，完整协调、恢复、离线队列、墓碑和账号隔离尚待实现。

候选 Bundle ID dev.velune.prototype、容器 iCloud.dev.velune.prototype 未确认开通；用户 Team ID 已配置，本轮未向真实设备安装。

## 未完成

- 系统 Packet Tunnel、实际 TCP/UDP/DNS/IPv6、配置加载、出口循环防护。
- SS/VLESS/Trojan 真实变体及其他主流协议端到端测试。
- 真机内存、吞吐、锁屏、重连、签名与 Mac 系统扩展。
- CloudKit 容器/签名能力、账号/钥匙串和双设备同步。
- 完整分发许可评估。

用户要求暂时使用模拟器；P1 退出条件未全部满足，P2–P8 未记完成。
