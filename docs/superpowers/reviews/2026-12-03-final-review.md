# 整分支评审 — 3600572..b286194（feat/02png-editor-functions）

评审范围：38 提交、13 文件、769 测试全绿（控制者已独立跑过一次 769/0）。
评审方式：分段读完整 diff（模型层 → 渲染/混音 → 播放时钟 → 检查器/工具栏 → 时间线 → 测试）；关键结论用独立编译的 `EditDocument.swift + ZoomSegment.swift + ZoomTransforms.swift` 小程序与 `AVAudioFile`/`AVPlayer` 小程序做了实证，见文末「实证记录」。

## Strengths

- **模型层的地基做得很扎实**：`EditTransform`/`EditClip`/`EditVoiceover` 全部手写 Codable + `decodeIfPresent`，`EditKeyframe` 用可选属性集而非拆类型；旧草稿兼容路径有钉测（v3/v5 各自一组）。`validate` 的「作者顺序 + 对任一已保留片段判重叠」配合倒放分割的镜像寻址，解决了本轮最深的模型陷阱（保序）。
- **字段携带清点完整**：`clipsDocument()`/`currentDocument()`/`applyEdit`/`applyClipEdit`/`applyDocument`/`loadMediaInfo`/`init` 七处 + `EditDocument` 九个内部构造点全部补齐 `blendMode`/`voiceover`/`scaleY`/`flipH`/`frozen`/`reversed`；`testModelRoundtripCarriesAllNewFieldsThroughUnrelatedEdit`/`testClipEditPathKeepsBlendMode`/`testDraftReopenLoadsAllFieldsIntoModel` 形成真钉测。尤其 `init` 全字段装载（1158806）修掉了 4b 起「重开草稿即抹盘」的既有数据丢失缺陷。
- **波纹助手统一**：`shiftedKeyframes`/`rippledKeyframes` 与 `insertingClip`/`trimmedClip` 的实现把「整帧保留只改 outputTime」收敛到一处；顺带修掉了 `removingOutputRange` 旧的重建丢属性 bug。冻结/倒放的导出帧计划 + reader 丢弃闸 + 锚点纳入计划首帧的设计是正确的（前导/中段合成段都有像素级钉测）。
- **渲染两路径与预览的复合顺序**：Task 13b 两轮修复把「先缩放后旋转」的实测矩阵钉进测试，并以导出实现为准；非等比缩放预览也补上了祖先链探针断言。这种「实测否定评审意见」的处理方式是正确的。
- **播放时钟的重构方向正确**：`PlayheadTick` 把「源时间直赋播放头」的既有缺陷修复成映射 + 纠偏，播放期 ticker 成为播放头唯一写者，观察器只保留 isPlaying/跟随/配音自动停；合成窗的穿越检测（成品轴 + 源轴兜底 + 未跟踪跳变 + 窗尾恢复闸）覆盖了多种边界，测试对纯谓词的覆盖很密。
- **测试与变异验证的纪律**：关键节点有变异验证记录（冻结落位、倒放丢弃闸、align margin、scaleY 打帧、预览复合顺序、接缝闸），并保留了看图快照夹具（离屏渲染 ZoomEditorView 为 PNG），这是本仓库此前没有的能力。
- **配音/混音**：per-track 预检（坏轨不连带吞好轨）、起点偏移、循环/直插两种语义、临时文件安全替换、防回灌、片尾自动停、录制中不渲染配音行——安全属性处理得比一般实现更克制。

## Issues

### Critical (Must Fix)

#### C1. 波纹删除只「部分覆盖」定格段时：整段定格被删、删掉的时长多于选区、后续关键帧错位甚至落到成片之外
`ScreenRecorder/Sources/Core/EditDocument.swift:686-687`（`if clip.frozenDuration != nil { continue }`）+ `:712`（`let shift = hi - lo`）。

问题：`removingOutputRange(lower:upper:)` 对与 `[lo,hi)` 相交的定格段**整段丢弃**（这是计划 Task 3 的既定决定），但关键帧平移仍按选区长度 `hi - lo` 计算。定格段整段消失使输出时长实际缩短了「定格段全长 + 选区长度中落在其外的部分」，于是：
- 选区右侧内容在成品轴上位移 ≠ `hi - lo`，所有选区右侧关键帧错位；
- 键位可能被平移到 `outputDuration` 之外（渲染时该属性在这些 t 上仍取末帧值，但用户已看不到该关键帧，效果等同丢失）。

