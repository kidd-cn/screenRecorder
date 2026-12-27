import AVFoundation
import CoreGraphics
import XCTest

@testable import Hummingbird

/// 多源拼接 · Phase B-1 钉测（2026-12-05）：辅助片段生成（定格/倒放）、合成时序、
/// 模型分流（单源零变化 / 多源合成播放器）、重建防抖、失败黑场回退。
final class MultiSourceCompositionTests: XCTestCase {
    // MARK: - 夹具

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultiSourceB1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func metadata(for url: URL) -> RecordingFileMetadata {
        RecordingFileMetadata(
            id: url, url: url, name: url.lastPathComponent,
            sizeBytes: 1, createdAt: nil, duration: nil)
    }

    @MainActor
    private func makeViewModel(directory: URL) -> RecordingListViewModel {
        RecordingListViewModel(
            store: RecordingFileStore(baseDirectory: directory), durationProvider: { _ in 0 })
    }

    /// 单帧灰度影片（video-only，EditorMovieFixture 同款）。
    private func makePlainMovie(at url: URL, seconds: TimeInterval) async throws {
        try await EditorMovieFixture.makeMovie(at: url, seconds: seconds)
    }

    /// 视频 + 静音音轨夹具（合成时序钉测需要「普通片段有音轨 / 合成段静音」）。
    /// `grayLevel` 控制画面灰度（诊断钉测用它区分主源/池源画面内容）。
    private func makeMovieWithAudio(at url: URL, seconds: TimeInterval,
                                    grayLevel: UInt8 = 40) async throws {
        let width = 320
        let height = 180
        let fps = 30
        let sampleRate = 44100.0
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        videoInput.expectsMediaDataInRealTime = true
        XCTAssertTrue(writer.canAdd(videoInput))
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])

        let audioFormat = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        var asbd = audioFormat.streamDescription.pointee
        var descriptionOut: CMFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &descriptionOut),
            noErr)
        let audioDescription = try XCTUnwrap(descriptionOut)
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ])
        audioInput.expectsMediaDataInRealTime = true
        XCTAssertTrue(writer.canAdd(audioInput))
        writer.add(audioInput)

        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let framesPerChunk = 3
        let audioFramesPerChunk = 4410 // 0.1s @44.1kHz
        let chunkCount = Int((seconds * 10).rounded())
        for chunk in 0..<chunkCount {
            for frame in (chunk * framesPerChunk)..<((chunk + 1) * framesPerChunk) {
                while !videoInput.isReadyForMoreMediaData {
                    Thread.sleep(forTimeInterval: 0.002)
                }
                var pixelBuffer: CVPixelBuffer?
                XCTAssertEqual(CVPixelBufferCreate(
                    kCFAllocatorDefault, width, height,
                    kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
                let buffer = try XCTUnwrap(pixelBuffer)
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    memset(base, Int32(grayLevel), CVPixelBufferGetBytesPerRow(buffer) * height)
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                XCTAssertTrue(adaptor.append(
                    buffer,
                    withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
            }
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: audioFormat,
                frameCapacity: AVAudioFrameCount(audioFramesPerChunk)))
            pcm.frameLength = AVAudioFrameCount(audioFramesPerChunk)
            memset(pcm.floatChannelData![0], 0,
                   MemoryLayout<Float>.size * audioFramesPerChunk)
            let pts = CMTime(
                value: CMTimeValue(chunk * audioFramesPerChunk),
                timescale: CMTimeScale(sampleRate))
            let sample = try XCTUnwrap(AudioSampleBridge.makeSampleBuffer(
                pcm: pcm, skipFrames: 0, pts: pts,
                formatDescription: audioDescription))
            while !audioInput.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.002)
            }
            XCTAssertTrue(audioInput.append(sample))
        }
        videoInput.markAsFinished()
        audioInput.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed,
                       "夹具失败：\(String(describing: writer.error))")
    }

    /// 平均亮度（0…1）：渐变/纯色夹具逐帧均匀，1×1 缩放采样即代表帧值。
    private func averageLuma(_ image: CGImage) throws -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue))
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        // BGRA little-endian premultipliedFirst：bytes = [B, G, R, A]
        return (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / (3 * 255)
    }

    // MARK: - 1. 合成时序 / 段数 / 合成段静音

    /// 双源 + 变速 + 定格 + 倒放：合成时长 == outputDuration、视频段数 == placements 数、
    /// 定格段音轨为空（静音窗）、倒放段反转音轨存在（E 批 Task 6 有意变更：此前倒放静音），
    /// 普通片段音轨存在。
    func testBuildPreviewCompositionTimingTracksAndSilentSynthesizedSegments() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 2)
        try await makeMovieWithAudio(at: poolURL, seconds: 2)

        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),                            // 主源 1s
                EditClip(sourceStart: 0, sourceEnd: 1, speed: 0.5,
                         sourceID: "pool-b"),                                      // 2s
                EditClip(sourceStart: 1, sourceEnd: 1, frozenDuration: 0.4),       // 定格 0.4s
                EditClip(sourceStart: 1, sourceEnd: 1.6, reversed: true,
                         sourceID: "pool-b"),                                      // 0.6s
            ],
            zoomSegments: [], mediaSources: [pool])
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: ["pool-b": poolURL])
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution, helpers: store)

        XCTAssertEqual(EditDocument.compositionPlacements(document).count, 4)
        XCTAssertEqual(composition.duration.seconds, document.outputDuration, accuracy: 1e-3,
                       "合成时长 == 成品时长（1 + 2 + 0.4 + 0.6 = 4s）")
        XCTAssertEqual(composition.duration.seconds, 4.0, accuracy: 1e-3)

        let videoTracks = composition.tracks(withMediaType: .video)
        XCTAssertEqual(videoTracks.count, 1)
        let videoSegments = videoTracks[0].segments.filter { !$0.isEmpty }
        XCTAssertEqual(videoSegments.count,
                       EditDocument.compositionPlacements(document).count,
                       "视频轨段数 == placements 数")
        // 含变速段（1–3s 池源 0.5×）的落位对齐：段起点按 placement.outputStart（±1e-3）。
        let targetStarts = videoSegments.map { $0.timeMapping.target.start.seconds }
        for (actual, expected) in zip(targetStarts, [0.0, 1.0, 3.0, 3.4]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-3,
                           "视频段落位对齐（actual=\(actual) expected=\(expected)）")
        }
        XCTAssertEqual(videoSegments.last?.timeMapping.target.end.seconds ?? -1, 4.0,
                       accuracy: 1e-3, "合成轨末 == 成品时长")

        let audioTracks = composition.tracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "普通片段来源含音轨 → 合成音轨存在")
        // 空区间不会出现在 segments 列表里：按**非空音频段覆盖**校验时间轴——
        // 普通片段窗有声，倒放窗（3.4–4.0s）有反转音轨，定格窗（3.0–3.4s）无音频段
        // 覆盖（静音窗语义收窄为仅定格——E 批 Task 6 有意变更）。
        let audioSegments = audioTracks[0].segments.filter { !$0.isEmpty }
        func audioCoverage(_ start: TimeInterval, _ end: TimeInterval) -> TimeInterval {
            audioSegments.reduce(0) { sum, segment in
                let target = segment.timeMapping.target
                let lower = max(target.start.seconds, start)
                let upper = min((target.start + target.duration).seconds, end)
                return sum + max(0, upper - lower)
            }
        }
        XCTAssertGreaterThan(audioCoverage(0, 1), 0.9, "普通片段 1（主源 0–1s）有声")
        XCTAssertGreaterThan(audioCoverage(1, 3), 1.9, "普通片段 2（池源变速 1–3s）有声")
        XCTAssertGreaterThan(audioCoverage(3.4, 4.0), 0.5,
                             "倒放窗 [3.4,4.0) 有反转音轨（有意变更：此前静音占位）")
        XCTAssertEqual(audioCoverage(3.0, 3.4), 0, accuracy: 0.01,
                       "定格窗 [3.0,3.4) 音频缺失（仅定格静音窗）")
    }

    /// 时长漂移回归（2026-12-19 真机警告：合成 239.446667 vs 成品 239.448250，差
    /// 1.583ms > 1e-3 自检阈值）：构建器量化 timescale 过粗（600）时 `CMTime(seconds:)
    /// 截断逐段累计——displayDuration × 600 非整数的段每段丢小数部分一个 tick。
    /// 断言：合成轨时长与 outputDuration 偏差 ≤ 1e-3（与构建器内自检同口径）。
    /// 用例刻意取 ×600 带大分数的时长：1.0015（600.9 tick）与 2/1.0009（1198.92 tick）。
    func testCompositionTrackDurationMatchesOutputDurationForFractionalTickDurations() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)

        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1.0015),                       // 600.9 tick
                EditClip(sourceStart: 0, sourceEnd: 2, speed: 1.0009,
                         sourceID: "pool-b"),                                      // 1198.92 tick
            ],
            zoomSegments: [], mediaSources: [pool])
        XCTAssertEqual(document.clips.count, 2, "前置：两段均过 validate（非重叠来源）")
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: ["pool-b": poolURL])
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution, helpers: store)

        let videoTrack = try XCTUnwrap(composition.tracks(withMediaType: .video).first)
        let trackDuration = videoTrack.timeRange.duration.seconds
        XCTAssertEqual(trackDuration, document.outputDuration, accuracy: 1e-3,
                       "合成轨时长 == 成品时长（600ts 截断漂移不得超自检阈值；" +
                       "actual=\(trackDuration) expected=\(document.outputDuration)）")
        XCTAssertEqual(composition.duration.seconds, document.outputDuration, accuracy: 1e-3,
                       "合成总时长 == 成品时长")
    }

    /// 重建循环病理回归（2026-12-19 真机观察：28s 内 5 次 install）：稳态（无编辑）下
    /// 不得自持重建——「签名漂移 → 重建 → 安装 → 再漂移」若存在，静置期构建计数会增长。
    /// 静置 1.5s（≫300ms 防抖）后断言构建次数仍为 1。
    @MainActor
    func testSteadyStatePerformsExactlyOnePreviewBuild() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        XCTAssertEqual(model.previewBuildCountForTesting, 1, "首次构建恰好一次")

        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(model.previewBuildCountForTesting, 1,
                       "静置期（无任何编辑）不得自持重建——若本断言失败即签名漂移循环实锤")
        model.prepareForClose()
    }

    /// 条带层多源补载回归（2026-12-19 用户报告）：媒体池插入末尾的片段在时间线上
    /// 缩略图空白——filmstrip/waveform 此前只抽主源，池源片段的槽位被主源 clip 认领。
    /// 断言：主源（nil 键）与被引用池源各自的帧网格/波形桶都就位。
    @MainActor
    func testFilmstripAndWaveformLoadForAllReferencedSources() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 2)
        try await makeMovieWithAudio(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        model.loadFilmstrip()
        model.loadWaveform()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if model.filmstrips[nil] != nil, model.filmstrips["pool-b"] != nil,
               !(model.waveforms[nil] ?? []).isEmpty,
               !(model.waveforms["pool-b"] ?? []).isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(model.filmstrips[nil], "nil 键退役：主源按条目 id 装载，不冗余采样")
        XCTAssertNotNil(model.filmstrips[model.mainSourceEntryID], "主源帧网格就位（条目 id 键）")
        XCTAssertNotNil(model.filmstrips["pool-b"],
                        "池源帧网格就位（此前缺失 → 时间线池片段缩略图空白）")
        XCTAssertNotNil(model.waveforms[model.mainSourceEntryID], "主源波形就位（条目 id 键）")
        XCTAssertGreaterThan(model.waveforms["pool-b"]?.count ?? 0, 0,
                             "池源波形就位（此前错用主源同区间振幅）")
        model.prepareForClose()
    }

    /// 主源升格接线钉测（2026-12-19 媒体池平权 Task 2）：模型装载含 nil 引用草稿 →
    /// 自动升格（clips 全非 nil、主源条目插池首位、mainSourceEntryID 赋值）；解析
    /// 身份直供（R1：与 item.url 同文件的条目不走书签安全域闸）；重开（saveDraft 后
    /// 重建模型）走书签 URL 身份识别路径，mainSourceEntryID 一致、直供依旧。
    @MainActor
    func testPromotedMainSourceSurvivesReloadAndResolution() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1)],
            zoomSegments: [], mediaSources: []), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        XCTAssertFalse(model.clips.contains { $0.sourceID == nil }, "升格：片段全非 nil")
        let mainID = try XCTUnwrap(model.mainSourceEntryID, "升格路径赋值主源条目 id")
        XCTAssertEqual(model.mediaSources.first?.id, mainID, "主源条目插池首位")
        let resolution = model.resolveSourceURLs()
        let supplied = resolution?.resolution.url(for: mainID)
        XCTAssertEqual(supplied?.standardizedFileURL, item.url.standardizedFileURL, "R1 身份直供")

        // 重开模拟：落盘升格后文档 → 第二个模型（书签 URL 身份识别路径，无升格）
        try vm.saveDraft(model.clipsDocument, for: item)
        let reopened = ZoomEditorModel(item: item, listViewModel: vm)
        XCTAssertFalse(reopened.clips.contains { $0.sourceID == nil }, "重开：无 nil 引用")
        XCTAssertEqual(reopened.mainSourceEntryID, mainID, "重开：书签 URL 身份识别一致")
        let reopenedResolution = reopened.resolveSourceURLs()
        XCTAssertEqual(reopenedResolution?.resolution.url(for: mainID)?.standardizedFileURL,
                       item.url.standardizedFileURL, "重开：身份直供依旧")
        reopened.prepareForClose()
        model.prepareForClose()
    }

    /// 池删除撤销的卡片信息保活（最终自查发现）：removeMediaSource 不得清除
    /// `mediaSourceInfos[id]`——undo 还原条目后卡片直接有缩略图/时长，不再永久转圈
    ///（loadMediaSourceInfos 仅在 loadMediaInfo 触发，清掉后无补载路径）。
    @MainActor
    func testRemoveMediaSourceKeepsSourceInfoForUndoRestore() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1)],
            zoomSegments: [], mediaSources: []), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        let imported = await model.importVideoSource(from: poolURL)
        let poolID = try XCTUnwrap(imported)
        XCTAssertNotNil(model.mediaSourceInfos[poolID], "前置：导入已填元信息")

        let removed = model.removeMediaSource(id: poolID) // 未引用 → 仅移除条目
        XCTAssertEqual(removed, 0)
        XCTAssertFalse(model.mediaSources.contains { $0.id == poolID }, "条目已移除")
        XCTAssertNotNil(model.mediaSourceInfos[poolID], "移除后元信息保留（撤销即用）")

        model.undo()
        XCTAssertTrue(model.mediaSources.contains { $0.id == poolID }, "撤销还原条目")
        XCTAssertNotNil(model.mediaSourceInfos[poolID], "撤销后卡片信息仍在（不再转圈）")
        model.prepareForClose()
    }

    /// 升格即时落盘（deferred 清理 #2）：init 升格后**未经任何编辑**草稿即已持久——
    /// 崩溃重开不重升格（条目 id 稳定）。
    @MainActor
    func testPromotionPersistsImmediatelyAfterInit() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1)],
            zoomSegments: [], mediaSources: []), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        let mainID = try XCTUnwrap(model.mainSourceEntryID)
        // 未做任何编辑：草稿已含升格结果（无 nil 引用 + 主源条目在池首位）
        let persisted = vm.loadDraft(for: item, sourceDuration: 1)
        XCTAssertFalse(persisted.clips.contains { $0.sourceID == nil },
                       "升格结果已即时落盘（崩溃重开不重升格）")
        XCTAssertEqual(persisted.mediaSources.first?.id, mainID, "主源条目随落盘持久")
        model.prepareForClose()
    }

    /// 拖放插入模型 API（2026-12-20 Task 2）：时长就绪 → 按落点插（段内分割/缝/末尾）
    /// 统一闸可撤销、落草稿；undo/redo 语义完整。
    @MainActor
    func testInsertSourceAtOutputTimePlacesByDropPoint() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 2)],
            zoomSegments: [], mediaSources: []), for: item)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        await model.loadMediaInfo()
        let imported = await model.importVideoSource(from: poolURL)
        let poolID = try XCTUnwrap(imported)
        let duration = try XCTUnwrap(model.mediaSourceInfos[poolID]?.duration,
                                     "前置：导入已解析时长")

        // 落点在主源片段内部 t=1.0 → 主源分割、池片段插两半之间。
        model.insertSourceAtOutputTime(id: poolID, outputTime: 1.0)
        XCTAssertEqual(model.clips.count, 3)
        XCTAssertEqual(model.clips[1].sourceID, poolID, "池片段插两半之间")
        XCTAssertEqual(model.clips[0].sourceEnd, 1, accuracy: 1e-6, "主源前半刀口")
        XCTAssertEqual(model.clips[2].sourceStart, 1, accuracy: 1e-6, "主源后半刀口")
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 2).clips.count, 3,
                       "涟漪结果已落草稿")

        model.undo()
        XCTAssertEqual(model.clips.count, 1, "撤销还原")
        model.redo()
        XCTAssertEqual(model.clips.count, 3, "重做重放")

        // 落点越界（远超末尾）→ 追加末尾。
        model.insertSourceAtOutputTime(id: poolID, outputTime: 100)
        XCTAssertEqual(model.clips.count, 4)
        XCTAssertEqual(model.clips.last?.sourceID, poolID, "越界落点追加末尾")
        model.prepareForClose()
    }

    /// 池删除确认涟漪流（2026-12-19 媒体池平权 Task 4）：removeMediaSource 涟漪语义
    /// ——被引用来源删除时相关片段一并移除（确认弹窗在 UI 层），统一闸可撤销、落草稿。
    @MainActor
    func testRemoveMediaSourceRipplesReferencedClipsAndUndoes() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1),
                    EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b")],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        let poolID = try XCTUnwrap(model.mediaSources
            .first(where: { $0.id != model.mainSourceEntryID })?.id)
        XCTAssertEqual(model.clipsDocument.clipsReferencing(sourceID: poolID), 1, "前置：池片段在轨")

        let removed = model.removeMediaSource(id: poolID)
        XCTAssertEqual(removed, 1, "返回移除的片段数")
        XCTAssertFalse(model.clips.contains { $0.sourceID == poolID }, "相关片段涟漪移除")
        XCTAssertFalse(model.mediaSources.contains { $0.id == poolID }, "条目随片段移除")
        XCTAssertTrue(model.clips.contains { $0.sourceID == model.mainSourceEntryID },
                      "主源片段不受影响")
        XCTAssertEqual(vm.loadDraft(for: item, sourceDuration: 1).clips.count,
                       model.clips.count, "涟漪结果已落草稿")

        model.undo()
        XCTAssertTrue(model.clips.contains { $0.sourceID == poolID }, "撤销还原片段")
        XCTAssertTrue(model.mediaSources.contains { $0.id == poolID }, "撤销还原条目")
        model.prepareForClose()
    }

    /// 倒放 placement 音轨出声（E 批 Task 6）：倒放窗输出区间存在音轨 insert（此前空区间
    /// 占位），覆盖时长 == 窗时长 ±0.05；定格窗仍空区间占位（静音窗语义收窄为仅定格）。
    func testCompositionReversedPlacementHasAudioTrack() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("倒放音轨夹具源.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 3)
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),                            // 普通 1s
                EditClip(sourceStart: 1, sourceEnd: 2, reversed: true),            // 倒放 1s [1,2)
                EditClip(sourceStart: 2, sourceEnd: 2, frozenDuration: 0.4),       // 定格 [2,2.4)
            ],
            zoomSegments: [])
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: [:])
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution, helpers: store)

        let audioTracks = composition.tracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "普通片段来源含音轨 → 合成音轨存在")
        let audioSegments = audioTracks[0].segments.filter { !$0.isEmpty }
        func audioCoverage(_ start: TimeInterval, _ end: TimeInterval) -> TimeInterval {
            audioSegments.reduce(0) { sum, segment in
                let target = segment.timeMapping.target
                let lower = max(target.start.seconds, start)
                let upper = min((target.start + target.duration).seconds, end)
                return sum + max(0, upper - lower)
            }
        }
        XCTAssertGreaterThan(audioCoverage(0, 1), 0.9, "普通片段窗有声")
        XCTAssertGreaterThan(audioCoverage(1, 2), 0.95,
                             "倒放窗 [1,2) 有反转音轨（此前空区间占位——E 批 Task 6）")
        XCTAssertEqual(audioCoverage(2, 2.4), 0, accuracy: 0.01,
                       "定格窗 [2,2.4) 仍空区间占位（静音窗语义收窄为仅定格）")
    }

    // MARK: - 2. 辅助片段生成（定格 / 逆序 / 缓存）

    /// 静帧请求：文件存在、时长 == duration（30fps 帧数取整）；二次请求命中缓存不重生成。
    func testHelperStoreFrozenSegmentDurationAndCacheHit() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("定格源.mp4")
        try await makePlainMovie(at: sourceURL, seconds: 1)
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let request = HelperSegmentRequest(
            sourceURL: sourceURL, sourceStart: 0.5, sourceEnd: 0.5,
            speed: 1, kind: .frozen, duration: 0.4)
        let first = try await store.segmentURL(for: request)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path), "辅助文件已落盘")
        let duration = try await AVURLAsset(url: first).load(.duration).seconds
        XCTAssertEqual(duration, 0.4, accuracy: 0.05, "静帧时长 == frozenDuration")

        let mtimeBefore = try FileManager.default
            .attributesOfItem(atPath: first.path)[.modificationDate] as? Date
        let second = try await store.segmentURL(for: request)
        let mtimeAfter = try FileManager.default
            .attributesOfItem(atPath: second.path)[.modificationDate] as? Date
        XCTAssertEqual(first, second, "同一请求 → 同一缓存文件")
        XCTAssertEqual(mtimeBefore, mtimeAfter, "缓存命中不重生成（mtime 不变）")
        XCTAssertEqual(store.generatedSegmentCount, 1, "只生成一次")
    }

    /// 逆序请求：首帧 ≈ 源区间末帧（亮），末帧 ≈ 源区间首帧（暗）——像素探针证明重排。
    func testHelperStoreReversedFirstFrameMatchesSourceEnd() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("倒放源.mp4")
        // 4s 灰度递增：源区间 [0,2) 的末帧明显亮于首帧。
        try await ColorRampMovieFixture.makeMovie(at: sourceURL, seconds: 4)
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let request = HelperSegmentRequest(
            sourceURL: sourceURL, sourceStart: 0, sourceEnd: 2,
            speed: 1, kind: .reversed, duration: 2)
        let helperURL = try await store.segmentURL(for: request)

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: helperURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let first = try await generator.image(at: .zero).image
        let last = try await generator.image(
            at: CMTime(seconds: 1.9, preferredTimescale: 600)).image
        let firstLuma = try averageLuma(first)
        let lastLuma = try averageLuma(last)
        XCTAssertGreaterThan(firstLuma, lastLuma + 0.2,
                             "倒放首帧应接近源区间末帧（亮），末帧应接近源区间首帧（暗）")
        XCTAssertGreaterThan(firstLuma, 0.35, "首帧像素探针：源 2s 处灰度")
        XCTAssertLessThan(lastLuma, 0.25, "末帧像素探针：源 0s 处灰度")
    }

    /// 缓存键含来源文件 mtime（评审 round 1 Minor 3）：同路径换文件不复用陈旧辅助片段。
    func testHelperCacheKeyInvalidatesWhenSourceMTimeChanges() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("换文件源.mp4")
        try await makePlainMovie(at: sourceURL, seconds: 1)
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))
        let request = HelperSegmentRequest(
            sourceURL: sourceURL, sourceStart: 0.2, sourceEnd: 0.2,
            speed: 1, kind: .frozen, duration: 0.2)

        let first = try await store.segmentURL(for: request)
        XCTAssertEqual(store.generatedSegmentCount, 1)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)],
            ofItemAtPath: sourceURL.path)
        let second = try await store.segmentURL(for: request)

        XCTAssertNotEqual(first, second, "来源 mtime 变化 → 新缓存键")
        XCTAssertEqual(store.generatedSegmentCount, 2, "陈旧缓存不复用（重新生成）")
    }

    // MARK: - 3. 模型分流（单源零变化 / 多源合成播放器）

    @MainActor
    func testSingleSourceDocumentKeepsLegacyPlayerPath() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("单源.mp4")
        try await makePlainMovie(at: url, seconds: 1)
        let item = metadata(for: url)
        let vm = makeViewModel(directory: directory)
        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        await model.loadMediaInfo()

        XCTAssertFalse(model.isMultiSourceDocument, "单源文档（空池 + 全 nil sourceID）")
        XCTAssertNil(model.previewCompositionPlayer, "单源不构建合成播放器")
        XCTAssertTrue(model.activePlayer === model.player, "预览仍用既有源片播放器")
        model.prepareForClose()
    }

    @MainActor
    func testMultiSourceDocumentBuildsCompositionPlayerAndSeeks() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        XCTAssertTrue(model.isMultiSourceDocument, "媒体池/来源引用 → 多源文档")
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()

        let compositionPlayer = try XCTUnwrap(
            model.previewCompositionPlayer, "多源文档应构建合成播放器")
        XCTAssertGreaterThan(model.previewBuildCountForTesting, 0, "构建计数已推进")
        XCTAssertTrue(model.activePlayer === compositionPlayer, "预览换用合成播放器")
        XCTAssertEqual(compositionPlayer.volume, 1.0, accuracy: 1e-9, "合成播放器音量 = sourceVolume")

        model.seek(to: 0.3)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let current = compositionPlayer.currentTime().seconds
            if current.isFinite, abs(current - 0.3) <= 0.05 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(compositionPlayer.currentTime().seconds, 0.3, accuracy: 0.05,
                       "seek(to:) 直接 seek 合成（播放器时间 == 目标 ±0.05s）")
        XCTAssertEqual(model.playhead, 0.3, accuracy: 0.05)
        model.prepareForClose()
    }

    /// 起播竞态回归（2026-12-19 真机排障）：合成路径起播前有零容差 seek（settlePlayhead
    /// → beginPlayback），play() 必须等 seek 落定回调再调用——在飞时立即 play() 会挂起
    /// 视频解码输出（音频/时钟照走、画面冻结，真机实锤：时间码 0→73s 前进而画面钉在
    /// 第 0 帧；原生传输键不经 seek 直接 play 则画面正常）。断言时序：togglePlay 同步
    /// 返回的此刻播放器必须仍是 .paused（play 未被提前调用）；轮询落定后必须真正开播
    ///（防「永不播」的假修复）。
    @MainActor
    func testBeginPlaybackDefersPlayUntilCompositionSeekSettles() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        let compositionPlayer = try XCTUnwrap(
            model.previewCompositionPlayer, "多源文档应构建合成播放器")

        // 播放头先挪到非零位：起播 seek 是真跳变（贴近真机卡住场景）
        model.seek(to: 0.5)
        let settleDeadline = Date().addingTimeInterval(3)
        while Date() < settleDeadline {
            let current = compositionPlayer.currentTime().seconds
            if current.isFinite, abs(current - 0.5) <= 0.05 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(compositionPlayer.timeControlStatus, .paused, "前置：未起播")

        model.togglePlay()
        // togglePlay 同步返回的此刻：seek 尚在飞（落定回调走 Task hop 主队列，
        // 不可能插进本同步段）——play() 不得已被提前调用。
        XCTAssertEqual(compositionPlayer.timeControlStatus, .paused,
                       "起播 play() 必须等零容差 seek 落定，不得在飞时调用")
        // 落定后必须真正开播（防「延迟成永不播」的假修复）
        let playDeadline = Date().addingTimeInterval(3)
        while Date() < playDeadline {
            if compositionPlayer.timeControlStatus != .paused, compositionPlayer.rate > 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotEqual(compositionPlayer.timeControlStatus, .paused, "seek 落定后应起播")
        XCTAssertGreaterThan(compositionPlayer.rate, 0, "落定后播放速率非零")

        model.togglePlay() // 收尾停播
        model.prepareForClose()
    }

    /// 活动播放器推送回归（2026-12-19 真机排障）：本窗口族 SwiftUI 桥 updateNSView 只走
    /// 一次（手建 NSHostingView 病理，@Published 不触发重评估）——合成播放器装好后
    /// AVPlayerView 仍绑源片播放器：合成在幕后走时间、画面钉在源片 0 秒帧（真机实锤：
    /// 时间码 0→73s 前进而画面不动；原生键播的正是错绑的源片，故「看起来正常」）。
    /// 模型必须在 activePlayer 变化时经 handler 主动推送（镜像 previewOverlayHandler
    /// 推送模式）：安装合成播放器推合成播放器，teardown 降级推回源片播放器。
    @MainActor
    func testActivePlayerChangeHandlerReceivesCompositionAndSourcePlayers() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        var pushed: [AVPlayer] = []
        model.activePlayerHandler = { pushed.append($0) }
        await model.awaitPreviewBuildForTesting()

        let compositionPlayer = try XCTUnwrap(
            model.previewCompositionPlayer, "多源文档应构建合成播放器")
        XCTAssertTrue(pushed.contains(where: { $0 === compositionPlayer }),
                      "安装合成播放器必须向 handler 推送该播放器（视图重绑真源）")

        model.prepareForClose()
        XCTAssertTrue(pushed.contains(where: { $0 === model.player }),
                      "teardown 降级单源必须推回源片播放器")
    }

    /// 评审 round 1 Important 1：首次构建恒失败 → 自动重试一次后 `.failed`；
    /// 未就绪期间播放不启动（不静默死锁）、seek 仍更新模型播放头；重试可恢复。
    @MainActor
    func testFailedPreparationStateRetriesBlocksPlaybackButAllowsSeek() async throws {
        struct InjectedBuildFailure: Error, CustomStringConvertible {
            var description: String { "注入的合成失败" }
        }
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        model.previewCompositionBuilderForTesting = { _, _, _ in
            throw InjectedBuildFailure()
        }
        await model.awaitPreviewBuildForTesting()

        guard case let .failed(reason) = model.previewPreparation else {
            return XCTFail("恒失败构建后应进入 .failed（实际 \(model.previewPreparation)）")
        }
        XCTAssertTrue(reason.contains("注入的合成失败"), "失败原因进入 UI 文案")
        XCTAssertEqual(model.previewBuildAttemptCountForTesting, 2,
                       "失败后自动重试一次（共两次尝试）")
        XCTAssertNil(model.previewCompositionPlayer, "失败态无合成播放器")
        XCTAssertFalse(model.isPlaying, "失败态不得自行启动播放")

        model.seek(to: 0.4)
        XCTAssertEqual(model.playhead, 0.4, accuracy: 1e-9,
                       "未就绪时 seek 仍更新模型播放头（时间线/面板可用）")
        model.togglePlay()
        XCTAssertFalse(model.isPlaying, "未就绪点播放不得进入假播放态（不静默死锁）")

        // 「重试」按钮路径：恢复真实构造器 → 成功换人、按播放头落位。
        model.previewCompositionBuilderForTesting = nil
        model.retryPreviewBuild()
        await model.awaitPreviewBuildForTesting()
        XCTAssertEqual(model.previewPreparation, .ready, "重试成功后状态复位")
        XCTAssertEqual(model.previewBuildAttemptCountForTesting, 3, "两次失败 + 一次成功")
        let compositionPlayer = try XCTUnwrap(model.previewCompositionPlayer)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let current = compositionPlayer.currentTime().seconds
            if current.isFinite, abs(current - 0.4) <= 0.05 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(compositionPlayer.currentTime().seconds, 0.4, accuracy: 0.05,
                       "重试成功后按失败期间保留的播放头落位")
        model.prepareForClose()
    }

    /// 评审 round 1 Important 2：来源资产时长短于 placement.sourceEnd → 视频区间钳制，
    /// 完全越界段黑场占位；后续段落位仍按时间线正确。
    func testBuildClampsOutOfRangeSourceAndKeepsFollowingPlacementsAligned() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolAURL = directory.appendingPathComponent("池A.mp4")
        let poolBURL = directory.appendingPathComponent("池B.mp4")
        try await makePlainMovie(at: mainURL, seconds: 1)
        try await makePlainMovie(at: poolAURL, seconds: 1)
        try await makePlainMovie(at: poolBURL, seconds: 1)

        let poolA = EditMediaSource(id: "pool-a", bookmark: Data(), name: "池A.mp4")
        let poolB = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池B.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 2),                 // 资产仅 1s → 钳制
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-a"),
                EditClip(sourceStart: 5, sourceEnd: 6, sourceID: "pool-b"), // 完全越界 → 黑场
                EditClip(sourceStart: 0, sourceEnd: 0.5, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [poolA, poolB])
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL,
            poolURLs: ["pool-a": poolAURL, "pool-b": poolBURL])
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution, helpers: store)

        XCTAssertEqual(composition.duration.seconds, 4.5, accuracy: 1e-3,
                       "越界段不塌缩时间线（2 + 1 + 1 + 0.5）")
        let videoSegments = try XCTUnwrap(
            composition.tracks(withMediaType: .video).first?.segments.filter { !$0.isEmpty })
        XCTAssertEqual(videoSegments.count, 4, "每段都有视频（越界段黑场占位）")
        let starts = videoSegments.map { $0.timeMapping.target.start.seconds }
        for (actual, expected) in zip(starts, [0.0, 2.0, 3.0, 4.0]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-3,
                           "越界/黑场段后仍按 placement 落位（actual=\(actual)）")
        }
        XCTAssertEqual(videoSegments[0].timeMapping.target.duration.seconds, 2.0,
                       accuracy: 1e-3, "钳制后的 1s 内容拉伸占满 2s 段")
    }

    // MARK: - 4. 重建防抖

    @MainActor
    func testPreviewRebuildDebouncesConsecutiveEdits() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        XCTAssertNotNil(model.previewCompositionPlayer)

        model.previewRebuildDebounceForTesting = 0.05
        model.resetPreviewBuildCountForTesting()
        model.setClipSpeed(at: 0, speed: 1.2)
        model.setClipSpeed(at: 0, speed: 1.5) // 防抖窗内第二次编辑
        await model.awaitPreviewBuildForTesting()

        XCTAssertEqual(model.previewBuildCountForTesting, 1,
                       "连续两次编辑只重建一次（300ms 防抖口径）")
        model.prepareForClose()
    }

    /// 真机黑屏修复 round 2（诊断报告 2026-12-05：AVPlayerView 换 player 实例后视频层
    /// 不重挂 → 音频照响画面黑）：重建必须**复用同一 AVPlayer 实例**、只
    /// `replaceCurrentItem`。实例不变 + item 被替换，两条都要钉。
    @MainActor
    func testPreviewRebuildKeepsSamePlayerInstanceAndReplacesCurrentItem() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()

        let firstPlayer = try XCTUnwrap(model.previewCompositionPlayer, "首次构建创建播放器")
        let firstItem = try XCTUnwrap(firstPlayer.currentItem)

        model.resetPreviewBuildCountForTesting()
        model.setClipSpeed(at: 0, speed: 1.5) // 触发防抖重建
        await model.awaitPreviewBuildForTesting()

        XCTAssertEqual(model.previewBuildCountForTesting, 1, "重建已执行")
        let rebuiltPlayer = try XCTUnwrap(model.previewCompositionPlayer)
        XCTAssertTrue(rebuiltPlayer === firstPlayer,
                      "重建复用同一 AVPlayer 实例（换实例 = AVPlayerView 视频层不跟随 = 黑屏根因）")
        let rebuiltItem = try XCTUnwrap(rebuiltPlayer.currentItem)
        XCTAssertFalse(rebuiltItem === firstItem, "重建替换了 currentItem（合成内容已更新）")
        model.prepareForClose()
    }

    /// 真机黑屏修复 round 2：播放中触发重建 → 同实例替换 item 后**保持播放态**、
    /// 播放头落位且时钟继续推进（installCompositionPlayer 的 wasPlaying 分支）。
    @MainActor
    func testRebuildDuringPlaybackKeepsSameInstancePlayingAndAdvancing() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 4)
        try await makePlainMovie(at: poolURL, seconds: 4)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-b", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 2),
                EditClip(sourceStart: 0, sourceEnd: 2, sourceID: "pool-b"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.05
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-b": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        let player = try XCTUnwrap(model.previewCompositionPlayer)

        model.togglePlay() // 合成路径：beginPlayback → compositionPlayer.play()
        let playDeadline = Date().addingTimeInterval(5)
        while Date() < playDeadline, player.timeControlStatus != .playing {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(player.timeControlStatus, .playing, "起播后合成播放器在播")

        model.setClipSpeed(at: 0, speed: 1.5) // 播放中触发重建
        await model.awaitPreviewBuildForTesting()

        XCTAssertTrue(model.previewCompositionPlayer === player, "播放中重建仍是同一实例")
        XCTAssertTrue(model.isPlaying, "重建后模型保持播放态")
        let resumeDeadline = Date().addingTimeInterval(5)
        while Date() < resumeDeadline, player.timeControlStatus != .playing {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(player.timeControlStatus, .playing,
                       "重建替换 item 后恢复播放（wasPlaying 分支）")
        let playheadAtRebuild = model.playhead
        XCTAssertTrue(playheadAtRebuild >= 0 && playheadAtRebuild <= model.outputDuration,
                      "播放头落在成品轴内（重建按播放头落位）")
        // 时钟继续推进：替换后播放头单调前进（不再等待固定时长，推进性轮询）。
        let advanceDeadline = Date().addingTimeInterval(5)
        var advanced = false
        while Date() < advanceDeadline {
            if model.playhead > playheadAtRebuild + 0.05 { advanced = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(advanced, "重建后播放时钟继续推进（画面与声音连续）")
        model.togglePlay() // 停播收尾
        model.prepareForClose()
    }

    // MARK: - 5. 失败回退（辅助生成抛错 → 黑场占位、可播、不崩）

    @MainActor
    func testHelperFailureFallsBackToBlackAndKeepsPlayablePreview() async throws {
        struct HelperFailure: Error {}
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 1)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        // 池条目仅用于把文档标成多源（片段全走主源；定格段会触发辅助生成）。
        let pool = EditMediaSource(id: "unused", bookmark: Data(), name: "未用.mp4")
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0.5, sourceEnd: 0.5, frozenDuration: 0.4)],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let failingStore = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true),
            producer: { _, _ in throw HelperFailure() })
        let model = ZoomEditorModel(
            item: item, listViewModel: vm, helperStore: failingStore)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(mainURL: mainURL, poolURLs: [:]), {})
        }
        await model.awaitPreviewBuildForTesting()

        let compositionPlayer = try XCTUnwrap(
            model.previewCompositionPlayer, "辅助失败应回退黑场，不阻断预览构建")
        let playerItem = try XCTUnwrap(compositionPlayer.currentItem)
        let duration = try await playerItem.asset.load(.duration).seconds
        XCTAssertEqual(duration, 0.4, accuracy: 0.05,
                       "黑场占位仍占满定格段时长（时间线不塌缩）")

        model.seek(to: 0.2)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let current = compositionPlayer.currentTime().seconds
            if current.isFinite, abs(current - 0.2) <= 0.05 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(compositionPlayer.currentTime().seconds, 0.2, accuracy: 0.05,
                       "黑场占位可正常 seek/播放")
        model.prepareForClose()
    }

    // MARK: - 6. Phase B-2 顺手项

    /// 辅助片段缓存键首段是版本号 `v2`（键结构变更 → 整体失效旧缓存）。
    func testHelperCacheKeyStartsWithVersionSegment() {
        let request = HelperSegmentRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/夹具.mp4"),
            sourceStart: 0, sourceEnd: 1, speed: 1, kind: .frozen, duration: 0.5)
        let key = HelperSegmentStore.cacheKey(for: request)
        XCTAssertEqual(HelperSegmentStore.cacheKeyVersion, "v2")
        XCTAssertEqual(key.split(separator: "|").first.map(String.init), "v2",
                       "键首段 = 版本号（v1 旧缓存不再命中）")
    }

    /// 视频段插入抛错 → 回滚分支清掉「部分插入」的残留，再以黑场占满该段：
    /// 注入方先往合成轨写 1s 再抛错；若回滚缺失，黑场会落在 1s 之后，时长变 2s。
    func testVideoInsertFailureRollsBackPartialInsertBeforeBlackFallback() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 1)
        let document = EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1)], zoomSegments: [])
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: [:])
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        struct InjectedFailure: Error {}
        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution, helpers: store,
            videoInsertFailureHook: { track, _ in
                // 模拟 insertTimeRange 部分成功：先写 1s 再抛错。
                let asset = AVURLAsset(url: mainURL)
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                let sourceTrack = try XCTUnwrap(videoTracks.first)
                let duration = try await asset.load(.duration).seconds
                try track.insertTimeRange(
                    CMTimeRange(
                        start: .zero,
                        duration: CMTime(seconds: duration, preferredTimescale: 600)),
                    of: sourceTrack, at: .zero)
                throw InjectedFailure()
            })

        XCTAssertEqual(composition.duration.seconds, 1.0, accuracy: 0.05,
                       "回滚清残留后黑场占满整段（缺失回滚 → 2s）")
        let segments = try XCTUnwrap(
            composition.tracks(withMediaType: .video).first?.segments.filter { !$0.isEmpty })
        XCTAssertEqual(segments.count, 1, "只留黑场占位一段")
        XCTAssertEqual(segments[0].timeMapping.target.start.seconds, 0, accuracy: 1e-3,
                       "黑场从 0 开始（残留已回滚）")
        XCTAssertEqual(segments[0].timeMapping.target.duration.seconds, 1.0, accuracy: 0.05)
    }

    /// 多源首次构建失败（.failed）后降级单源：即使无播放器/无任务/无访问，清理仍要
    /// 触达并复位 `previewPreparation`（两处 guard 均纳入 `!= .ready` 的钉测）。
    @MainActor
    func testDegradingToSingleSourceResetsFailedPreparationState() async throws {
        struct BuildFailure: Error {}
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 1)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        // 池条目未被引用 → 可移除；它的存在让文档先判为多源。
        let pool = EditMediaSource(id: "pool-x", bookmark: Data(), name: "未用.mp4")
        try vm.saveDraft(EditDocument(
            clips: [EditClip(sourceStart: 0, sourceEnd: 1)],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm,
                                             promotesMainSource: false)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(mainURL: mainURL, poolURLs: [:]), {})
        }
        model.previewCompositionBuilderForTesting = { _, _, _ in throw BuildFailure() }
        await model.awaitPreviewBuildForTesting()

        guard case .failed = model.previewPreparation else {
            XCTFail("首次构建失败（自动重试一次后）应进入 .failed，实际 \(model.previewPreparation)")
            return
        }
        XCTAssertNil(model.previewCompositionPlayer, "失败态无播放器")

        model.removeMediaSource(id: "pool-x") // 降级单源 → schedulePreviewRebuild 清理
        XCTAssertFalse(model.isMultiSourceDocument, "池空且片段无来源 → 单源")
        XCTAssertEqual(model.previewPreparation, .ready,
                       "降级单源后失败状态复位（两处 guard 含 != .ready）")
        model.prepareForClose()
    }

    // MARK: - 诊断（2026-12-05 真机反馈：新插入视频预览无画面只有声音）

    /// 逐层探针诊断（先复现不先修）：完整走 B-2 用户路径——真实 `importVideoSource`
    /// 书签导入 + `insertSourceToTimeline` 插入 + **真实 `resolveSourceURLs()`** 解析 +
    /// `buildPreviewComposition` 构造；打印 placements / 视频轨段 / 音轨 / 合成轨
    /// naturalSize / 模型准备状态；并从合成**插入段中点**与主源中点各采样一帧。
    /// 判定口径：结构全对且插入段帧非黑 → 合成层无辜，问题在播放器/视图层；
    /// 帧近黑/轨空 → 插入或来源解析层。
    @MainActor
    func testDiagnosticInsertedPoolSourceCompositionLayers() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 2, grayLevel: 40)   // 暗灰 + 音轨
        try await makeMovieWithAudio(at: poolURL, seconds: 2, grayLevel: 200)  // 亮灰 + 音轨

        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        await model.loadMediaInfo()

        // 1. 真实导入（书签创建 + 落池 + 元信息解析）。
        let importedID = await model.importVideoSource(from: poolURL)
        let poolID = try XCTUnwrap(importedID, "真实书签导入成功")
        // 2. 插入时间线末尾（时长元信息已就绪 → 同步 append 路径）。
        model.insertSourceToTimeline(id: poolID)
        XCTAssertEqual(model.clips.count, 2, "主源 + 池源两段")
        XCTAssertEqual(model.clips.last?.sourceID, poolID, "插入段引用池来源")
        let insertedDuration = model.clips.last?.displayDuration ?? -1
        print("DIAG insertedClip duration=\(insertedDuration) "
              + "sourceID=\(model.clips.last?.sourceID ?? "nil")")

        // 3. 真实来源解析（不走注入）+ 合成构造。
        let access = try XCTUnwrap(model.resolveSourceURLs(), "真实书签解析成功")
        print("DIAG resolution poolKeys=\(access.resolution.poolURLs.keys.sorted()) "
              + "main=\(access.resolution.mainURL.lastPathComponent)")
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))
        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: model.clipsDocument, resolution: access.resolution, helpers: store)

        // 4. 结构探针：placements ↔ 视频段/音轨逐一对应。
        let placements = EditDocument.compositionPlacements(model.clipsDocument)
        for placement in placements {
            print("DIAG placement idx=\(placement.clipIndex) start=\(placement.outputStart) "
                  + "dur=\(placement.outputDuration) "
                  + "src=[\(placement.sourceStart),\(placement.sourceEnd)] "
                  + "id=\(placement.sourceID ?? "main")")
        }
        XCTAssertEqual(composition.duration.seconds, model.outputDuration, accuracy: 1e-3)
        print("DIAG composition.duration=\(composition.duration.seconds) "
              + "naturalSize=\(composition.naturalSize)")
        let videoTracks = composition.tracks(withMediaType: .video)
        let audioTracks = composition.tracks(withMediaType: .audio)
        print("DIAG videoTracks=\(videoTracks.count) "
              + "trackNaturalSize=\(videoTracks.first?.naturalSize ?? .zero) "
              + "trackDuration=\(videoTracks.first?.timeRange.duration.seconds ?? -1)")
        print("DIAG audioTracks=\(audioTracks.count) "
              + "trackDuration=\(audioTracks.first?.timeRange.duration.seconds ?? -1) "
              + "nonEmptySegments=\(audioTracks.first?.segments.filter { !$0.isEmpty }.count ?? -1)")
        let videoSegments = videoTracks.first?.segments.filter { !$0.isEmpty } ?? []
        for segment in videoSegments {
            print("DIAG videoSegment src=[\(segment.timeMapping.source.start.seconds),"
                  + "\(segment.timeMapping.source.end.seconds)] "
                  + "-> tgt=[\(segment.timeMapping.target.start.seconds),"
                  + "\(segment.timeMapping.target.end.seconds)]")
        }
        XCTAssertEqual(videoTracks.count, 1, "单视频轨")
        XCTAssertEqual(videoSegments.count, placements.count, "视频段数 == placements 数")
        for (segment, placement) in zip(videoSegments, placements) {
            XCTAssertEqual(segment.timeMapping.target.start.seconds,
                           placement.outputStart, accuracy: 1e-3)
            XCTAssertEqual(segment.timeMapping.target.duration.seconds,
                           placement.outputDuration, accuracy: 1e-3)
        }
        XCTAssertEqual(audioTracks.count, 1, "两来源均有音轨 → 单音轨")
        XCTAssertEqual(audioTracks.first?.segments.filter { !$0.isEmpty }.count, 2,
                       "两普通段音频均已插入（用户听到的声音真源）")

        // 模型层状态（视图驱动链上游：activePlayer 是否已换合成播放器）。
        await model.awaitPreviewBuildForTesting()
        print("DIAG model previewPreparation=\(model.previewPreparation) "
              + "hasCompositionPlayer=\(model.previewCompositionPlayer != nil) "
              + "activeIsComposition=\(model.activePlayer === model.previewCompositionPlayer)")
        XCTAssertEqual(model.previewPreparation, .ready)
        XCTAssertNotNil(model.previewCompositionPlayer)
        XCTAssertTrue(model.activePlayer === model.previewCompositionPlayer,
                      "视图消费的 activePlayer 已指向合成播放器")

        // 5. 合成帧采样：插入段中点 3.0s（池源 1s 处，亮灰 200）；主源中点 1.0s（暗灰 40）对照。
        let generator = AVAssetImageGenerator(asset: composition)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let mainFrame = try? await generator.image(
            at: CMTime(seconds: 1.0, preferredTimescale: 600)).image
        let poolFrame = try? await generator.image(
            at: CMTime(seconds: 3.0, preferredTimescale: 600)).image
        let mainLuma: Double
        if let mainFrame { mainLuma = (try? averageLuma(mainFrame)) ?? -1 } else { mainLuma = -1 }
        let poolLuma: Double
        if let poolFrame { poolLuma = (try? averageLuma(poolFrame)) ?? -1 } else { poolLuma = -1 }
        print("DIAG frames main@1.0=\(mainFrame.map { "\($0.width)x\($0.height)" } ?? "nil") "
              + "luma=\(mainLuma) "
              + "pool@3.0=\(poolFrame.map { "\($0.width)x\($0.height)" } ?? "nil") "
              + "luma=\(poolLuma)")

        // 判定（诊断口径）：以下全绿 = 合成层无辜（结构对、画面对），问题在播放器/视图层。
        XCTAssertNotNil(poolFrame, "插入段中点可从合成取帧（该处视频样本存在）")
        XCTAssertNotNil(mainFrame, "主源段中点可从合成取帧")
        XCTAssertGreaterThan(poolLuma, 0.5,
                             "插入段帧为亮灰（≈0.78）——非黑、非黑场回退")
        XCTAssertGreaterThan(mainLuma, 0.1, "主源段帧为暗灰（≈0.16）——非纯黑")
        XCTAssertNotEqual(videoTracks.first?.naturalSize ?? .zero, .zero,
                          "合成视频轨 naturalSize 非零（零尺寸会让 AVPlayerView 无画面）")

        // 6. 视图层可探上游（AVPlayerLayer = AVPlayerView 的渲染核心）：模型全流程产出
        // 的合成播放器能否把视频层驱动到「可显示」——isReadyForDisplay + videoRect。
        let compositionPlayer = try XCTUnwrap(model.previewCompositionPlayer)
        await compositionPlayer.seek(
            to: CMTime(seconds: 3.0, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
        compositionPlayer.volume = 0
        compositionPlayer.play()
        let layer = AVPlayerLayer(player: compositionPlayer)
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        let layerDeadline = Date().addingTimeInterval(8)
        while Date() < layerDeadline, !layer.isReadyForDisplay {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let playItem = try XCTUnwrap(compositionPlayer.currentItem)
        let readyDeadline = Date().addingTimeInterval(8)
        while Date() < readyDeadline, playItem.status == .unknown {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        print("DIAG layer isReadyForDisplay=\(layer.isReadyForDisplay) "
              + "videoRect=\(layer.videoRect) "
              + "item.status=\(playItem.status.rawValue) "
              + "presentationSize=\(playItem.presentationSize)")
        compositionPlayer.pause()
        XCTAssertEqual(playItem.status, AVPlayerItem.Status.readyToPlay,
                       "合成播放器 item readyToPlay（真实播放管线可加载）")
        XCTAssertNotEqual(playItem.presentationSize, CGSize.zero,
                          "真实播放管线 presentationSize 非零（视频可渲染）")
        XCTAssertTrue(layer.isReadyForDisplay,
                      "合成播放器能驱动 AVPlayerLayer 就绪（视图层上游全通）")
        XCTAssertFalse(layer.videoRect.isEmpty, "视频层有可显示矩形")
        model.prepareForClose()
    }

    /// 真机场景强假设探针：**旋转来源**（preferredTransform 90°，iPhone 竖拍导入常见）。
    /// 观察 `insertTimeRange` 是否抛错 / 黑场回退 / 成功但画面朝向如何——区分
    /// 「合成层对 identity 夹具成立、真实源失败」的可能。
    @MainActor
    func testDiagnosticRotatedPoolSourceInsertBehavior() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let rotatedURL = directory.appendingPathComponent("旋转.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 1, grayLevel: 40)
        try await Self.makeRotatedMovie(at: rotatedURL, seconds: 1, grayLevel: 200)

        let asset = AVURLAsset(url: rotatedURL)
        let loadedTrack = try? await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(loadedTrack)
        let transform = try await track.load(.preferredTransform)
        let natural = try await track.load(.naturalSize)
        print("DIAG rotated fixture preferredTransform=\(transform) naturalSize=\(natural)")

        let pool = EditMediaSource(id: "pool-r", bookmark: Data(), name: "旋转.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-r"),
            ],
            zoomSegments: [], mediaSources: [pool])
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: ["pool-r": rotatedURL])
        let store = HelperSegmentStore(
            cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true))

        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution, helpers: store)
        let videoSegments = composition.tracks(withMediaType: .video)
            .first?.segments.filter { !$0.isEmpty } ?? []
        let trackNatural = composition.tracks(withMediaType: .video).first?.naturalSize ?? .zero
        print("DIAG rotated composition duration=\(composition.duration.seconds) "
              + "videoSegments=\(videoSegments.count) trackNaturalSize=\(trackNatural)")

        let generator = AVAssetImageGenerator(asset: composition)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let rotatedFrame = try? await generator.image(
            at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        let rotatedLuma: Double
        if let rotatedFrame { rotatedLuma = (try? averageLuma(rotatedFrame)) ?? -1 } else {
            rotatedLuma = -1
        }
        print("DIAG rotated frame@1.5=\(rotatedFrame.map { "\($0.width)x\($0.height)" } ?? "nil") "
              + "luma=\(rotatedLuma)")

        // 只钉「不崩 + 时间线不塌缩 + 段数对」；画面内容/朝向仅打印观察（诊断）。
        XCTAssertEqual(composition.duration.seconds, 2, accuracy: 1e-3)
        XCTAssertEqual(videoSegments.count, 2)
    }

    /// 播放器层探针（layer A 分层）：**同一合成**分别走离线 generator（离线解码）与
    /// 真实 AVPlayer 管线（`AVPlayerItem.presentationSize` / status / error）。
    /// generator 有帧但 presentationSize == .zero（或 item .failed）→ 播放器层渲染失败，
    /// 恰好匹配「有声音无画面」（音频管线独立于视频渲染）。
    /// 两组对照：同编码（H.264 主源 + H.264 池源）vs 混合编码（H.264 主源 + HEVC 池源
    /// ——iPhone 导入最常见的真实源分歧）。
    @MainActor
    func testDiagnosticAVPlayerPresentationSizeVersusGenerator() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 1, grayLevel: 40)
        try await makeMovieWithAudio(at: poolURL, seconds: 1, grayLevel: 200)
        let pool = EditMediaSource(id: "pool-h", bookmark: Data(), name: "池源.mp4")
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: ["pool-h": poolURL])

        for mixedCodec in [false, true] {
            let composition: AVMutableComposition
            if mixedCodec {
                let hevcURL = directory.appendingPathComponent("池源HEVC.mp4")
                do {
                    try await Self.makeHEVCMovie(at: hevcURL, seconds: 1)
                } catch {
                    throw XCTSkip("本环境不支持 HEVC 编码，混合编码组跳过（\(error)）")
                }
                let hevcPool = EditMediaSource(id: "pool-x", bookmark: Data(), name: "池源HEVC.mp4")
                let document = EditDocument(
                    clips: [
                        EditClip(sourceStart: 0, sourceEnd: 1),
                        EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-x"),
                    ],
                    zoomSegments: [], mediaSources: [hevcPool])
                composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
                    document: document,
                    resolution: OfflineZoomRenderer.EditSourceResolution(
                        mainURL: mainURL, poolURLs: ["pool-x": hevcURL]),
                    helpers: HelperSegmentStore(
                        cacheDirectory: directory
                            .appendingPathComponent("helpers-hevc", isDirectory: true)))
            } else {
                let document = EditDocument(
                    clips: [
                        EditClip(sourceStart: 0, sourceEnd: 1),
                        EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-h"),
                    ],
                    zoomSegments: [], mediaSources: [pool])
                composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
                    document: document, resolution: resolution,
                    helpers: HelperSegmentStore(
                        cacheDirectory: directory
                            .appendingPathComponent("helpers-h264", isDirectory: true)))
            }
            let label = mixedCodec ? "混合编码(h264+hevc)" : "同编码(h264+h264)"

            // 离线解码口径（generator）。
            let generator = AVAssetImageGenerator(asset: composition)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let offlineFrame = try? await generator.image(
                at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
            let offlineLuma: Double
            if let offlineFrame { offlineLuma = (try? averageLuma(offlineFrame)) ?? -1 } else {
                offlineLuma = -1
            }

            // 真实播放管线口径（AVPlayerItem）。
            let item = AVPlayerItem(asset: composition)
            let player = AVPlayer(playerItem: item)
            player.volume = 0
            player.play()
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline, item.status == .unknown {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            print("DIAG[\(label)] item.status=\(item.status.rawValue) "
                  + "error=\(item.error.map(String.init(describing:)) ?? "nil") "
                  + "presentationSize=\(item.presentationSize) "
                  + "duration=\(item.duration.seconds) "
                  + "generatorFrame=\(offlineFrame.map { "\($0.width)x\($0.height)" } ?? "nil") "
                  + "generatorLuma=\(offlineLuma)")
            // 判定只做观察性记录：同编码组期望 presentationSize 非 0（可渲染）；
            // 混合编码组结果即真机「无画面只有声音」的定位证据（打印为准）。
            if !mixedCodec {
                XCTAssertEqual(item.status, AVPlayerItem.Status.readyToPlay,
                               "同编码合成 AVPlayerItem 应 readyToPlay")
                XCTAssertNotEqual(item.presentationSize, .zero,
                                  "同编码合成 presentationSize 非零（播放器可渲染视频）")
                XCTAssertGreaterThan(offlineLuma, 0.5, "同编码离线帧为亮灰")
            } else {
                print("DIAG[混合编码] 判定：presentationSize=\(item.presentationSize) "
                      + "（非零=播放器可渲染；零=复现真机症状——离线有帧、播放器黑屏）")
            }
            player.pause()
        }
    }

    /// HEVC 夹具（真实导入源最常见的编码；与 H.264 主源构成混合编码探针）。
    private static func makeHEVCMovie(at url: URL, seconds: TimeInterval) async throws {
        let width = 320
        let height = 180
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        guard writer.canAdd(input) else { throw XCTSkip("本环境不支持 HEVC 编码") }
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frameCount = Int((seconds * 30).rounded())
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, 200, CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(
                buffer,
                withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
    }

    /// 旋转夹具（preferredTransform = 90° 旋转）：`AVAssetWriterInput.transform` 写入。
    private static func makeRotatedMovie(at url: URL, seconds: TimeInterval,
                                         grayLevel: UInt8) async throws {
        let width = 320
        let height = 180
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = true
        // 90° 旋转元数据（模拟 iPhone 竖拍导入源）。
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frameCount = Int((seconds * 30).rounded())
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(grayLevel), CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(
                buffer,
                withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
    }

    /// 播放器层探针补充：**不同分辨率的来源插进同一合成轨**（主源录屏尺寸 ≠ 导入视频
    /// 尺寸——真实导入最常见形态）。观察 AVPlayerItem presentationSize / generator
    /// 帧是否仍成立；插段画面亮度探针区分「渲染黑」与「内容黑」。
    @MainActor
    func testDiagnosticDifferentSizeSourcesInOneTrack() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("大尺寸.mp4")
        try await makeMovieWithAudio(at: mainURL, seconds: 1, grayLevel: 40)      // 320×180
        try await Self.makeMovieWithSize(
            at: poolURL, width: 640, height: 360, seconds: 1, grayLevel: 200)     // 640×360

        let pool = EditMediaSource(id: "pool-s", bookmark: Data(), name: "大尺寸.mp4")
        let document = EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-s"),
            ],
            zoomSegments: [], mediaSources: [pool])
        let resolution = OfflineZoomRenderer.EditSourceResolution(
            mainURL: mainURL, poolURLs: ["pool-s": poolURL])
        let composition = try await MultiSourcePreviewComposition.buildPreviewComposition(
            document: document, resolution: resolution,
            helpers: HelperSegmentStore(
                cacheDirectory: directory.appendingPathComponent("helpers", isDirectory: true)))

        let videoTrack = try XCTUnwrap(composition.tracks(withMediaType: .video).first)
        print("DIAG[不同尺寸] trackNaturalSize=\(videoTrack.naturalSize) "
              + "composition.naturalSize=\(composition.naturalSize) "
              + "segments=\(videoTrack.segments.filter { !$0.isEmpty }.count)")

        // 离线 generator 口径。
        let generator = AVAssetImageGenerator(asset: composition)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let mainFrame = try? await generator.image(
            at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        let poolFrame = try? await generator.image(
            at: CMTime(seconds: 1.5, preferredTimescale: 600)).image
        print("DIAG[不同尺寸] generator main@0.5=\(mainFrame.map { "\($0.width)x\($0.height)" } ?? "nil") "
              + "pool@1.5=\(poolFrame.map { "\($0.width)x\($0.height)" } ?? "nil") "
              + "poolLuma=\((try? poolFrame.map { try averageLuma($0) }) ?? nil ?? -1)")

        // 真实播放管线口径。
        let item = AVPlayerItem(asset: composition)
        let player = AVPlayer(playerItem: item)
        player.volume = 0
        player.play()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, item.status == .unknown {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        print("DIAG[不同尺寸] item.status=\(item.status.rawValue) "
              + "presentationSize=\(item.presentationSize) "
              + "error=\(item.error.map(String.init(describing:)) ?? "nil")")
        player.pause()

        // 观察性判定：同轨不同分辨率是真实导入与夹具的最大分歧，结果记入诊断报告。
        XCTAssertEqual(composition.duration.seconds, 2, accuracy: 1e-3)
    }

    // MARK: - 播放器画质（E 批 Task 4：原画/流畅）

    /// 画质档 didSet 应用到两条路径的 currentItem：合成播放器（多源路径）与源片播放器
    ///（单源路径）都要生效。`.smooth` = 解码分辨率上限 1080p（解码减负档）；`.full` = .zero
    ///（不设限，源分辨率）。注：brief 原文指定的 `preferredForwardVideoFrameDuration`
    /// 在 macOS SDK 不存在（iOS/tvOS 专属），以 `preferredMaximumResolution` 替代。
    @MainActor
    func testPlaybackQualityAppliesToItems() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-q", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-q"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-q": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        let compositionPlayer = try XCTUnwrap(model.previewCompositionPlayer)

        model.playbackQuality = .smooth
        XCTAssertEqual(
            compositionPlayer.currentItem?.preferredMaximumResolution,
            CGSize(width: 1920, height: 1080),
            "流畅档：合成 currentItem 解码分辨率上限 1080p（解码减负档）")
        XCTAssertEqual(
            model.player.currentItem?.preferredMaximumResolution,
            CGSize(width: 1920, height: 1080),
            "流畅档：源片 currentItem 同步生效（单源路径同口径）")

        model.playbackQuality = .full
        XCTAssertEqual(
            compositionPlayer.currentItem?.preferredMaximumResolution, .zero,
            "原画档：合成 currentItem 分辨率清零（不设限）")
        XCTAssertEqual(
            model.player.currentItem?.preferredMaximumResolution, .zero,
            "原画档：源片 currentItem 分辨率清零（不设限）")
        model.prepareForClose()
    }

    /// 画质跨重建存活（Review Focus）：先选 `.smooth` 再首建（应用点①），编辑触发
    /// 重建 `replaceCurrentItem` 换新 item（应用点②）——新 item 仍带 1080p 上限。
    @MainActor
    func testPlaybackQualitySurvivesRebuild() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainURL = directory.appendingPathComponent("主源.mp4")
        let poolURL = directory.appendingPathComponent("池源.mp4")
        try await makePlainMovie(at: mainURL, seconds: 2)
        try await makePlainMovie(at: poolURL, seconds: 2)
        let item = metadata(for: mainURL)
        let vm = makeViewModel(directory: directory)
        let pool = EditMediaSource(id: "pool-q2", bookmark: Data(), name: "池源.mp4")
        try vm.saveDraft(EditDocument(
            clips: [
                EditClip(sourceStart: 0, sourceEnd: 1),
                EditClip(sourceStart: 0, sourceEnd: 1, sourceID: "pool-q2"),
            ],
            zoomSegments: [], mediaSources: [pool]), for: item)

        let model = ZoomEditorModel(item: item, listViewModel: vm)
        model.playbackQuality = .smooth // 首建前选档：应用点①首建支必须带上
        model.previewRebuildDebounceForTesting = 0.01
        model.previewSourceResolutionProviderForTesting = {
            (OfflineZoomRenderer.EditSourceResolution(
                mainURL: mainURL, poolURLs: ["pool-q2": poolURL]), {})
        }
        await model.awaitPreviewBuildForTesting()
        let compositionPlayer = try XCTUnwrap(model.previewCompositionPlayer, "多源首建合成播放器")
        XCTAssertEqual(
            compositionPlayer.currentItem?.preferredMaximumResolution,
            CGSize(width: 1920, height: 1080), "首建 item 即带流畅档（应用点①）")

        model.previewRebuildDebounceForTesting = 0.05
        model.resetPreviewBuildCountForTesting()
        model.setClipSpeed(at: 0, speed: 1.2)
        model.setClipSpeed(at: 0, speed: 1.5)
        await model.awaitPreviewBuildForTesting()
        XCTAssertGreaterThanOrEqual(model.previewBuildCountForTesting, 1, "编辑已触发重建")
        XCTAssertTrue(model.previewCompositionPlayer === compositionPlayer, "重建复用同一实例")
        XCTAssertEqual(
            compositionPlayer.currentItem?.preferredMaximumResolution,
            CGSize(width: 1920, height: 1080), "重建后的新 item 仍带流畅档（应用点②）")
        model.prepareForClose()
    }

    /// 任意尺寸夹具（灰度纯色 + 无音轨；分辨率分歧探针用）。
    private static func makeMovieWithSize(at url: URL, width: Int, height: Int,
                                          seconds: TimeInterval, grayLevel: UInt8) async throws {
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = true
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frameCount = Int((seconds * 30).rounded())
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var pixelBuffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(grayLevel), CVPixelBufferGetBytesPerRow(buffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(
                buffer,
                withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        XCTAssertEqual(writer.status, .completed)
    }
}
