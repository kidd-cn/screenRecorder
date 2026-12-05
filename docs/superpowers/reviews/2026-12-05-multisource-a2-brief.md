# Phase A-2：导出多源渲染

前置：A-1 已交付多源模型（媒体池 / `EditClip.sourceID` / 拼接操作 / `compositionPlacements`）。本段让**导出**真正从多个来源渲染拼接结果。不做 UI、不做预览（Phase B）。

## 设计修正（控制者裁定，记录在案）

设计文档决策 1 曾写「预览与导出都读 AVMutableComposition」。A-2 改为**导出用逐片段 reader**（per-clip readers），理由：

1. 既有导出管线（转场跨缝取帧、定格/倒放合成帧计划、音轨静音窗、离线变调音频）全部建立在「按片段访问源」之上；合成时间线表达不了定格/倒放（需占位 hack）；
2. 预览侧（Phase B）可以继续用合成 + AVPlayer（预览本来就是近似），与导出「同形」的保证仍由「导出为准 + 效果链同函数」维持；
3. 逐片段 reader 内存有界（按输出顺序逐片段推进），无需帧排序缓冲。

## 要交付

### 1. 来源解析
```swift
/// sourceID → 可读 URL（nil 键 = 主源）。由模型侧解析书签后传入渲染。
struct EditSourceResolution {
    let mainURL: URL
    let poolURLs: [String: URL]   // sourceID → URL
    func url(for sourceID: String?) -> URL?   // nil → mainURL；池 id 缺失 → nil
}
```
- 模型侧（`ZoomEditorModel`）新增 `resolveSourceURLs() -> EditSourceResolution?`（解析 `mediaSources` 的 bookmark，security-scoped 访问由调用方持有到导出结束——沿用配乐 `resolveMusicAccess` 的 start/stop 闭包模式，**多来源时返回一个总的 stop 闭包**）；
- 池中某来源解析失败 → 该来源的片段在导出时**跳过并记日志**（不整次失败），报告里写明。

### 2. 渲染缝传递
- `OfflineZoomRenderer.render` 加参数 `poolSourceURLs: [String: URL] = [:]`（默认空 → 主源行为逐位不变）；
- `renderZoom` / `ZoomRendering` 缝按既定三件套模式（协议要求 + extension 缺省转发 + 生产覆写）加参数；
- **修掉评审指出的隐患**：`render` 与 `RecordingListViewModel` 内部 re-validate 必须携带 `mediaSources`（或等价地不再对带 sourceID 的片段做悬空丢弃）——否则多源文档的片段会被当悬空丢弃、导出为空。`renderZoom` 同样加 `mediaSources: [EditMediaSource] = []` 透传给 re-validate。

### 3. 渲染循环改造（核心）
- 按 `compositionPlacements(document)` 的顺序**逐片段**推进：为该片段打开其来源的 `AVAssetReader`（同一来源复用 reader 池——同源连续片段不重开）；读取范围 = `[sourceStart, sourceEnd)`；
- 帧的输出 PTS = `placement.outputStart + (源时间 − sourceStart) / speed`；效果链（effectiveTransform/blend/adjust/zoom 段/转场）与现有逐帧逻辑**同一套函数**，时间键一律用输出 PTS（成品时间）；
- 定格/倒放片段：沿用既有合成帧计划（`synthesizedFramePlan` + generator），但 generator 必须取**该片段来源**的 asset——把现有的单 asset generator 改为按 sourceID 缓存的 generator 字典；
- 转场：`crossfadeOtherSourceTime` 取对侧帧时按对侧片段来源的 generator（跨源接缝同样支持）；黑场不变；
- 不再需要的旧路径（单 reader 顺序读 + `outputTime(forSourceTime:)` 跳删）在改造完成后**删除**，不留双路径（避免两套语义）；删之前确认所有既有像素/时长钉测在新路径下全绿。

### 4. 音轨多源
- reader PCM 路径：按片段逐一读取其来源音轨，掺入输出时间轴（速度换算同视频）；
- 变调不变声离线路径（`renderPitchPreservedAudio`）：改为逐片段按来源打开 `AVAudioFile`（现为单文件）——同源连续片段复用文件句柄；
- 静音窗口（定格/倒放）、原声增益、淡入淡出、黑场增益语义不变；
- `sourceVolume` 全局口径不变（设计决定 2）。

### 5. 导出片段（`renderClip`）多源兼容
单片段子文档导出时，若该片段来自池来源，`renderClip` 需能解析其 URL——本段最小实现：`renderClip` 加 `poolSourceURLs` 参数（默认空），`exportSelectedClip()` 传入解析结果；源解析失败 → 不启动并记日志。

## 测试

1. **双源拼接导出端到端**：两段不同亮度夹具（如左亮右暗）各 1s → 文档 `appendingClip` 拼接 → 导出 → 断言输出时长 2s、帧 0.5s 处为源 A 内容、1.5s 处为源 B 内容（像素探针）；
2. **跨源接缝转场**：黑场/溶解各一条（像素探针验证窗口内行为）；
3. **池来源上的定格/倒放**：导出成功且像素正确（证明 generator 按来源取帧）；
4. **同源连续片段复用 reader**：无正确性断言，报告说明内存/句柄策略；
5. **来源解析失败**：池 URL 缺失的片段被跳过、其余正常导出、时长 = 剩余片段之和；
6. **主源回归**：`poolSourceURLs` 为空 + 单源文档 → 与改造前逐位一致（既有像素/时长钉测全绿即是证明）；
7. `renderZoom` / 缝透传钉测（假件断言参数到达）。

变异验证：生成器不按来源取 asset（恒用主源）→ 跨源像素断言红。

## 约束

- 分支 `feat/multisource-phase-a`（继续）；基线以 A-1 修复后为准（报告注明）；构建成功、零新增警告、全量无回归。
- 只动 `OfflineZoomRenderer.swift`、`RecordingListViewModel.swift`、`ZoomEditorWindow.swift`、`EditDocument.swift`（若需）与测试文件。
- 既有钉测不改期望值；若新路径导致既有像素测试变红 → 先判断是新路径语义错误还是既有测试依赖旧实现细节：语义错误 → 修实现；仅依赖实现细节 → **停下来报告**。
- 中文注释/提交信息；先提交再写报告到 `docs/superpowers/reviews/2026-12-05-multisource-a2-report.md`。
- 报告列「待真机验证」：多源导出观感（音画同步、接缝处）、长拼接的内存占用。

## 回报（15 行内）

Status / 交付各条一行状态 / 提交 SHA / 一行测试总结（含变异结果）/ 顾虑 / 报告路径。