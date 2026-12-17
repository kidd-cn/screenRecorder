import AVFoundation
import XCTest

@testable import Hummingbird

/// 倒放段音频反转生成器钉测（E 批 Task 6）：
/// - **按帧反转**（帧 = 全部声道样本整体倒序，交错声道保持成对——Review Focus 钉测）；
/// - 时长 == 原区间时长 ±1 样本；
/// - 缓存键镜像视频辅助片段口径（版本段 + 路径 + size + mtime + 区间），同源不同区间
///   → 不同缓存文件。
final class ReversedAudioTests: XCTestCase {
    // MARK: - 夹具

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReversedAudio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// 双声道 44.1kHz CAF 夹具：左 = 440Hz、右 = 880Hz（左右可区分——声道配对钉测的
    /// 判别源：若实现误把声道互换，反转后左声道将匹配 880Hz 而非 440Hz，响亮失败）。
    /// 返回写入的**原始交错样本**（L R L R…），供反转比对逐位基线。
    @discardableResult
    private func makeStereoToneFile(at url: URL, seconds: TimeInterval) throws -> [Float] {
        let sampleRate = 44100.0
        let frames = Int(seconds * sampleRate)
        var interleaved: [Float] = []
        interleaved.reserveCapacity(frames * 2)
        for index in 0..<frames {
            let t = Double(index) / sampleRate
            interleaved.append(Float(sin(2 * Double.pi * 440 * t) * 0.5)) // 左 440Hz
            interleaved.append(Float(sin(2 * Double.pi * 880 * t) * 0.5)) // 右 880Hz
        }
        // CAF LPCM float32 交错（与生成器读回的 LPCM 通路同族——写读零有损，逐位可比）
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
            "夹具音频格式创建失败")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkFrames = 8192
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)),
            "夹具 PCM 缓冲创建失败")
        var written = 0
        while written < frames {
            let n = min(chunkFrames, frames - written)
            buffer.frameLength = AVAudioFrameCount(n)
            let left = buffer.floatChannelData![0]
            let right = buffer.floatChannelData![1]
            for index in 0..<n {
                left[index] = interleaved[(written + index) * 2]
                right[index] = interleaved[(written + index) * 2 + 1]
            }
            try file.write(from: buffer)
            written += n
        }
        return interleaved
    }

    /// 读回生成产物（非交错 float32 双声道数组）。
    private func readStereoSamples(of url: URL) throws
        -> (left: [Float], right: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
            "读回缓冲创建失败")
        try file.read(into: buffer, frameCount: frames)
        let count = Int(buffer.frameLength)
        let left = Array(UnsafeBufferPointer(
            start: buffer.floatChannelData![0], count: count))
        let right = Array(UnsafeBufferPointer(
            start: buffer.floatChannelData![1], count: count))
        return (left, right, format.sampleRate)
    }

    // MARK: - 1. 按帧反转（声道配对保持）

    /// 双声道夹具反转：1) 时长 == 原区间时长 ±1 样本；2) 首帧区间的左声道内容 ==
    /// 原尾帧区间的左声道内容（按帧反转）；3) 任一帧内左右声道保持原配对
    ///（左 440 特征、右 880 特征，不被互换——Review Focus 钉测）。
    func testReversedAudioReversesFramesKeepsChannelPairing() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("双声道夹具.caf")
        let original = try makeStereoToneFile(at: sourceURL, seconds: 1.0)
        let range = CMTimeRange(
            start: .zero, duration: CMTime(seconds: 1.0, preferredTimescale: 600))

        let reversedURL = try await ReversedAudioGenerator.reversedAudioFile(
            for: sourceURL, range: range, cacheDirectory: directory)
        let reversed = try readStereoSamples(of: reversedURL)

        // 1) 时长 == 原区间时长 ±1 样本
        XCTAssertEqual(original.count / 2, Int(reversed.sampleRate), accuracy: 1,
                       "夹具 1s @44.1kHz")
        XCTAssertEqual(Double(original.count / 2) / 44100.0,
                       Double(reversed.left.count) / reversed.sampleRate,
                       accuracy: 1.0 / 44100.0,
                       "反转产物时长 == 原区间时长 ±1 样本")

        // 原始基线按声道拆开（交错 L R L R…）
        let originalLeft = stride(from: 0, to: original.count, by: 2).map { original[$0] }
        let originalRight = stride(from: 1, to: original.count, by: 2).map { original[$0] }
        let n = min(reversed.left.count, originalLeft.count)

        // 2) 按帧反转：reversed[i] == original[n-1-i]（首帧区间 ↔ 尾帧区间；全量比对）
        var pairDifference = 0.0
        for index in 0..<n {
            pairDifference = max(pairDifference,
                                 abs(Double(reversed.left[index] - originalLeft[n - 1 - index])))
        }
        XCTAssertEqual(pairDifference, 0, accuracy: 1e-6,
                       "左声道按帧反转（首帧区间内容 == 原尾帧区间内容）")

        // 3) 声道配对保持：反转后左声道若被误配到原右声道（声道互换），差异显著
        //（440Hz vs 880Hz 可区分——Review Focus 钉测）。
        var swapDifference = 0.0
        for index in 0..<n {
            swapDifference = max(swapDifference,
                                 abs(Double(reversed.left[index] - originalRight[n - 1 - index])))
        }
        XCTAssertGreaterThan(swapDifference, 0.1,
                             "左声道不得匹配原右声道（声道配对保持成对，不被互换）")
        // 右声道同验
        var rightPairDifference = 0.0
        var rightSwapDifference = 0.0
        for index in 0..<n {
            rightPairDifference = max(rightPairDifference,
                                      abs(Double(reversed.right[index] - originalRight[n - 1 - index])))
            rightSwapDifference = max(rightSwapDifference,
                                      abs(Double(reversed.right[index] - originalLeft[n - 1 - index])))
        }
        XCTAssertEqual(rightPairDifference, 0, accuracy: 1e-6, "右声道按帧反转")
        XCTAssertGreaterThan(rightSwapDifference, 0.1, "右声道不得匹配原左声道（配对保持）")
    }

    // MARK: - 2. 缓存键（镜像视频辅助片段口径）

    /// 同源不同区间 → 不同缓存文件；同请求二次调用命中缓存（同 URL）；键首段为版本段。
    func testReversedAudioCacheKeyInvalidatesOnRangeChange() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("缓存夹具.caf")
        _ = try makeStereoToneFile(at: sourceURL, seconds: 2.0)
        let rangeA = CMTimeRange(
            start: .zero, duration: CMTime(seconds: 1.0, preferredTimescale: 600))
        let rangeB = CMTimeRange(
            start: CMTime(seconds: 0.5, preferredTimescale: 600),
            duration: CMTime(seconds: 1.0, preferredTimescale: 600))

        let fileA = try await ReversedAudioGenerator.reversedAudioFile(
            for: sourceURL, range: rangeA, cacheDirectory: directory)
        let fileB = try await ReversedAudioGenerator.reversedAudioFile(
            for: sourceURL, range: rangeB, cacheDirectory: directory)
        XCTAssertNotEqual(fileA, fileB, "同源不同区间 → 不同缓存文件")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        // 同请求二次调用命中缓存（同 URL 不重生成）
        let fileAAgain = try await ReversedAudioGenerator.reversedAudioFile(
            for: sourceURL, range: rangeA, cacheDirectory: directory)
        XCTAssertEqual(fileA, fileAAgain, "缓存命中（同 URL）")

        // 缓存键镜像视频辅助片段口径：首段为版本段（HelperSegmentStore.cacheKey 同构钉测）
        let key = ReversedAudioGenerator.cacheKey(for: sourceURL, range: rangeA)
        XCTAssertTrue(key.hasPrefix(ReversedAudioGenerator.cacheKeyVersion),
                      "键含版本段（算法/键结构变更整体失效旧缓存）")
        XCTAssertTrue(key.contains(sourceURL.standardizedFileURL.path), "键含来源路径")
    }
}
