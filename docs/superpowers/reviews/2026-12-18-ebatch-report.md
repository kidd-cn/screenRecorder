# E 批·快赢收尾 实施报告（2026-12-18）

**计划**: `docs/superpowers/plans/2026-12-17-ebatch-quick-polish.md`
**路线图**: `docs/superpowers/specs/2026-12-17-roadmap-design.md`（P0 批）
**范围**: 105a6e0..271254b（master，线性历史，7 个提交）
**验证**: 904 测试、0 失败（每个任务实施者跑 + 控制者最终独立复跑；Task 5/6 双跑防 flake）

## 交付（六项全部落地）

1. **删除重复置灰条目「分割删除」**（ce25500）——⌘B 已提供，条目误导；
2. **左栏转场页签浏览面板**（0b5e388）——无/黑场/溶解三按钮 + 时长 Stepper 0.2…2.0，
   作用播放头所在接缝（与 ⇧⌘T 同语义）；新增 `setTransitionKind(at:_:)` 模型缝；
   无接缝时按钮置灰 + 说明；双语补齐（含顺带补齐既有「黑场/溶解」漏网键）；
3. **定格窗内缩放块铺块**（0ae90ed）——`zoomBlockRanges` 认领定格输出窗，与画面
   实际缩放形态一致（格线批评审遗留 Minor）；纯定格无 zoom 段不产出；
4. **播放器画质下拉**（0fd80db）——原画/流畅；brief 指定的
   `preferredForwardVideoFrameDuration` 为 iOS 专属不存在于 macOS，按解码减负
   语义替代 `preferredMaximumResolution`（流畅 = 1080p 解码上限）；三处应用点
  （首建/重建/单源装载），跨重建钉测；
5. **合成窗内与暂停态原生拖动生效**（946ff39）——单源：窗内漂移检测（阈值 0.25s）
   → `outputTime(forSourceTime:)` 映射成 seek（进/出窗语义复用既有 seek）；
   合成路径：0.25s 观察器暂停支同步播放头（不翻 isPlaying）；
   附带生产改动：入窗 seek 改走 pendingSeek 闸（防相邻窗切换锚点跳变触发漂移误判）；
6. **倒放段音频反转出声**（8515240）——新增 `ReversedAudioGenerator`（AVAssetReader
   读 PCM → **按帧反转**保声道配对 → AVAudioFile 写 CAF；缓存键 = 版本段+路径+size
   +mtime+区间）；预览合成与导出（`renderPitchPreservedAudio`）双路径消费；
   **有意行为变更**：`mutedOutputWindows` 收窄为仅定格（倒放出声）；附带修复既有
   音频落位错位 bug（track.timeRange 不含尾部空区间 → 自维护 audioCursor 游标，
   5 个插入点统一）；
7. 收尾清理（271254b）——死本地化键删除。

## 评审记录

- 6 个任务级评审全部 Approved（每任务一个独立评审代理，逐项裁定偏离与 Minor）；
- 最终整批评审（最强模型）：**可合并，零必须修复项**——任务间相互作用无冲突、
  5 条 parked Minor 全部可留记账、计划 Review Focus 五项全钉住、行为变更仅计划内
  一处、回归面干净（既有测试修改恰为 Step 0 盘点 4 处）。

## Parked Minor（记账，不阻塞）

1. transitionKindButton 的 `seam!` 强解包（disabled 态安全；建议后续 guard let）；
2. zoom 段重叠时定格窗重复块（validate 现禁重叠，场景不可达；防重闸测留后续）；
3. 画质 didSet 首建前 no-op（由首建支兜底，钉测覆盖）；
4. Task 5 测试内 200ms 固定 sleep「落定余量」+ 同步阈值/容差同值 0.05 无互指注释
   （根治需合成路径 pending 观测缝）；
5. ReversedAudioGenerator 全量驻留内存两份（长倒放段内存尖峰；与既有
   renderPitchPreservedAudio 整轨驻留画像一致，后续可分块）。

## 真机验收清单（本批相关）

1. 转场面板：选中接缝切换无/黑场/溶解、时长步进、单片段文档按钮置灰；
2. 画质下拉切换后预览流畅度（1080p 档在 4K 录屏素材上应更省电）；
3. 定格窗内的缩放块显示与画面缩放一致；
4. 定格/倒放静帧期拖播放器进度条：落点生效（单源走映射、多源暂停态同步）；
5. 倒放段预览与导出**有声音**（反转音），定格段仍静音；变速倒放段音画同步；
6. 含倒放段的文档波形行不再画倒放窗静音平线（跟随新语义）。
