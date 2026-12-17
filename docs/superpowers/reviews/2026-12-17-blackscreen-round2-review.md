# 多源预览黑屏 round 2 范围复审（1ad1b9c）

- 日期：2026-12-17
- 复审对象：提交 `1ad1b9c`（diff 范围 `f8294c4..1ad1b9c`）
- 复审性质：只读范围复审；未修改任何源码
- 验证：定向类复跑 `HummingbirdTests/MultiSourceCompositionTests` —— 19 tests, 0 failures（含两条新钉测），exit 0

## 1. 单源零漂移 —— 达成

`usesCompositionPlayback`（ZoomEditorWindow.swift:330-332）= `previewCompositionPlayer != nil || isMultiSourceDocument`。单源文档且无合成会话时（player == nil），它与旧 `isMultiSourceDocument` 在每个替换点取值恒等。

旧文件共 12 处 `isMultiSourceDocument` 引用（1 处定义 + 1 处新定义内引用 + 11 处门），逐一对照（旧行号 → 新行号）：

| 替换点 | 旧 | 新 | 单源无会话行为 |
|---|---|---|---|
| `seek(to:)` 合成分支门 | 762 | 773 | 等价（不进合成分支，走既有映射/合成窗逻辑，逐位未动，ZoomEditorWindow.swift:777-808 与旧版逐字一致） |
| `beginPlayback` 未就绪 guard | 2365 | 2376 | 等价（两条件均 false，不早退） |
| `beginPlayback` 合成分支门 | 2374 | 2385 | 等价 |
| `endPlayback` 合成分支门 | 2415 | 2426 | 等价 |
| `playbackTick` 合成单拍门 | 2484 | 2495 | 等价 |
| `applyPreviewRate` guard | 2646 | 2657 | 等价 |
| `schedulePreviewRebuild` guard | 2875 | 2887 | 等价（见下「清理条件收紧」） |
| `retryPreviewBuild` guard | 2909 | 2921 | 等价（无会话单源直接 return） |
| 构建完成代次守卫 | 2947 | 2959-2960 | 等价（见 §3） |
| 源片播放器状态观察器 | 3159 | 3191 | 等价（观察器体其余逐字未动，3182-3239） |
| `previewPreparationOverlay` 门 | 3614 | 3646 | 等价（单源无会话恒 EmptyView） |

diff 实证：源文件 11 个 hunk 中，上述 11 处每处**只改门表达式**，函数体其余未动（`git diff` 逐 hunk 核对）。`isMultiSourceDocument` 只剩定义处（317）与 `usesCompositionPlayback` 内引用（331），符合「保留文档形态查询」的声明。

**清理条件收紧说明**（schedulePreviewRebuild else 分支，2891-2892）：删掉了旧条件里的 `previewCompositionPlayer != nil`。该分支仅在 `usesCompositionPlayback == false` 时可达，此时 player 必为 nil，旧条件恒 false——删除的是死条件，非行为变化。真正的行为变化（单源文档但会话存活 → 不再 teardown、继续重建）是 round 2 的**有意语义**，注释 2883-2885 明示。

**结论：单源文档且无合成会话路径逐位等价，零漂移达成。**

## 2. 重建分支正确性 —— 达成（一处 Minor 备注）

`installCompositionPlayer(with:)`（3007-3038）分两支：

**首次构建支（3024-3037）**：与旧版（旧文件 2994-3010）逐行等价——创建实例、`removeCompositionTimeObserver`、volume、`previewCompositionPlayer = newPlayer`、`.ready`、`installCompositionTimeObserver(on:)`、`seekCompositionPlayer`、wasPlaying 恢复四件套（play / `ensurePreviewMusicPlayer` / `resumeVoiceoverMusic` / ticker 兜底补挂）。旧版的 `previewCompositionPlayer?.pause()` 在首建分支本就无效（此时 player 必 nil），删除无影响。

**重建支（3010-3022）**：wasPlaying 恢复**成对完备**——`existing.play()` + `ensurePreviewMusicPlayer()` + `resumeVoiceoverMusic()` + `if playbackTicker == nil { startPlaybackTicker() }`，与首建支、`beginPlayback` 合成分支（2387-2407：play + resumeVoiceoverMusic + ticker；ensurePreviewMusicPlayer 在 2382 统一先做）三方一致。ticker 不停转（重建不停表），`== nil` 判断是防御性兜底；`playerPausedTickCount` 无需清零——`pendingCompositionSeek != nil` 的 ticker 前置分支每拍清零（3100-3101）。

**落位语义一致**：重建支 `seekCompositionPlayer(existing, to: target)`（3015）与旧版换新 player 后 `seekCompositionPlayer(newPlayer, to: target)` 调同一函数（3041-3054）：`pendingCompositionSeek = time` → token 递增 → 零容差 seek → 落定回调清 pending（token 过期丢弃）。目标同为 `min(max(playhead,0), max(outputDuration,0))`（3008，同旧版首行）。差异仅在作用对象从新实例变为同实例——对 `pendingCompositionSeek` / ticker / 观察器而言语义不变。

**周期观察器绑 player 属实**：`installCompositionTimeObserver(on:)`（3074-3089）用 `player.addPeriodicTimeObserver`——AVPlayer 实例级 API，`replaceCurrentItem` 不影响其存活；守卫 `self.previewCompositionPlayer === player`（3079）在实例不变的前提下持续为真。注册点唯一（首建支 3030）；重建支**不摘不挂**——无双注册；teardown 摘除（3148）——无漏注册。claim 成立。

