# Geo 数据库准备与运行隔离

2026-12-13，v0.43。本地核心、Apple ABI 和本轮 iPhone 原生窄范围验收已通过。真实系统 TUN、移动网络、扩展内存/功耗、Mac 视觉和跨设备 CloudKit 尚未验收。

## 行为

原始配置保留。GEOSITE、GEOIP、SRC-GEOIP、IP-ASN、SRC-IP-ASN、逻辑/子规则、inline 或外部 classical 规则及 DNS Geo 条件，仍交给固定 Mihomo v1.19.34，不展开成替代规则。

| 实际依赖 | 数据库 |
| --- | --- |
| GEOSITE 与 GeoSite DNS 条件 | GeoSite.dat |
| GEOIP，geodata-mode: true | GeoIP.dat |
| GEOIP，默认/false | Country.mmdb |
| IP-ASN | ASN.mmdb |

GEOIP,LAN 不需要国家数据库。外部 classical 的实际载荷可能到下载后才暴露 Geo 依赖，因此先取得初始 provider/直接依赖，再根据真实字节发现和取得缺少的数据库，不给每份配置下载全部数据库。

初始地址来自固定上游；geox-url 可指定 HTTP/HTTPS。Geo 不另传秘密请求头，沿用现有有界下载器。已编译配置的数据库声明是明确的本地附件依赖，使用规范数据库文件名，不能当作不需要资源的独立 YAML。

## 事务与快照

- provider 和 Geo 共同计入每文件 16 MiB、总计 64 MiB、64 份资源预算。原始二进制参与快照身份。
- 编译配置的 velune-geodata 清单绑定种类、稳定哈希文件名、实际大小与 SHA-256；provider 冻结为 inline，Geo 保留二进制。
- 固定 memconservative loader，关闭内核自动更新、清空四个下载地址；缺失、坏文件或摘要改变在上游解析前拒绝，不读取旧 home 或隐式补下载。
- SnapshotReader 验证全部资源，只返回 Geo 的已验证位置；扩展以 64 KiB 块重新核对和复制，O_NOFOLLOW 拒绝末级链接，不同时载入全部 provider 文件。持久 schema 1/2/3 保持兼容。
- 核心再次核对并复制到会话专属目录。启动失败和停止先排空旧会话，再关闭读取器、清空 matcher 缓存、删除目录。
- 配置默认 Geo 模式不继承其他资料；默认值读取和解析/应用的全局 Geo 设置同步保护。
- 原文、附件、缓存和运行快照的版本隔离继续生效；更新面向下次连接，失败保留已发布缓存。

## 二进制边界与补丁

DAT 以有预算的 protobuf wire 检查固定层级、字段长度、分组、CIDR、正则和枚举，不按声明长度无界分配。固定上游以 CN 验证 DAT，缺失时会替换下载，因此在进入上游前明确拒绝。

MMDB 在反射解码前限制元数据，再检查树引用、循环、完整 32/128 位地址深度及可达记录；记录的容器、深度、字符串和访问总数也受预算限制。Meta-geoip0、sing-geoip、国家映射与 ASN 记录必须符合固定读取器形状，避免断言和切片崩溃。

第七份 [可选 MMDB 读取器绑定补丁](../patches/mihomo/0007-embedded-mmdb-readers.patch) 解决所有权：原 Reload 只重置 once、不关闭旧读取器，ASN 懒加载失败还会终止进程。桥接通过 FromBytes 打开已验证内容，成功绑定后由幂等 release 唯一关闭；拒绝覆盖未释放绑定，退休 release 不影响新绑定。原懒加载函数保持实现。原六份补丁与 v0.42 字节相同，三平台清单记录七份哈希，不能描述为零修改内核。

## 页面

沿用配置详情 → 配置资源 → 资源详情。Geo 独立标为“Geo 数据库”，显示 DAT/MMDB、校验状态、真实大小和摘要；没有虚构的 provider 条目数或数据库成员入口。外部 classical 隐藏依赖准备后补入清单。详情是打开时核对的记录，失败保留上次读取，更新后重新连接才生效。

## 验证

- 四类数据库虚拟 IPv4/IPv6 TCP/UDP 共 16 条往返。
- GeoSite DNS 策略与 DAT/MMDB 回退的匹配/不匹配，共 24 条虚拟 UDP/TCP A/AAAA 查询。
- 数据换代、坏摘要/链接/清单、late classical、退休 release、并发默认模式、失败清理；五轮竞态复测 60 个顶层结果、80 条流量和 120 条 DNS 查询全部通过。
- Swift 356 项通过；新增暂存权限、不可覆盖、同长度篡改、链接替换、非 Geo 资源完整性和元数据语义检查。
- Apple Swift/C/Go 五组流程：四类直接依赖与 late classical，实际准备、节点目录、缓存重开、流式快照、核心启动/停止、坏候选保留缓存。
- 二进制模糊测试 97,618 次，四个有效种子、双 worker、8 秒预算；没有崩溃。
- 官方公共发行五份资产的有界读取形状通过；数据库只在本机临时目录，仓库只记录发行元数据/大小/摘要，不证明任意未来发行或真实设备内存满足要求。

保留早期失败：测试向量的长字符串编码修正、MMDB 的 IPv6 版本与地址位宽区别、Swift 已存在暂存目录重用修正。未签名模拟器构建导致 Keychain 相关检查失败；Xcode 标准模拟器签名后整套 16 项通过。人工补签曾被模拟器拒绝启动，不作为成功证据。

主入口 scripts/verify-local.sh 已通过三平台归档、六目标构建、Bundle 检查和 Mac ABI。最终完整 Go 竞态 74 个普通顶层测试和两个 fuzz 入口的种子全部通过；Geo 专项五轮复测通过。证据位于 docs/evidence/v043-*；[32 张原始截图及来源](evidence/v043-accepted-screenshots.json)已获独立 [ship 审阅](evidence/v043-finish-review.md)。首轮两条功能旅程整组 2/0；截图确认整组 1/1，浅色因小位移未越过拖动阈值、8 点边距断言失败，保留断言修正最小拖动后仅浅色补测 1/0。最终图集分别使用这两份通过的明暗场景，不称最终整组 2/0。两端额外 Release 宿主/扩展构建与包结构通过，合成 Geo 夹具标识不在包内；这不是签名安装或扩展激活验收。

未操作真实 iPhone、建立系统 VPN、访问真实 CloudKit 或公开发布。最终用户操作说明仍在完整计划完成后的 P8-06 交付。

参考：[Mihomo Geo 配置](https://wiki.metacubex.one/config/general/)、[MetaCubeX 数据发行](https://github.com/MetaCubeX/meta-rules-dat/releases/latest)。
