# Product

<!-- impeccable:product-schema 1 -->

## Platform

ios

## Stack

原生 SwiftUI，iOS 26+ 与 macOS 26+；仅 Apple Silicon Mac。Mac 使用独立原生窗口，不使用 Catalyst。网络内核为固定版本 Mihomo 与薄桥接。

## Users

用户本人，主要在 iPhone 与 Mac 上管理配置、策略组和系统隧道；已拥有付费个人 Apple Developer 账号。当前用户明确要求先使用模拟器验证。

## Product Purpose

微澜 Velune 让个人 Apple 设备方便地使用 Clash/Mihomo 配置生态。日常操作集中在连接、选择节点与切换配置；常见能力按一期计划逐步实现，复杂覆写放在二期。

## Capabilities and Constraints

- 以 TUN 为主要路径，一期必须包含 iCloud 同步。
- 主要协议包括 SS、VLESS、Trojan，按主计划覆盖主流协议与实际变体。
- 同步资料不直接改变其他设备的连接状态。
- 尽量不修改内核，不使用私有隧道 fd；当前有四份已记录的最小并发补丁。
- 不将构建、核心解析或模拟器调用当作真实系统 VPN 验收。
- 先供自己的设备使用；未来可能评估美区等 App Store，尚未授权发布。
- 后续考虑 Apple TV。
- 完整范围与验收以 [VELUNE_PLAN.md](VELUNE_PLAN.md) 为准。

## Brand Commitments

名称微澜 / Velune；气质安静精致，联想到自然、光线和空间。Logo 不直接使用盾牌、锁、地球等代理软件常见符号。用户认可现有 Logo 概念方向，生产图标仍需制作。

## Evidence on Hand

已提交配置资料库、认证加密、资源准备和本机核心测试。当前正式宿主已有原生配置管理、节点控制、活跃连接查看/单条断开，主/子规则只读浏览，以及限量日志摘要和主动诊断导出页面；已接入配置资源声明/冻结数量/文件校验详情和下次连接缓存的手动准备更新，以及固定准备版本的规则成员单页浏览、完整搜索和文本分段；已接入本地附件按规范路径选择/替换、独立准备和移除，以及默认关闭的显式缺附件首次导入；页面区分输入已保存与准备成功，附件暂不进入同步或备份。相关界面区分未连接、本地核心和合成测试，诊断只保存已加载的固定代码摘要。真实 iPhone TUN、Mac 扩展安装和 iCloud 跨设备实测仍未完成。

## Product Principles

1. 只显示实际状态和实际数据。
2. 导入或更新失败保留最近有效资料。
3. 常用操作简洁，高级资料可逐层展开。
4. 使用原生平台导航、授权和辅助功能。

## Accessibility & Inclusion

主计划要求简体中文、英文、Dynamic Type、VoiceOver、减少动态效果和减少透明度。当前已有原生字号与语义控件基础；完整本地化和辅助功能验收仍待完成。