实证（独立编译的模型代码，文档 `A[0,2) + frozen(2,3s) + B[2,4)`，keyframe @6）：
```
删除 [2.5, 3.0)（只选中定格中的 0.5s）
→ clips = A + B，outputDuration 7.0 → 4.0（应 ≈ 6.5）
→ keyframe @6.0 → 5.5（成片只剩 4.0s，关键帧已越界）
```
更糟的是 `[1.5,2.5)` 这类跨 A|定格 边界的选区：A 缩短 0.5、定格整段 3s 消失、B 保留，成品 7→3.5s，B 的内容从输出 5..7 移到 1.5..3.5，而关键帧只 −1。

为什么重要：轨迹里出现任何定格段后，用户任一「拖选删除」只要部分盖住定格块，就会**静默多删内容并打乱剩余关键帧**——这正是本仓库两次踩过的「编辑互相抹空」同类事故；且没有任何提示，只能靠撤销恢复（撤销栈还被逐事件压栈）。

怎么修：对部分覆盖的定格段按「保留窗口外部分」处理——`removingOutputRange` 在定格段相交时按 `lo/hi` 切成前/后两个 `frozenDuration` 缩短的定格段（输出连续、语义正确）；同时把关键帧平移量改为**实际输出时长变化**（`旧 outputDuration − 新 outputDuration`，或直接内容锚定重映射），而不是 `hi - lo`。补测试：定格段内删除、跨边界删除、跨定格的双侧裁切。

#### C2. `movingSeam` 的关键帧波纹与画面内容不自洽：拖接缝（分割后调刀口）会在画面完全不变的情况下平移并丢弃关键帧；来回拖会持续左漂
`ScreenRecorder/Sources/Core/EditDocument.swift:1077-1084`（`shrinkWindow` 计算）+ `:1089-1093`（`rippledKeyframes` 应用）。

问题：内接缝两侧片段源区间首尾相接（`left.sourceEnd == right.sourceStart`，正是 ⌘B 分割后的常态）时，把共享切点从 s₀ 移到 s 只是把同一段连续源内容在「左段末尾 / 右段开头」之间重新分配：成品轴上每个时刻看到的源画面**逐帧不变**、总时长也不变。但当前实现按「被裁窗长」丢弃窗内关键帧并把窗右侧整体左移：
```
[0,5)+[5,10)，keyframe @4、@7；seam 1 → 源 3
→ 输出仍为 10s，output 5/7 仍映射源 5/7（画面不变）
→ 但 keyframe @4 被丢、@7 被移到 5（现在控制源 5 的音量）
再拖回源 4 → @5 再左移到 4
```
即：**拖接缝左移和右移都产生负向平移**，来回拖动会让接缝右侧关键帧单调左漂，最终被 `validate` 当作负时间丢弃。这在本批之前不存在（旧 `movingSeam` 不动关键帧，对等速连续段恰好是正确的），属于本批引入的回归，且会破坏既有音量自动化。

为什么重要：接缝拖拽是既有高频交互，音量关键帧是 4c 已上线功能；一次普通拖拽就静默改变了音量/变换动画的落点，用户几乎不可能察觉。

怎么修：把波纹语义改成**内容锚定**：对每个关键帧取旧文档 `sourceTime(forOutputTime:)` 的源时间，再用新文档 `outputTime(forSourceTime:)` 求新位置，落在被删内容上的才丢弃（这对插入/裁剪/删除/接缝移动都成立，且能统一现有助手）。最小修复：等速且两侧源区间相接的内接缝移动直接**不动关键帧**；其余情况按「实际输出时长变化」平移选区右侧，而不是按收缩窗长。注意：`ScreenRecorderTests/EditDocumentTests.swift:145 testMovingSeamShiftsKeyframes` 与计划 Task 5 的「被裁窗长/内容锚定」表述本身就是错的，修代码时必须同步改测试与计划（计划原始 prose 的「净 Δ」反而更接近正确，但「窗内丢弃」也不对）。

### Important (Should Fix)

#### I1. 工具栏「镜像」在预览里完全没有效果（导出才生效），违反规格 B1「预览等价」与「不搞假活」反目标
`ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:2532`（`.scaleEffect(x: t.scale, y: t.scaleY ?? t.scale)`）。

导出路径 `OfflineZoomRenderer.applyingFrameTransform` 把 `flipH` 并进 x 缩放符号（`OfflineZoomRenderer.swift:672`），但 `centerPane` 的 SwiftUI 近似完全没有 `flipH` 项；工具栏镜像按钮 `model.toggleFlipH()` 只改文档，预览零反馈。规格 B1 明写「渲染两路径 CI 仿射翻转；预览等价」，且预览口径总原则是「所见即所得，不搞『导出生效』的死观感」。混合模式没做预览是已裁定的偏差（Ruling X，行上有 help 注明），镜像没有任何注明，用户会认为按钮坏了。

