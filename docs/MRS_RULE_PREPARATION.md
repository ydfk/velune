# MRS 二进制规则准备

v0.42 实施记录，2026-12-13。对应 F09、P3-02 和 P7 的一部分；不勾选整个资源阶段。固定 Mihomo v1.19.34 与六份必要补丁保持不变，本轮只增加外部薄桥接和现有 Swift 流程的格式支持，没有新增依赖或 C ABI。

## 支持的输入

支持 type 为 http/file、format 为 mrs、behavior 为 domain/ipcidr 的外部规则资源。节点资源仍使用 YAML；classical MRS、inline MRS、age 加密、BundleMRS.7z 资产解包和 GeoIP/GeoSite/ASN 数据库仍不支持。普通 inline/YAML/text 规则沿用现有路径。

上游也只为 domain/ipcidr 提供 MRS 二进制行为，见 [Mihomo 规则集合格式](https://wiki.metacubex.one/config/rule-providers/#format)。实际二进制结构以固定版本的 rules/provider/mrs_reader.go、component/trie/domain_set_bin.go 和 component/cidr/ipcidr_set_bin.go 为准，不把文档最新分支视作当前归档。

配置仍由用户导入 YAML 声明。file 资源通过既有“本地文件”入口选择对应 .mrs 文件，文件选择器接受 data；App 只复制受限字节，不自动打开 YAML 中的任意本机路径。HTTP 资源通过原有受限下载器取得 Data，下载路由、认证头、默认 ATS 和取消规则不变。更新仍由 App 重新准备，运行中的内核不会自行下载或热替换。

## 有界读取

CoreBridge/resource_mrs.go 在调用上游公开策略之前，先检查不可信数据的分配长度和遍历结构：

| 项目 | 当前上限/检查 |
| --- | --- |
| 压缩资源 | 单份 16 MiB，仍受更小的 size-limit 与资源总计 64 MiB 限制 |
| 解压结果 | 单份 16 MiB，流式读取多一字节拒绝 |
| zstd | 单解码并发、低内存选项、最大窗口 8 MiB、解码内存选项 16 MiB |
| 头部 | MRS v1、声明行为一致、正数规则计数不超过 100000、reserved 长度在实际剩余字节内 |
| domain | 最多 2097152 个节点、深度 4096；完整 LOUDS 节点/边数量、叶子与位图长度、零填充、严格递增子边、可达性及终端检查 |
| domain 遍历 | 终端数不超过声明规则数两倍，终端路径字节和不超过 8 MiB，避免共享长前缀造成无界展开 |
| ipcidr | 固定 32 字节区间、有效同地址族起止、严格排序且无重叠、区间数量与声明计数受限 |
| 规范载荷 | 非空、UTF-8、无 NUL，规则数与总文字节受限，实际域名/前缀语义复核 |
| 合并 | 各外部规则资源展开文字总计不超过 4 MiB，合并前拒绝超限 |
| 最终快照 | 仍受既有 YAML 4 MiB、100000 节点、深度 64 及实际内核校验限制 |

这些是不同成本的上界，不能相加解释为扩展实际常驻内存保证。准备发生在宿主；扩展加载冻结后的 inline YAML。小压缩文件不代表一定可接受，超大常见规则集可能需要后续文件型运行资源；本阶段不宣称所有 MRS 文件均能加载。

通过结构检查后，使用公开 NewDomainStrategy/NewIPCidrStrategy、FromMrs 与 DumpMrs 生成上游规范规则。域名精确、仅子域、+. 根域与子域、单标签通配和 Unicode 由上游同一语义处理；IP 区间按上游转为规范 CIDR。冻结规则条目数是规范输出数量，不等于原始输入行数或 MRS 声明计数。

## 冻结、版本和界面

原始 YAML 和原始 MRS 字节保持不变。准备器把外部 provider 改为 inline，移除 URL/path/header/定时更新等运行下载字段，将冻结格式记为 yaml；原始二进制文件仍作为哈希校验的 SnapshotResource 保存。

元数据保留源声明的 mrs 格式，显示实际字节数、SHA-256 和规范冻结条目数。Swift 清单验证仅接受外部 domain/ipcidr MRS，原生详情格式分别显示 MRS、文本或 YAML，避免将二进制错误标成 YAML。资源详情、准备规则列表和完整文本浏览继续使用已有分组表单、SF 语义文字、玉色交互和系统导航，不增加独立 MRS 编辑器。

现有源版本、源摘要、附件 revision 与准备 revision 的身份校验继续生效；快照/缓存 schema 不变。二进制字节通过既有附件和快照机制保存，损坏候选在独立准备目录失败，不能覆盖已发布缓存。更新准备结果不会直接改变当前连接。

## 验证路径

Go 测试通过公开 ConvertToMrs 从合成 text 生成 MRS，再检查冻结结果与公开反向转换逐字一致。覆盖两种行为的源保全、无外部依赖的冻结计划、元数据原格式/规范数量、规则分页读取；实际冻结规则以 RULE-SET,DIRECT 配合 MATCH,REJECT 通过虚拟 IPv4/IPv6 TCP/UDP 到达本地 echo，不以解析成功替代规则命中。另检查非成员不能匹配。

异常输入覆盖压缩和解压后的逐字节截断、错误 magic/行为/计数/版本/reserved 长度、伪造分配长度、缺失终端、错误 IP 地址族/顺序/重叠及超量解压。解压后结构变异再重新压缩，避免所有变异都被 zstd 校验和挡住；8 秒、两个 worker 的一次有界 fuzz 共执行 72337 次，无失败。这不是穷尽所有二进制输入的保证。

iPhone 15 Pro Max / iOS 26.5 的实际 Swift/C/Go 探针执行四项集成组合：domain/ipcidr × file/合成 HTTP fetcher。各项都核对原始二进制持久重开、准备缓存重新创建后读回、MRS 元数据及两个规范成员、损坏候选失败后的缓存保留与实际 PacketRuntime 启动。HTTP 使用替代传输，不证明公网下载、服务商可达或 ATS 授权。四项明细包含在默认 16 项检查的 Resources 项内，另有独立机器报告；不能当成默认探针新增四个顶层项目。

两份固定模拟器向量来源：

- domain text：+.echo.velune.test 与 exact.velune.test，每行 LF；二进制 SHA-256 为 89d3183971d9ded8183c8ffc8f59a8529f09f7075b8c10e44d0c130f02f606fe。
- ipcidr text：127.0.0.1/32 与 ::1/128，每行 LF；二进制 SHA-256 为 8723af2cedfdf4e847f98a052b4a85f92a4633214ea37656725d37b901ce65aa。

源文本可通过固定上游公开 ConvertToMrs(TextRule) 重建；向量只有合成域名和回环地址，不包含用户资源或凭据。

## 复现

```sh
scripts/core-go.sh test -race -count=5 -tags no_easytier,with_low_memory -run '^TestMRS' .
scripts/core-go.sh test -tags no_easytier,with_low_memory -run '^$' -fuzz '^FuzzMRSDecodedStructures$' -fuzztime=8s -parallel=2 .
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/verify-local.sh
```

签名构建并在指定模拟器启动 Velune-iOS-Probe 可生成 Documents/probe-result.txt 和 mrs-probe-result.json。采集前移除这两个旧报告，只操作已确认的模拟器；核对四项行为/来源、二进制摘要和全部步骤为真。原生资源旅程使用 Velune-iOS-UITests/MRSResourceJourneyTests，测试专用来源只在 DEBUG 模拟器、显式环境标记和隔离 UUID 下启用，替换的只有下载传输，准备/缓存/规则读取是真实实现。

## 本轮完成记录

完整 verify-local.sh 通过 352 项 Swift（63 Tunnel、55 Sync、234 Configuration）、63 项 Go 常规顶层与一个 fuzz 目标的三个种子、race/vet、独立备份向量、三平台归档、六产品构建、包结构和 Mac C ABI。四项 MRS 常规专项各重复五次，共 20 次顶层、145 次具名功能子场景通过；其中实际双栈 TCP/UDP 分流每轮八项。

原生两条旅程分别覆盖浅色普通字号、深色最大辅助字号：详情实际 MRS 标记、两个冻结成员、完整正文、摘要、App 重开，以及实际坏 MRS 更新后的校验失败、旧摘要/规则保留。首轮为 1 通过/1 失败，大字号测试返回列表后向错误方向滚动，未找到更新按钮；仅修正测试先回到说明再向下寻找操作区，确认轮整组 2 通过/0 失败/0 跳过。未删除首轮失败，也不把其部分截图当成整组通过。

[18 张原始截图来源](evidence/v042-screenshots.json)均来自确认轮，不修改图片。深色声明段截图是滚动位置，不能充作完整 MRS 字段或整页证据；两种字号的格式值另有测试断言。Impeccable 独立完成审阅为 [ship](evidence/v042-finish-review.md)，只覆盖本轮 iPhone 既有资源路径窄变更；DESIGN.md 由 documenter 增补，不扩成 Mac 视觉或完整辅助功能验收。无产品位图新增。

## 边界与后续

本阶段不改变原始同步或加密备份格式，MRS 附件仍是本机私有输入；iCloud 原文到达其他设备后仍需补齐 file 资源。Geo 数据库、文件型大规则、更多下载策略、真实文件提供方、真实系统 TUN、Mac 视觉和跨设备 iCloud 继续待办。最终操作说明按 P8-06 统一交付。

完整源码、当前归档、回归、原生结果与早期构建失败记录见[机器证据](evidence/p3-mrs-rule-preparation.json)。
