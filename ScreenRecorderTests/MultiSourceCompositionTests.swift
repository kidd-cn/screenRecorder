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
    private func makeMovieWithAudio(at url: URL, seconds: TimeInterval) async throws {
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
                    memset(base, 40, CVPixelBufferGetBytesPerRow(buffer) * height)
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
    /// 定格/倒放段音轨为空（静音窗），普通片段音轨存在。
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
        XCTAssertEqual(videoTracks[0].segments.count,
                       EditDocument.compositionPlacements(document).count,
                       "视频轨段数 == placements 数")

        let audioTracks = composition.tracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "普通片段来源含音轨 → 合成音轨存在")
        // 空区间不会出现在 segments 列表里：按**非空音频段覆盖**校验时间轴——
        // 普通片段窗有声，定格/倒放窗（3.0–4.0s）无任何音频段覆盖（静音窗语义）。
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
        XCTAssertEqual(audioCoverage(3, 4), 0, accuracy: 0.01,
                       "定格/倒放段音频缺失（3–4s 静音窗）")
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

    // MARK: - 3. 模型分流（单源零变化 / 多源合成播放器）

    @MainActor
    func testSingleSourceDocumentKeepsLegacyPlayerPath() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("单源.mp4")
        try await makePlainMovie(at: url, seconds: 1)
        let item = metadata(for: url)
        let vm = makeViewModel(directory: directory)
        let model = ZoomEditorModel(item: item, listViewModel: vm)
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
}
