# P1 核心与 Apple 集成验证记录

更新：2026-12-08。当前是技术验证阶段，系统 VPN 与真实跨设备同步尚未验收。

## 基线

- Mihomo v1.19.34，提交 0455d0d28c4526937380505153e65a843d8612e8。
- Go 1.26.5、Xcode 27.2 / 27B52、Swift 6.4.2、SDK 27.2；部署目标 26，arm64。
- 标签 no_easytier,with_low_memory；EasyTier 不在一期范围。
- CoreBridge 独立模块锁定依赖；构建清单记录上游、补丁、桥接代码、SDK 和产物 SHA-256。
- 当前编译版本包含日志、模式、手动选择与健康历史队列四处必要并发补丁，详见 [补丁决策](CORE_PATCH.md)。最初无补丁的启停原型结果仅作为历史基线。

## Apple 入口

公开 tun.Tun 的 Read/Write/Close 接口与 sing_tun 处理器连接 Mihomo。原始 IP 包通过有界队列传递，未使用内部 utun 文件描述符。

已增加真实运行时 C ABI：加载配置、送包、带超时取包、DNS 就绪检查、停止。句柄注册表不向 Swift 暴露 Go 对象指针；停止可唤醒等待者。

Apple 层包括：

- PacketRuntime：内存复制、返回码、句柄与超时。
- PacketPump：一个读取请求、独立写线程、有界背压、异常上报。
- TunnelLifecycle：启动/停止互斥，取消中的旧启动不能重新激活。
- PacketTunnelProvider：固定 App Group、经过校验的不可变快照、物理出口接口、双栈路由及 DNS。
- iOS app extension 和 macOS system extension 分别具备独立构建目标与 Info/能力文件。

扩展目标已编译链接并嵌入正式宿主；真实签名注册与系统扩展激活尚未通过。当前扩展原型要求配置提供启用的 DNS；缺少 DNS 服务时明确失败，不显示假连接。自动 DNS 适配、网络变化恢复和完整宿主管理仍待完成。

## 实际流量与协议测试

[核心测试结果](evidence/p1-core-tests.json) 记录当前测试名称、结果和源文件哈希。

- IPv4 和 IPv6 TCP/UDP：合成客户端协议栈 → PacketFlow → Mihomo → 本地受控 echo 服务 → 返回。
- DNS：通过虚拟 DNS 地址送包，交给本地受控解析服务器并验证响应。
- SS、VLESS、Trojan、VMess：经过实际协议服务认证/传输，并验证 TCP 与 UDP 有效载荷。
- TLS 用临时测试证书，客户端开启证书校验；不使用真实订阅。
- 详见 [协议矩阵](PROTOCOL_MATRIX.md)。

这些是本机集成证据，不等同于 iPhone 系统 VPN、服务商配置或所有协议变体验证。

## 配置与资源边界

- 限制原文大小、YAML 展开成本、深度及文档数量。
- 错误返回不包含订阅令牌、密码或完整配置。
- 禁用扩展内不合适的代理端口、控制接口、监听 DNS 和 UI 下载，保留适配说明。
- 外部 provider 由宿主准备，核心只接收准备完成的 inline 载荷；P3 已加入 YAML/text 冻结和资源快照，详见 [资源准备](PROVIDER_RESOURCES.md)。MRS/Geo 与完整集成仍待办。
- 进程级全局状态串行管理；运行中暂不支持同进程校验另一份配置。
- 配置显式清理；已测试无效配置后的反复重启、重复停止与队列关闭。

## 配置快照

已实现 SnapshotStore / SnapshotReader：

- 候选版本完整写入后才可激活。
- 指针原子替换，正文与 manifest 不可变。
- 通过 UUID、schema、大小与 SHA-256 验证内容。
- 失败激活保留原版本，重复激活不覆盖回滚记录。
- 当前内容损坏时可切到有效版本，并保留上一有效备份。
- 扩展只读，不因同步资料变化自动重启。

磁盘事务测试 6 项通过；加密与冲突测试 7 项通过。正式配置资料库、下载和云同步协调尚未实现。

## 模拟器与本机证据

专用设备：Velune iPhone 15 Pro Max / iOS 26.5。

模拟器应用实际生成：

    Core: 公开接口启停通过
    Runtime: 配置加载、超时、停止与重启通过
    Cipher: 认证加密往返通过

Mac CLI 也执行 Swift → C → Go 调用。完整复现入口为 scripts/verify-local.sh；最终构建记录位于 artifacts/core 各目标目录。

早期 iOS 27.0 运行时曾报 bundle 标识异常；未删除或抹掉旧设备。旧截图 p1-simulator.png 是最初启停原型，不能作为当前全部功能的证明。

## 尚未通过的验收

- iPhone 真机 Packet Tunnel、锁屏、耗电、吞吐、内存和网络切换。
- Mac 签名、安装/卸载系统扩展、睡眠唤醒。
- Reality/Vision、WS/gRPC 等真实服务商变体，Hysteria2、TUIC。
- CloudKit 容器与能力、Apple Account/钥匙串、双设备真实同步。
- 配置资料库与资源准备的正式宿主集成、完整资源格式、App 连接管理与完整界面。
- 完整分发许可与未来 App Store 条件。

遵照用户暂时使用模拟器的要求，未操作真实 iPhone。P1 退出条件仍未全部满足；已完成的独立基础设施会复用于后续阶段，但不据此勾选整体阶段。