修：`x: t.scale * (t.flipH ? -1 : 1)`；同时扩 `EditorSnapshotTests.testPreviewMatchesExportCompositionOrder` 加 flipH 分支（期望矩阵按导出实现现算）+ 变异验证。注意预览复合顺序测试的期望值需相应更新。

#### I2. 变换关键帧被当作音量关键帧画在音频车道，且可被拖动/⌥删除；同一时刻补音量帧会与变换帧互相吞掉
`ScreenRecorder/Sources/UI/ZoomTimelineStrip.swift:668`（`for keyframe in model.keyframes`）、`:910`（`volume ?? 0`）；`ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:870`（`addKeyframe`）、`:878`（`moveKeyframe`）。

`EditKeyframe` 泛化后，`model.keyframes` 里可能有 `volume == nil` 的纯变换帧。时间线画布仍遍历全部帧：变换帧被画在音频车道中线、`y = 0` 的位置（看起来就是「音量 0 的关键帧」），并且落在 `nearestKeyframeIndex` 的命中范围内：拖动它会把 `volume` 写成鼠标 y 对应的值（把变换帧变成音量帧）；⌥ 点击会整帧删除；双击同一时刻加音量帧时 `addKeyframe` 直接 append，`validate` 对 1e-6 内去重只留「先者」，由于 Swift `sorted` 不稳定，可能丢掉新音量帧（用户双击无反应）或丢掉变换帧（静默丢属性）。账本 Task 2 的 `volume ?? 0` 编译适配原本就写着「批次 B UI 接线时处理」，Task 16 没有处理到。

为什么重要：用户一旦用新 ◇ 按钮打了变换关键帧，音频车道就会出现一堆误导性的「音量帧」，任何音频车道操作都可能污染/删除变换关键帧——新功能与既有功能的直接冲突。

修：音频车道的绘制、命中、`moveKeyframe`、`removeKeyframe` 一律过滤 `value(of: .volume) != nil` 的帧（索引映射到原数组）；`addKeyframe` 改为「同刻已有帧则并入 volume，不存在才新建」（复用 `upsertingKeyframe` 语义）。补测试：纯变换帧不画/不可命中；同刻 add volume 后 volume 与 scale 同帧共存。

#### I3. 无音轨（纯视频）的录屏上使用定格/倒放（或既有的变速）会让导出直接失败
`ScreenRecorder/Sources/Core/OfflineZoomRenderer.swift:246`（`AVAudioFile(forReading:)`）、`:1220-1221`（`needsPitchPreservedAudio` 无条件走该渲染器）、`:1298-1308`（锚点 switch）。

任一 clip 含 frozen/reversed 时 `needsPitchPreservedAudio = true`，随后无条件 `try await renderPitchPreservedAudio(...)`；该函数第一步 `AVAudioFile(forReading: sourceURL)`。录制配置允许 `captureSystemAudio=false` 且麦克风关闭（`SCStreamRecorder.swift:242-250`，混音失败也会「仅视频轨」），此时源 mp4 没有音轨。实测（生成 1s 纯视频 mp4）：`AVAudioFile(forReading:)` 抛 `com.apple.coreaudio.avfaudio 1685348671`，导出以该原始错误失败。同一路径还叠加一个次级问题：若将来把音频路径跳过，全片都是合成帧时 `firstKeptSample` 全空、`stretchAudioAppender` 也为 nil，会先命中 `default: throw noRenderableSamples`，而「锚点纳入计划首帧」的 `min` 在 switch 之后才执行。

为什么重要：本批新增的「倒放/定格」按钮在纯视频录屏上 100% 导出失败；变速此前就有同病，但本批让两个新按钮也踩上。规格 B5 只要求倒放静音，并没有要求「源必须有音轨」。

修：在 `render` 里先判 `audioTracks.isEmpty`：无音轨时完全跳过 `needsPitchPreservedAudio` 分支（不建 audio input），并把合成帧计划首帧/视频首样本纳入锚点计算（把 plan-first 的 `min` 移到 switch 之前，或在 `(nil,nil)` 且 `synthPlan` 非空时用 `.zero`）。补测试：纯视频夹具 + 全倒放/前导定格导出成功且时长正确。