**Minor 备注**：重建支不再像旧版那样在替换前 `pause()` 旧播放器（旧版 2999 行）。影响面分析：`isPlaying == false` 时合成播放器必已 pause（`endPlayback` 2427 / teardown 3149），`replaceCurrentItem` 保持 rate，替换后保持暂停——正确；`isPlaying == true` 时替换后立即 `play()`（3016-3017），中间无窗口。旧版 pause 是「换实例」语境的防残响措施，「换 item」语境下无对应风险。**不构成缺陷**，仅记录语义差异。

## 3. 访问生命周期 —— 达成

**释放时序**（2966-2970）：`previousAccessStop = previewSourceAccessStop` → 换入新 `access.stop` → `installCompositionPlayer(with:)`（内含 `replaceCurrentItem`，同步执行，3012）→ `previousAccessStop?()`。旧来源访问的释放在新 item 装上**之后**，与旧版「先换人再释放」的次序一致；替换前旧合成仍读源的风险窗口与旧版相同（这正是注释 2966 声明的保守次序）。

**会话已关闭丢弃分支**（2957-2963）：`usesCompositionPlayback` 为假当且仅当「降级单源且 player == nil（无会话）」——此时无处可装新合成，丢弃并 `access.stop()`，语义正确。补充分析：正常「会话已关闭」路径（`teardownMultiSourcePreview` 3145 递增 generation、3150-3151 清 player）下，`generation == previewBuildGeneration` 守卫先行丢弃——`usesCompositionPlayback` 是冗余但无害的后备条件。降级单源但会话存活（player != nil）时判定为真 → 照常重建并装入单源构成——round 2 的有意语义（326-327 注释），且重建产出是「当前文档的成品时间线」，行为等价。

降级清理链完备性交叉验证：既有钉测 `testDegradingToSingleSourceResetsFailedPreparationState`（MultiSourceCompositionTests.swift:726-767）覆盖「失败态（player nil）降级单源 → teardown 复位 .ready」，本轮 19/19 全绿——`usesCompositionPlayback` 门下该路径未被破坏。

## 4. retryPreviewBuild 门改动 —— 达成（无死按钮、无越权）

失败态（`previewPreparation == .failed`）唯一可达路径：`rebuildPreviewComposition` catch 且 `previewCompositionPlayer == nil`（2987-2992；player != nil 的重建失败走 2983-2986 保 `.ready`）。故失败态恒有 player == nil，此时 `usesCompositionPlayback ≡ isMultiSourceDocument`——**改后门的可达性与旧门逐位相同**。

- 无死按钮：覆盖层只在 `usesCompositionPlayback` 为真时渲染（3646），`.failed` 出现即门为真 → 重试必可达。
- 无越权：单源无会话（门为假）时覆盖层不渲染、`retryPreviewBuild` return（2921）。「失败后降级单源」场景在降级的文档变更路径（applyEdit 2324 / applyDocument 2214 / 装载 686、722 均调 `schedulePreviewRebuild`）上先被清理复位 `.ready`（2887-2895），按钮随之消失——不存在门为假却显示按钮的死态。

## 5. 钉测有效性（变异推演）—— 达成

对「回退到旧实现（重建新建 AVPlayer 实例）」逐断言推演：

**testPreviewRebuildKeepsSamePlayerInstanceAndReplacesCurrentItem**（519-560）：
- `previewBuildCountForTesting == 1`（543）——排除「根本没重建」的变异；
- `rebuiltPlayer === firstPlayer`（546-547）——旧实现下为 false，**必红**；
- `rebuiltItem !== firstItem`（550-551）——钉住第二个失效面：若变异为「复用实例但忘了 replaceCurrentItem」（合成内容陈旧但不黑屏），此断言必红。两条正交，主变异与旁路变异均被杀。

**testRebuildDuringPlaybackKeepsSameInstancePlayingAndAdvancing**（563-623）：
- 起播确认 `.playing`（584-587）先建立前置；
- `previewCompositionPlayer === player`（594）——旧实现下必红；
- `isPlaying` 保持（596）+ 恢复轮询至 `.playing`（598-604）——杀「复用实例但丢 wasPlaying 分支」变异（丢 play() 则 `.playing` 断言超时失败）；
- 播放头落成品轴内（607-609）与时钟推进 >0.05s（610-616）——杀「替换后时钟/状态死锁」类变异。

未覆盖面（如实记录，非缺陷）：重建「按播放头落位」的**精确值**（seek 到 playhead 而非 0）未被新钉测强钉——重建后播放头在轴内即可通过。精确落位语义由 `seekCompositionPlayer` 的既有实现与 `testMultiSourceDocumentBuildsCompositionPlayerAndSeeks`（318）的路径覆盖间接保障；可接受。

## 6. 回归面 —— 达成

`git diff --numstat f8294c4..1ad1b9c`：仅两个文件——
- `ScreenRecorder/Sources/UI/ZoomEditorWindow.swift`（+60/−28）
- `ScreenRecorderTests/MultiSourceCompositionTests.swift`（+107/−0）

测试文件**零删除**：既有钉测期望无一被改。源文件 28 行删除全部落在：11 处门表达式、`schedulePreviewRebuild` 清理条件的死条件删除、`installCompositionPlayer` 签名/首建支重排（功能等价）。新增行为面（会话内降级单源继续重建、覆盖层会话判定）均为注释明示的有意变更。定向类 19/19 全绿实证无既有回归。

## 结论：Approved

六项复审要点全部达成。无 Critical / Important 问题。

**Minor（记录在案，不阻塞合入）**：
1. 重建支不再预 pause 旧播放器（§2）——「换 item」语境下无对应风险，属语义演进；建议保留此分析记录供后续评审追溯。
2. 新钉测未强钉「重建按播放头精确落位」（§5）——现有间接覆盖可接受；如后续改动 `seekCompositionPlayer` 或落位目标计算，建议补精确值断言。
