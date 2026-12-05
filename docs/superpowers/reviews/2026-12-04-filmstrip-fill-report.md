# filmstrip 缩略图铺满整个片段块（letterbox → aspect-fill）落地报告

- **日期**：2026-12-05（任务编号沿用 2026-12-04-filmstrip-fill）
- **提交**：`0917b08`
- **需求**：用户原话「缩略图要铺满整个格子」——filmstrip 槽位帧从 letterbox（整帧放入、
  上下留空，`4c571f3` 裁定）改为 **aspect-fill**（等比放大恰好覆盖槽位矩形、溢出裁掉、
  双轴居中）。**用户新裁定取代旧 letterbox 裁定。**

## 改动（`ZoomTimelineStrip.swift` 单文件为生产侧）

1. **槽位绘制调用点**（draw 里 `strip.images[sourceTime]` 消费处）：`drawAspectFit` →
   `drawAspectFill`——经 `aspectScaledRect(.fill)`（scale = max 双轴覆盖、双轴居中），
   溢出由 `drawScaledImage` 既有 clip 兜底裁掉。fill 数学缝本就存在（定格叠帧在用），
   本次零新算法。
2. **纯函数缝保留双语义**：`AspectScaleMode`（.fill/.fit）+ `aspectScaledRect` +
   `aspectFillRect`/`aspectFitRect` 两便捷入口不动；`.fit`（letterbox）自此**无生产
   调用点**，保留作缝的语义参考与回切护栏，绘制薄壳 `drawAspectFit`（死代码）移除。
   注释全部按新裁定改写（含旧裁定标记「2026-12-05 用户推翻」）。
3. **其余 letterbox 调用点**：grep 核实——无（letterbox 唯一生产调用点就是 filmstrip
   槽位帧）；定格块叠帧（caption/暗罩）本来就是 fill，不受影响。

## 测试与证据（TDD）

- **纯函数钉测**（`AspectFillCenteringTests` 3 → 5 条）：既有 3 条（横屏铺满带高 /
  竖拍钳槽宽溢出裁切 / 零维退化）之外，按任务要求新增 2 条：
  `testVeryTallImageFillsSlotWidth`（超高帧 1080×2400，高>宽×2 → 绘制矩形宽 = 槽宽
  97、水平零留空、高溢出居中裁切）、`testExtremelyNarrowImageFillsSlotWidth`（极窄帧
  45×320（7:50）→ 同理铺满）。
- **letterbox 既有钉测**（`AspectFitLetterboxTests` 3 条）：测试体纯函数直测、语义仍
  真实，**保留不删**；类注释更新为「缝保留语义、已无生产调用点」并在报告写明：filmstrip
  入口期望由 letterbox 改为 fill 是用户的新裁定（非回归）。
- **快照**（`EditorSnapshotTests`）：`testFilmstripLetterboxSnapshot` →
  `testFilmstripFillSnapshot`（复用同一时间线画布夹具 1000×156、12s 色带抽帧），像素
  断言翻转为「探针列（第 10 槽位中心）内容段 = 带全行 [40, 280] 满铺、裁切居中于带
  中点 160」；导出 `docs/superpowers/reviews/2026-12-04-filmstrip-fill.png`（经
  xcresulttool 附件通道取出——沙盒测试宿主对项目目录与容器外 tmp 均不可写，
  `try?` 静默吞写失败，controller 取图请走同一通道或从本仓库路径取）。
- **RED → GREEN → 变异**：
  1. 快照新期望先行（调用点仍 letterbox）：探针内容段 136…183（47px letterbox 帧），
     3 断言红（顶留空/底留空/段高 47 < 200）；
  2. 槽位切 `drawAspectFill`：GREEN，探针内容段 **40…279** = 带全行；
  3. 变异 `drawAspectFill` 内 `.fill` → `.fit`（改回 letterbox）：快照 3 断言红
     （136 > 42 / 183 < 278 / 47 < 200）→ 还原绿。钉测对裁定回切敏感，护栏有效。
- **全量**：`xcodebuild test -scheme Hummingbird`（macOS destination）**832/832 绿、
  0 失败**（执行 1 次；= 上一报告 830 + 新增 2 条 fill 钉测；控制者基线口径 823 与
  仓库记录 830 的差异非本轮引入，本轮净增 +2）。基线警告清单外**零新增警告**
  （全量日志 grep `warning:` 逐一核对，改动的三个文件无任何警告；现存基线：appintents
  工具噪音、AdjustModelTests 主线程告警、测试靶 XCTest 14.0 链接告警——均先在）。

## 快照验收

`docs/superpowers/reviews/2026-12-04-filmstrip-fill.png`：槽位帧满铺视频带全高、上下
无留空（对照旧 `2026-12-05-filmstrip-letterbox.png` 保留在库，可并排核验留空消失；
更早的 `2026-12-05-filmstrip-center.png` 为首次 fill 时期产物，语义与本次一致）。

## 待真机验证

1. **铺满后高帧裁切观感**：竖拍素材（9:16 及更高）在横槽内 fill 后仅显示源帧中部竖条
   （水平内容大幅裁掉）——数学上必然，观感是否可接受需用户确认；
2. **槽位宽度极窄时的裁切表现**：缩放很小/长片段时槽宽趋近下限 2pt，fill 后帧内容
   仅为源帧中央极窄竖条，相邻槽位拼成「马赛克条带」——与剪映同 zoom 下的表现是否
   一致需真机/实机对照。

## 遗记

- `.fit`（letterbox）纯函数缝保留（3 条钉测在库）：若用户观感后想回切或做混合语义
  （如「fill 为主、极窄槽降级 letterbox」），一行调用点 + 现成钉测即可。
- 快照 PNG 的落盘通道受沙盒宿主限制（详见上），后续快照任务如需直接落 `docs/`，
  建议统一走 xcresulttool 附件导出。