#### I4. 合成窗播放路径（穿越进入 / `entrySuppressed` / 窗尾恢复闸）只有纯谓词测试，没有一条 ticker/观察器接线测试
`ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:1848-1975`（`playbackTick`）；测试见 `ScreenRecorderTests/InspectorPanelModelTests.swift:923-955`（只组合 `PlayheadTick.update` 与 `nextSynthEntry`），`playbackTick()` 全仓只在 637 行被调用一次（原生暂停测试）。

账本 Task 15 复审已明确记录：「去掉 `entrySuppressed` 接线、三条测试仍绿」；Task 18 把「端到端 ticker 测试（真实 AVPlayer + ticker 风格，钉住 `entrySuppressed`/窗尾恢复闸的接线）」列为**必做**，但 HEAD 是 Task 17，该项尚未落地。`testSeekInsideSynthWindow...`/`testSeekFromSynthWindow...` 覆盖了 seek 分支，但不覆盖连续播放穿越窗口、恢复闸解除、相邻合成窗切换这些最容易回归的接线。

为什么重要：这是本批最复杂、经过 2 轮返工的运行时路径；它现在的「全绿」只证明纯函数正确，不证明模型把谓词接对了。任何后续重构（尤其 30Hz ticker）都可能静默破坏播放。

修：加一条模型级测试——真实 AVPlayer + 手动/定时调 `playbackTick()`，构造前导/中段定格与倒放文档，断言播放头在窗首进入、推进、窗尾退出并恢复、源未追上时闸保持、邻接合成窗直接切换；再做一次变异（删掉 `entrySuppressed` 赋值）确认变红。

#### I5. 录制配音时听不到配乐：规格 B8 的「录制时原声+配乐照常播放」未实现（配乐在预览里从来不播）
`ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:779-830`（录制流程）、`:3440` 附近（配乐只有存/删/音量，无播放）；全仓没有除 `AVPlayer`（源片）以外的音频播放器。

规格 B8 明写「录制时原声+配乐照常播放、输入不监听」。当前预览只播源片原声；背景音乐只在 `export()` 的 `muxAudioTracks` 里混入成片，编辑器内从不播放。用户边听配乐边录旁白这一核心用途无法完成（只能盲录）。

为什么重要：这是规格里对该功能的明确行为承诺；如果实际不做，用户会在录制时得不到节奏参照，产出的配音对齐质量差。

修：至少给配音录制路径加一个 `AVAudioPlayer` 播放配乐（与 playback ticker 同步 start/stop、音量取 `music.volume`、循环）；若本批不做，必须把这条规格偏差向用户明示，并把面板文案从「原声+配乐照常播放」改成实际行为（或在录音面板注明「配乐仅导出时混入」）。

#### I6. 新增 UI 文案全部未进英文表：英文环境下整个新面板/工具栏/配音行显示中文；`_片段` 后缀也未本地化
新增的字面量/`Text` 遍布 `ZoomEditorWindow.swift`、`ZoomInspectorControls.swift`（位置大小/等比缩放/缩放 X/Y/圆角/混合/定格时长/配音/录屏限制说明/工具栏 help 等）；`ScreenRecorder/Resources/en.lproj/Localizable.strings` 本分支零改动，`NSLocalizedString("_片段")` 在两张表里都不存在（既有 `_剪辑` 也没有，账本 Task 10c 已记录后者）。

为什么重要：项目此前已交付中英双语（上架适配批次），本批一次性新增一整块编辑器 UI，英文用户会看到中英混排或纯中文；这是可见的产品回退。

修：把新增中文键补进 `en.lproj/Localizable.strings`（含 `_片段`/`_剪辑`），或明确把本批标记为「中文先行、翻译随下批」并在发布说明中告知。若采用后者，至少把英文缺失视为已知项写进 release notes。

#### I7. 播放中缓冲（`.waitingToPlayAtSpecifiedRate`）会被观察器当成暂停，导致播放按钮闪烁、ticker 被停掉又重挂
`ScreenRecorder/Sources/UI/ZoomEditorWindow.swift:2194-2245`（`mountTimeObserver`：`self.isPlaying = status == .playing`）与 `:1848-1857`（ticker 首行 `guard isPlaying else { stopPlaybackTicker(); ... }`）。

观察器每 0.25s 把 `isPlaying` 置为 `status == .playing`；缓冲期 status 是 `.waitingToPlayAtSpecifiedRate`，于是 `isPlaying=false`，33ms 后的 ticker 拍到后停表并 `resetSynthPlaybackState()`。本地文件缓冲窗口很小，通常不可见；但外接慢盘/网络卷或系统卡顿时会出现「播放按钮闪回、播放头短暂停住」，且刚退出合成窗时若发生一次缓冲，恢复闸会被 `resetSynthPlaybackState` 清掉（与 I4 的恢复闸耦合）。

