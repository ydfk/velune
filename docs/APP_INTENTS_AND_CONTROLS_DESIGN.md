# 快捷指令与系统控制入口（待实施）

2026-12-14，P5-04 后续设计。当前尚无 AppIntent／ControlWidget 实现或系统可见性验收；本记录不代表能力已经交付。继续完成节点导入和照片／相机等独立模块后推进。

## 功能与真实回执

提供连接、断开、读取状态和选择供下次连接的配置；模式／节点选择按实际运行会话能力接入。实体只携带稳定资料标识、名称和必要状态，不把 YAML、来源地址、令牌或密码放进 Shortcuts 参数、日志、返回对话或 Spotlight。

连接需要复用已有资源准备、源版本核对、候选快照激活及失败回滚。当前 VeluneAppModel.connect() 会捕获错误用于界面，TunnelController.connect() 成功返回时也可能仍处于 connecting；Intent 不能直接把二者返回当作“已连接”。需抽出带有限结果的共享命令协调器，等待系统与匹配扩展身份回执，分别返回正在连接、已连接、失败／需授权，不伪造成功。断开同样核对真实系统状态。

选择配置只改变本机下次连接选择；不通过同步控制其他设备，不暗中重启当前隧道。执行前重新验证实体仍存在、来源修订和当前运行会话，拒绝过期选择。重复、相反或取消命令须有所有权代次与有界等待，不能让迟到命令覆盖用户新的操作。

## 进程与系统入口

需要前台授权／准备的动作放在宿主，并使用明确的运行模式。Apple 的运行模式和执行目标由系统共同决定，扩展内的 Intent 不能任意转到前台；实施时同时检查 iOS／macOS 26 的实际 SDK availability 和元数据归属。[Apple 运行位置与模式](https://developer.apple.com/documentation/appintents/configuring-the-runtime-behavior-of-your-app-intents)、[supportedModes](https://developer.apple.com/documentation/appintents/appintent/supportedmodes)。

系统控制使用原生 WidgetKit 控件。Toggle 按 SetValueIntent 收到的目标布尔值执行，避免依赖旧缓存盲目翻转；currentValue 读取真实状态，读取失败不回填一个虚假的“已断开”。图库预览数据仅用于图库，不混作当前状态。具体 target membership、控件刷新及系统呈现逐项验收。[Apple 控制入口](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system)。

## 推进与验收

1. 先整理宿主初始化和命令回执边界，保留已有 UI、快照与回滚行为；核心不增加 HTTP 控制端口。
2. 用纯协调器测试覆盖冷启动、无配置、能力未配置、取消、过期实体、相反命令竞争、超时、匹配身份与真实状态迟到。
3. 加入宿主 Intent／实体／AppShortcuts 元数据；核对简中／英文、无敏感参数和系统能发现的实际动作。
4. 通过指定模拟器的真实 Shortcuts／系统入口调用确认拒绝真实 VPN 能力、状态和界面导航；不能仅直接调用 perform() 就声称系统集成完成。
5. 加入系统 Control target 和原生值／动作；检查图库、当前值、目标值、刷新、前后台与权限错误。
6. 真实 iPhone 与签名 Mac 扩展的连接／断开、锁屏／重启和系统展示留待用户授权的真实设备阶段，不操作当前无线 iPhone。最终使用说明记录实际可用入口和限制。

Apple 页面于本次设计节点查阅；软件及 API 继续变化，实施时以本机 SDK 和实际结果复核。
