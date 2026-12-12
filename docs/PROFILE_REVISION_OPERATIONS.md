# 原生配置编辑与订阅更新

v0.37 实施记录，2026-12-12。基于[显式延后校验底座](DEFERRED_RESOURCE_UPDATES.md)接入正式配置详情。本阶段已完成本地验证和独立审阅修正；完整错误定位与平台验收继续待办，不据此勾选整个 P3-04。

## 操作

入口为「配置 → 配置详情」。本地 YAML 保留可编辑正文，增加默认关闭的「保存后再准备资源」；订阅保持只读原文，增加默认关闭的「更新后再准备资源」和「忽略缓存，重新下载」。检查并保存、更新订阅、取消操作和重新读取分别表达；提交期间可取消，其他修改选项不可重入。

显式延后仅检查可离线核对的结构/资源计划，保存原文后仍需进入配置资源、补齐本地输入并完整准备；成功文案不表示当前连接已经切换。条件响应明确原文版本未变、资源准备状态未改变。列表快捷更新继续使用默认严格模式；需要延后准备或强制下载时使用配置详情。

重新读取含未保存草稿时使用原生破坏性确认，提供取消。源变化保留尚未保存文本并阻止提交，用户可先复制文本，再明确重新读取。重新读取采纳资料库实际最新原文，同时更新宿主列表和资源状态，能处理提交已完成但取消回执未确认的情况。

## 任务与版本

资料库在单个 actor 临界段内返回记录和经过哈希校验的原文，页面不将分离读取的版本与正文拼成一次成功。初读固定打开时源版本/类型；本地编辑和订阅更新继续依赖资料库的 revision/摘要/来源/凭据竞争保护。

控制器每次只拥有一项工作；取消后仍等待实际工作结束，再开始重新读取或下一操作。退出、进入后台或源变化取消所属工作并隔离迟到结果；已完成提交不被宣称回滚。取消后须明确重新读取核对。源变化或删除不清空可复制草稿，通用失败保留上次原文并给出重试/重新读取入口。

## 验证

6 项新控制器测试使用实际 ProfileLibrary 和受控校验/订阅接口，覆盖严格失败和显式保存、条件响应、新原文采纳、取消排空、关闭后迟到结果、源变化期间保存、删除以及使用较早宿主记录明确重读最新版本。完整 Swift 回归已通过 338 项（Tunnel 63、Sync 55、Configuration 220）。

原生夹具仅限 DEBUG 模拟器，需合法隔离资料库 UUID 和显式测试标志；订阅响应为合成内容，页面明确标示。实际资料库、校验器、核心资源准备与文件流程不替换为成功回复；取消窗口位于合成响应之前，不能解释为真实网络或内核阻塞中断验收。

首批原生场景为 5/2/0。订阅更新、条件响应、取消/重试、深色最大字号及两个既有回归场景通过；本地编辑及草稿冲突用例暴露键盘未收起、表单滚动进入 TextEditor 的可达性问题。集中增加原生键盘“完成编辑”、交互收起及提交时失焦，并使测试从右侧留白滚动外层 Form；确认批次仍为 5/2/0：本地两个场景均在键盘“完成编辑”出现六个同标识项时失败，未认定完整流程通过；独立审阅要求把键盘工具栏移出重复 Section，由详情 Form 单一拥有，并补齐普通/最大字号唯一按钮及完整本地旅程。修正后针对性原生 3/0/0 通过，本地保存/重开/缺输入、草稿冲突/取消保留/确认读取和新增最大字号本地键盘场景均通过。此前确认批次另五项通过，因此八个不同场景分批成立，不宣称一批 8/0/0。首批摘要保留在[初次结果](evidence/v037-first-native-summary.json)、[确认结果](evidence/v037-confirmation-native-summary.json)及[审阅修正补测](evidence/v037-reviewed-native-summary.json)。审阅者将两个指定修正均评为 resolved，disposition 为 ship，仅覆盖所评分修正，见[审阅记录](evidence/v037-finish-review.md)。

## 剩余边界

真实订阅网络、iPhone 系统 TUN、Mac 扩展安装/视觉、跨设备 CloudKit、完整英文/VoiceOver、物理文件提供方和压力测试继续待办。MRS/Geo 与完整 F09 不在本阶段完成范围。最终使用说明仍按主计划 P8-06 交付，只记录实际实现和通过的行为。

14 张未修改的 XCTest 原图、逐图来源/时间/SHA-256、构建、338 项 Swift 和 15 项本地检查见[阶段证据](evidence/p3-profile-revision-operations.json)。强制下载控件已检查默认关闭，未单独扩充其原生端到端场景；条件/强制响应约束沿用资料库测试。取消发生在实际提交之后的原生转场未专项验证，控制器的明确重读逻辑与资料库提交边界分别由测试覆盖。

| 场景 | 原始截图 |
| --- | --- |
| 本地保存 | [严格失败](evidence/screenshots/v037-profile-revisions/local-strict-failure.png)、[显式保存](evidence/screenshots/v037-profile-revisions/local-source-saved.png)、[仍缺资源输入](evidence/screenshots/v037-profile-revisions/local-saved-source-missing-inputs.png) |
| 草稿冲突 | [保留草稿](evidence/screenshots/v037-profile-revisions/source-conflict-preserves-draft.png)、[重读确认](evidence/screenshots/v037-profile-revisions/discard-draft-confirmation.png) |
| 键盘单一动作 | [普通字号](evidence/screenshots/v037-profile-revisions/local-keyboard-single.png)、[最大字号](evidence/screenshots/v037-profile-revisions/local-keyboard-single-dark-large.png)、[已收起](evidence/screenshots/v037-profile-revisions/local-keyboard-dismissed-dark-large.png) |
| 订阅状态 | [原文保存](evidence/screenshots/v037-profile-revisions/subscription-source-saved.png)、[条件响应](evidence/screenshots/v037-profile-revisions/subscription-conditional-unchanged.png)、[取消后核对](evidence/screenshots/v037-profile-revisions/subscription-cancel-requires-reread.png) |
| 深色最大字号 | [首屏](evidence/screenshots/v037-profile-revisions/subscription-dark-large-first-viewport.png)、[显式选项](evidence/screenshots/v037-profile-revisions/subscription-dark-large-explicit-option.png)、[保存反馈](evidence/screenshots/v037-profile-revisions/subscription-dark-large-saved.png) |