修：观察器把 `.waitingToPlayAtSpecifiedRate` 也视为「播放中」（`status != .paused`），或仅在 `.paused` 时把 `isPlaying` 置 false；与 Task 16 的 `PreviewPlaybackRate` 判据（`timeControlStatus == .playing || rate > 0`）统一。

### Minor (Nice to Have)

- **M1 面板级 ↺ 不摘变换关键帧，且静态 identity 时被禁用**：`ZoomEditorWindow.swift:2721-2744` 的 `sectionHeaderRow` 用 `model.transform.isIdentity` 判可点，`model.resetTransform()`（`:963`）只把静态 transform 置 identity，不摘 keyframes。用户只用 ◇ 打过缩放/旋转帧时静态值仍是 identity → 按钮置灰且无法清掉全部变换帧（只能逐行 ↺）。修：面板重置改成「静态回 identity + 摘除全部变换属性关键帧」，可点条件用 `!isIdentity || 含变换帧`。
- **M2 `seek(to:)` 不清合成窗退出闸**：`ZoomEditorWindow.swift:606-630` 只在 `synthWindow != nil` 时 `resetSynthPlaybackState()`；`synthExitResumePlayhead` 持有期间（窗尾恢复闸）用户 seek 会被 ticker 钳回 `window.end`。账本 Task 15 已记录，一行修：进 `seek` 就清 `synthExitResumePlayhead/Source`（或在 pending seek 时清）。
- **M3 ⇧⌘T 仍可命中与定格/倒放相邻的接缝**：`ZoomEditorWindow.swift:903-914` 的 `nearestSeam` 未过滤 `EditDocument.isSeamAdjacentToSynthesized`；UI 接缝把手已过滤（Task 16），但键盘循环路径会把转场写到会被 `validate` 静默剔除的 seam 上，返回的 kind 与实际文档不一致。修：`nearestSeam` 跳过合成邻接 seam。
- **M4 缩放 > 300% 时六向对齐贴不到边**：`ZoomEditorWindow.swift:981-996` 的 margin 在 scale 4 时为 ±1.5，但 offset 被 `EditDocument.swift:98`/keyframe clamp 钳在 ±1。账本 Task 13a 已记录「13b 滑杆上限 400% 时注意」，13b 未处理。修：offset 合法区间扩到 ±2（UI 数值域同步）或在 help/文档注明「>300% 时对齐受限」。
- **M5 合成帧不叠加 zoom 段（且账本「segments 恒 []」的前提不成立）**：`OfflineZoomRenderer.swift:1164-1207` 的 `flushSynthFrames` 只做 effectiveTransform/blend/adjust，不查 `timeline`；但编辑器文档同时携带 `zoomSegments`（自动缩放）与 clips，导出也把 `document.zoomSegments` 传进 `render`，所以「定格/倒放段落在缩放段内」时该段导出不缩放、相邻普通段缩放。修：合成帧路径复用 reader 帧的 zoom 查表；补一条像素测试。
- **M6 时间线缩放块未镜像倒放段，`mappedZoomSegments` 仍是正向公式且无人使用**：`EditDocument.mappedZoomSegments()`（`:1104`）对 reversed 段用正向 `(a-sourceStart)/speed`，规格 B5 明写「时间线铺排同步」；同时 `ZoomEditorWindow.swift:1467` 的 `mappedZoomSegments` 在 UI 无读取点，画布用 `displayedRange` 直接拿源坐标（源≠成品时有既有错位）。本批修 filmstrip/波形但未修缩放块。至少把该函数改成镜像或删除，避免下批误用。
- **M7 合成段「悬停注明」缺失**：规格 B5 要求倒放段悬停注明「倒放」，时间线画布是手绘 NSView，无 tooltip；现在只有块内 caption。可接受（caption 已可辨识），但规格逐字未达成。
- **M8 配音音量滑杆逐 tick 压撤销栈/存草稿**：`voiceoverRow` 的 Slider 未用 `beginCoalescedEdit`（与配乐滑杆一致，属既有模式）；一次拖动会产生几十条撤销记录。建议把音轨滑杆也接入 Task 13a 的合并期。
- **M9 快速双击「录制配音」可能弹出假失败提示**：`startVoiceoverRecording`（`:779`）在权限 await 前后有重验，但两个并发 Task 都通过后，第二个 `VoiceoverRecorder.start` 抛 `alreadyRecording`，会把 `voiceoverStartFailure` 置成「配音录制启动失败：配音已在录制中」并显示在正在录制的面板上。修：catch 到 `alreadyRecording` 时静默返回。
- **M10 `EditVoiceover` 解码不钳 volume；未知 `blendMode` rawValue 会让整稿回退 `.empty`**：前者手改草稿才会超范围（模型写入口钳 0…1）；后者与 `EditTransition.Kind` 同口径（账本记录），但后果是 `loadDraft` 落到 `.empty` → 下一次编辑覆盖草稿。建议 decode 时两者都做宽容处理（未知模式回 `.normal`，volume 钳制）。
- **M11 播放/渲染注释与死状态**：`appliedPreviewRate` 写入后无读取点（Task 16 记录）；`deinit` 在非调度线程 invalidate Timer；`firstKeptSample` 音频共用却带视频 `isSynthesizedSourceTime` 过滤（当前因 needsPitchPreservedAudio 时 audioOutput 为 nil 而不可达，但耦合无注释）；`nearestFilmstripImage` 每块 O(240) 扫描（可忽略）。
- **M12 时间线接缝线仍画在合成段接缝处（只过滤了把手）**：`ZoomTimelineCanvas.draw` 的 seam 竖线循环未过滤，`seamHandlePositions` 已过滤；视觉上会看到一条不可拖的线。低影响，若与 Ruling II「别画拖不了的东西」精神一致可过滤。
- **M13 快照断言弱（既有）**：`distinctColors > 16` 无法区分「工具栏整排消失」；`try? png.write` 静默吞失败。看图产物可接受，回归强度弱。

