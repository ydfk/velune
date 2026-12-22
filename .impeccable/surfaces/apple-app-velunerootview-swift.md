---
version: 1
slug: "apple-app-velunerootview-swift"
primary_target: "Apple/App/VeluneRootView.swift"
related_targets: ["Apple/App/OverviewView.swift","Apple/App/TidePanel.swift","Apple/App/RoutePanel.swift","Apple/App/NodeListView.swift","Apple/App/ProfileListView.swift"]
---

## Direction contract
操作模式为 Operate。首要路径是连接、选择节点、切换模式。海青色双波纹沿用微澜图标，在一个连续的海面上显示连接状态与唯一主操作。保留原生导航、分段控件、列表及系统玻璃，状态靠文字和符号区分。数据来自实际会话，离线预选明确标记。窄屏按操作顺序排列，宽屏将网络活动放在右侧。入口来自概览、节点、配置和 Mac 菜单栏。参考 Clash Verge Rev 的快捷操作、ClashMi 的配置列表和 Surge 的策略分工，独立实现界面。

## 实现与边界

概览用 Canvas 绘制三层静态波形，连接状态以文字为准。首次使用时单列展示订阅链接或二维码、本地文件、粘贴节点链接三个入口。常规概览在可用宽度达到 700 pt 时左列放分流与节点，右列放网络活动，窄屏按此顺序纵排。

规则模式优先显示已固定的可手选策略组，全局模式查找 GLOBAL，直连模式隐藏组入口。离线预选只使用与所选配置及原文版本匹配的准备目录。配置行的勾选表示本机选择，“正在使用”另标当前会话的配置。

本次截图覆盖 iPhone 模拟会话、离线直连预选和多订阅列表。Mac 布局与辅助字号行为依据代码记录，真实隧道另行验证。
