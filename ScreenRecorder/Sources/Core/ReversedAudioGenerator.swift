import AVFoundation
import CryptoKit
import CoreMedia
import Foundation

/// 倒放段音频反转生成器（E 批 Task 6）：读源区间 PCM（`AVAssetReader`，
/// `kAudioFormatLinearPCM` 交错 float32）→ **按帧反转**（帧 = 全部声道样本整体倒序，
/// 交错声道保持成对）→ CAF LPCM float32 落盘。
///
/// 缓存与视频辅助片段（`HelperSegmentStore`）同口径：内容寻址（键 = 版本段 + kind +
/// 来源路径 + size + mtime + 区间）、`temporaryDirectory` 子目录、原子落盘；命中直接
/// 返回，未命中离线生成。生成失败抛错由调用方回退静音占位（黑场逻辑同级，不阻塞
/// 预览/导出）。
struct ReversedAudioGenerator {
    /// 反转生成失败类型（调用方 `try?` 兜底静音占位，不崩）。
    enum ReversedAudioError: Error, CustomStringConvertible {
        /// 来源不含音轨（纯视频源倒放 → 调用方静音占位，不凭空造声）。
        case noAudioTrack
        /// 区间内无可读样本（越界区间 / 损坏源）。
        case noReadableSamples
        /// reader 启动失败。
        case readFailed(String)

        var description: String {
            switch self {
            case .noAudioTrack:
                return "倒放音频反转：来源不含音轨"
            case .noReadableSamples:
                return "倒放音频反转：区间内无可读音频样本"
            case let .readFailed(detail):
                return "倒放音频反转：读取失败（\(detail)）"
            }
        }
    }

    /// 默认缓存目录（参照 `HelperSegmentStore` 的 temporaryDirectory 子目录做法）。
    static let defaultCacheDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ReversedAudioHelpers", isDirectory: true)

    /// 反转音频缓存键版本（键结构变更需整体失效旧缓存——视频辅助片段同款纪律）。
    static let cacheKeyVersion = "v1"

    /// 源区间 → 反转音频文件（命中缓存即返回；未命中离线生成后原子落盘）。
    static func reversedAudioFile(
        for sourceURL: URL, range: CMTimeRange,
        cacheDirectory: URL = ReversedAudioGenerator.defaultCacheDirectory
    ) async throws -> URL {
        let url = cacheDirectory
            .appendingPathComponent(Self.hash(Self.cacheKey(for: sourceURL, range: range)))
            .appendingPathExtension("caf")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(
            at: cacheDirectory, withIntermediateDirectories: true)
        let temporaryURL = cacheDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("caf")
        do {
            try await Self.generate(sourceURL: sourceURL, range: range, to: temporaryURL)
            try Self.commit(temporaryURL, to: url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    // MARK: - 缓存键（HelperSegmentStore.cacheKey 同构：版本段 + kind + 路径 + size + mtime + 区间）

    /// 缓存键。来源文件 size + mtime 入键（同路径换文件不复用陈旧产物——视频辅助片段
    /// 评审 round 1 同款）；区间入键（同源不同区间 → 不同缓存文件）。反转与速度无关，
    /// 故无 speed/duration 段（速度在播放/缩放侧应用）。
    static func cacheKey(for sourceURL: URL, range: CMTimeRange) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let sourceSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let sourceMTime = (attributes?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let parts: [String] = [
            Self.cacheKeyVersion,
            "reversedAudio",
            sourceURL.standardizedFileURL.path,
            "\(sourceSize)",
            String(format: "%.6f", sourceMTime),
            String(format: "%.9f", CMTimeGetSeconds(range.start)),
            String(format: "%.9f", CMTimeGetSeconds(range.duration)),
        ]
        return parts.joined(separator: "|")
    }

    private static func hash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 原子落盘：目标已存在（并发生成/旧缓存）→ 替换；否则移动（HelperSegmentStore 同款）。
    private static func commit(_ temporaryURL: URL, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
        } else {
            try FileManager.default.moveItem(at: temporaryURL, to: url)
        }
    }

    // MARK: - 离线反转

    private static func generate(sourceURL: URL, range: CMTimeRange, to url: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ReversedAudioError.noAudioTrack
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false, // 交错——按帧反转保持声道配对的前提
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw ReversedAudioError.readFailed(String(describing: reader.error))
        }
        var samples: [Float] = []
        var channels = 0
        var sampleRate = 0.0
        while let sample = output.copyNextSampleBuffer() {
            if channels == 0,
               let description = CMSampleBufferGetFormatDescription(sample),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                channels = max(Int(asbd.mChannelsPerFrame), 1)
                sampleRate = asbd.mSampleRate
            }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sample) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(
                blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
                let raw = pointer, length > 0 else { continue }
            let count = length / MemoryLayout<Float>.size
            let base = raw.withMemoryRebound(to: Float.self, capacity: count) { $0 }
            samples.append(contentsOf: UnsafeBufferPointer(start: base, count: count))
        }
        guard channels > 0, sampleRate > 0, !samples.isEmpty else {
            throw ReversedAudioError.noReadableSamples
        }
        let frameCount = samples.count / channels
        // 按帧反转：第 i 帧的全部声道样本 ← 第 frameCount-1-i 帧（成对整体搬运，
        // 交错布局下左右声道永不拆散——Review Focus）。
        var reversed = [Float](repeating: 0, count: samples.count)
        for frame in 0..<frameCount {
            let source = (frameCount - 1 - frame) * channels
            for channel in 0..<channels {
                reversed[frame * channels + channel] = samples[source + channel]
            }
        }
        // 写 CAF LPCM float32 交错。AVAudioFile 的处理格式取标准非交错 float32，
        // 逐声道写入（文件格式按 settings 交错落盘）；实例在函数收口前保持引用——
        // 头部信息在实例释放时收口。（AVAssetWriter 的 LPCM 实时档在本仓实测有跨轨
        // 饿死坑——见 OfflineZoomRenderer 类注释——纯音频落盘用 AVAudioFile 更稳。）
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: AVAudioChannelCount(channels)) else {
            throw ReversedAudioError.readFailed("音频格式构造失败")
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkFrames = 65536
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
            throw ReversedAudioError.readFailed("音频缓冲构造失败")
        }
        var written = 0
        while written < frameCount {
            let n = min(chunkFrames, frameCount - written)
            buffer.frameLength = AVAudioFrameCount(n)
            for channel in 0..<channels {
                let channelData = buffer.floatChannelData![channel]
                for index in 0..<n {
                    channelData[index] = reversed[(written + index) * channels + channel]
                }
            }
            try file.write(from: buffer)
            written += n
        }
    }
}