## Deferred minor triage

逐条对应 `progress.md` 的 `Task N: minor (deferred)` / `⚠️ 未验证` / `带入 Task 18` 行。判定只针对**本批合并前**。

| 账本条目 | 判定 | 理由 |
|---|---|---|
| Task 1：decoder 默认值与属性默认值无编译期联动；scaleY 下界钳制未测 | 可留 | 现无行为差异；`validated` 已钳上下界，补注释/一条下界测试即可 |
| Task 2：clamp NaN 无守卫；nil 键不落盘未测；测试空行 | 可留 | `EditKeyframe.validate` 已先 `isFinite` 再钳，NaN 进不到 clamp；nil 不落盘是编码期望 |
| Task 5：trimmedClip/insertingClip 防御口径；三新构造点非默认字段携带钉测；trimmedClip 5 字段面；1e-9 vs 0 epsilon | 可留 | 读码确认 `trimmedClip` 已传 `frozenDuration`/`reversed` 全字段；内部调用方均有前置闸；携带面有模型级钉测 |
| Task 7：锚点下调放宽 reader 侧守卫（B 帧乱序） | 可留 | 像素缓冲输出恒呈现序，实际不可达 |
| Task 7：transitionWindows 不钳邻接 clip displayDuration，短普通 clip 窗口可越界进合成段 | 可留 | 需「短普通 clip + 长转场 + 相邻合成段」三重条件；validate 已剔除直接相邻 seam，残余为视觉边缘 |
| Task 7：generator 配置/合成链重复；`try? generator.image` 静默丢帧；fps 不作用合成帧；倒放首帧取段外一帧；测试注释秒数 | 可留 | 维护性/观感；倒放首帧属文档层口径（generator 会钳到末帧） |
| Task 7：合成帧不叠加 zoom 段（账本称「segments 恒 []」） | **可留但前提不成立** | 编辑器文档可同时有 zoomSegments 与 clips（导出也传 segments），该缺陷可达；见 M5，建议下批修并补像素测试 |
| Task 7：相邻合成段前一合成段等尾 flush（进度条观感） | 可留 | PTS 正确 |
| Task 8：全跳过仍重编码；完成日志轨数含跳过者；load(.duration) 错误文案；audioMix=nil 分支未测；loop=false 轨长于成片的 min 路径；日志细节；peak 桶宽耦合；defer 位置上移 | 可留 | 行为等价/日志质量；`testMuxAudioTracksAllTracksUnusableExportsPlain` 已覆盖全跳过主路径（仅「无原声+全跳过」仍缺，实际由 I3 的源无音轨场景覆盖） |
| Task 9：1e-6 容差三处硬编码；hasTransformKeyframe 与 jump 容差口径；rotate90 直读 clipsDocument；normalizedDegrees 注释 | 可留 | 亚微秒级差异不可达；抽取常量下批做 |
| Task 10a：movingSeam 注释未提 s=3.05 左半也被丢 | 可留 | 注释精度；建议与 C2 修复一起改注释 |
| Task 10a：clipAddress 一次性文档取映射；两套接缝归属规则并存 | 可留 | 有测试锁定；抽助手/交叉注释下批做 |
| Task 10b：freeze 双重下标重排无钉测；镜像刀口公式第三份拷贝；freezeAtPlayhead 闭包回传下标；doc comment「三种落位」 | 可留 | 建议补双重重排测试（低成本、能防转场错位前科），但不阻合并 |
| Task 10b：⚠️ speed≠1 片段上定格未验证 | **合并前手验** | 规格可达路径；无自动化可接受，但需 Task 18 手验一次并在账本记录结论 |
| Task 10c：生产 witness 第三重载无钉测 | **已解决** | `OfflineZoomRendererTests.swift:509 testProductionSeamForwardsDestinationURL` 已存在（Task 14 补） |
| Task 10c：测试 3 同义反复措辞 | 可留 | 测试真实转发已由 509 补齐 |
| Task 10c：⚠️ AVAssetWriter 目标已存在时的行为 | 可留 | `conflictFreeURL` 保证不存在；失败路径有测试 |
| Task 11：converter 尾未 flush；seek(0) 先于 start；start≥时长判断位置；volume decode 放宽 | 可留 | macOS 通常走直写；失败时播放头回卷无数据损失 |
| Task 11：⚠️ 真机待验（仅输入引擎、tap 写文件、sandbox replace、设备移除、暂停拖片尾自动停、export 起点） | **合并前必修（手验）** | 配音录制是本批唯一完全未在真机验证的核心路径；至少完成一次录/停/音量/删除/重录/混音导出 |
| Task 12：编辑态草稿不回填；对齐字形外溢；分布钮接 onAlign；组件重复；snap 尺度；minHeight；@escaping | 可留 | 旧面板已被 13b 整体替换；其余为无害/结构问题 |
| Task 12：编辑态宽 16pt、确定钮双击多走一步 | 可留 | 观感；反向点一下即回 |
| Task 13a：旧面板六钮单轴；offset ±1 在 scale>3 饱和；分布钮无测试；isTransformPropertyDefault(.volume) 松散；mtime 钉测 20ms | **可留（但 M4 是真实功能缺口）** | 400% 缩放下贴边失败，建议下批扩 offset 范围或注明 |
| Task 13a：⚠️ addKeyframe 不拦 NaN | 可留 | 鼠标 y 路径产生不了 NaN；validate 会丢帧 |
| Task 13b：位置行打帧/重置合并；快照弱；blendRow help 两处；中文字面量/i18n；行号 | **i18n 见 I6，其余可留** | UI 语义可接受；翻译问题需单列 |
| Task 14：快照弱；try? png；未录制麦克风染绿；⋮ 菜单失去按需禁用 | 可留 | 均为外观/回归强度 |
| Task 15：0.05 吸附阈值；deinit 线程；观察器硬置 isPlaying；playerHostView 类型名字符串 | 可留 | 既有/防御性；观察器问题见 I7（更具体） |
| Task 15：⚠️ out-of-scope（双轴同命中取后者；源重叠误触；真实 AVPlayer+150/200ms 睡眠；暂停态窗左边界显示相邻帧） | 可留 | 现模型不可产/既有口径；睡眠测试有轻微 flake 风险 |
| Task 15：**带入 Task 18（必做）端到端 ticker 接线测试** | **合并前必修** | 见 I4；这是复审自己确认的「删掉接线仍全绿」缺口 |
| Task 15：**带入 Task 18（考虑）seek 不清 exit gate** | **合并前修（一行）** | 见 M2 |
| Task 15：out-of-scope（<0.5s 原生拖动；>0.5s 停顿抑制穿越；合成窗内原生拖动；变速段预览） | 可留 | 记录在案；变速预览已由 Task 16 修 |
| Task 16：快照只有 distinctColors；定格面板多一行；nearestFilmstrip 线性扫描 | 可留 | 纯观感/性能可忽略 |
| Task 16：out-of-scope `appliedPreviewRate` 死状态；120ms sleep 测试 | 可留 | 清理项 |
| Task 17：停止按钮未显式染红；currentDocument 未过 clampedVoiceover；remove/setVoiceover 无 isRecording guard；标签/文案重复 | 可留 | 纵深防御；UI 层已封住（录制中整行不渲染），现不可达 |
| Task 8：`defer { stopMusicAccess?() }` 位置；muxAudioTracks 空 tracks 仍重编码 | 可留 | 无行为差异 |

## Declined to judge

1. **复制片段未实现**（Ruling B）：同一素材重复出现需要 validate 放开重叠 + 合成帧二次取帧 + 音频离线渲染扩展，独立立项规模。计划说要做、账本已明示缩减，**需用户确认**后才算关闭。
2. **混合模式不做预览**（Ruling X）：预览是 AppKit 宿主，SwiftUI blendMode 无效；已在行上 help 注明「导出生效」，属已声明的规格偏离。需用户确认接受。
3. **裁剪继续置灰**：用户此前明示回退（d7adba2），不在本批。
4. **倒放接缝的镜像拖拽未实现**（Ruling H）：与倒放相邻的接缝在 UI 已被过滤、模型返回 nil；改用向左/向右裁剪。属已声明的功能缺口。
5. **既有 `sourceVolume` 未接进导出/预览**：`render` 签名没有 sourceVolume，`editDocument.sourceVolume` 恒为默认 1；这是本批之前就存在的缺陷（变速批次同病），不在本计划范围，但「原声音量」滑杆目前对成片无效。建议单独立项，勿静默丢弃。
6. **既有时间线缩放块用源坐标 `displayedRange`**（源≠成品时已错位），以及 `mappedZoomSegments` 无人使用：属既有架构，本批只在 M6 记录反向段未镜像。
7. **音频倒放（源录音反向）留后续**：规格明示。
8. **多 takes 配音 / 多车道**：归 C 批，规格明示。
9. **合成帧的 fps 档未作用（导出 VFR）**：账本 Task 7 已记录，属观感/格式细节。

## Recommendations

1. **合并前必须关闭**：C1、C2（数据正确性/静默损坏）、I1（镜像预览假活）、I2（变换帧污染音量车道）、I3（纯视频源新功能导出失败）、I4（ticker 接线测试）+ 账本两条 Task 18 必做/考虑项；I5（录配音听不到配乐）需用户裁定「做/改文案」，I6（英文缺失）需决定「补译/随下批」。
2. **把「关键帧内容锚定重映射」抽成一个助手**（旧 `sourceTime(t)` → 新 `outputTime(s)`），统一给插入/裁剪/删除/接缝移动使用。这样能从原理上消除 C1/C2 这类「输出时长变了但关键帧按经验 Δ 平移」的错位，也顺带简化 `movingSeam` 的复杂度。改完同步修 `testMovingSeamShiftsKeyframes` 与计划文本。
3. **补三条高价值测试**：(a) 波纹删除部分/跨边界覆盖定格段，断言 outputDuration、关键帧位置、内容映射；(b) 纯变换关键帧不进入音频车道绘制/命中，同刻 add volume 合并；(c) 真实 AVPlayer 的 ticker 端到端（I4）。
4. **Task 18 手验清单**（账本已有）：配音真机全链路（权限、录/停、波形、替换、设备移除、暂停拖片尾自动停、仅配音/配乐+配音四种混音态）、speed≠1 上的定格、导出片段、草稿关窗重开全字段、镜像/倒放在 400% 非等比下的预览-导出一致性。
5. **发布说明**里明示已裁定的范围项：复制片段未做、混合预览不做、配音不随波纹平移、纯视频源需修（若 I3 未修）。

## Evidence / 验证记录

- 编译 `EditDocument.swift + ZoomSegment.swift + ZoomTransforms.swift` 独立程序复现：内接缝左移/回拖的关键帧漂移（@7→5→4）、部分覆盖定格段的波纹删除（7s→4s、关键帧越界）、gap 恢复时内容位移与关键帧不动（应动）——均与上文一致。
- 生成 1s 纯视频 mp4 后调用 `AVAudioFile(forReading:)`：抛 `com.apple.coreaudio.avfaudio` 错误码 1685348671，佐证 I3。
- 用真实 `AVPlayer` 观察 30Hz 采样：到达片尾前存在一拍 `currentTime == duration && status == .playing`，故「片尾定格不播」的担忧不成立，未列为 Issue。
- 未重跑全量测试（控制者已提供 769/0 证据）；本评审为只读，未改动工作树/索引/HEAD。

## Assessment

**Ready to merge?** With fixes

**Reasoning:** 架构方向与大部分实现质量是好的（模型字段携带、草稿兼容、渲染帧计划、播放时钟重构都过关），但存在两条会静默破坏用户编辑的数据正确性缺陷（波纹删除部分覆盖定格段、接缝拖拽的关键帧漂移），加上镜像无预览、变换关键帧污染音量车道、纯视频源导出失败、以及本批风险最高的播放接线缺少端到端测试——这些必须在合并前处理或由用户明确接受。修完 C1/C2 + I1–I4（及 I5/I6 的裁定）后，本批可以合入。

