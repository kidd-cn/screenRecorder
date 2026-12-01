import AVFoundation
import Foundation

/// 配音录制器（剪映 02.png「音频-配音」复刻，Task 11）：`AVAudioEngine` 输入节点 tap → AAC `.m4a`
///（单声道或随输入声道数）。输入**不接输出节点**（不监听，防回灌）。
/// - 跟随播放头（Ruling L）：起点由模型在 start 时记下播放头、stop 时随 `EditVoiceover` 落库；
///   本类只管录制与落盘。
/// - 安全替换（Ruling N）：写入同目录隐藏临时文件 `.<目标名>.rec-<UUID>.m4a`，停止且时长
///   ≥ 0.2s 才替换正式文件 `<原名>_配音.m4a`——中途失败 / 放弃 / 误触不丢上一次的录音；
///   开录前清掉同目录残留的孤儿临时文件（上次异常退出）。
/// 录制本体依赖麦克风硬件（Task 18 真机验收）；文件名 / 临时文件匹配 / 时长阈值 / 收尾替换 /
/// 孤儿清理均为纯函数或纯文件操作（无头钉测 `VoiceoverTests`）。
@MainActor
final class VoiceoverRecorder: ObservableObject {
    /// 最短有效录制时长（秒）；更短视为误触，丢弃。
    nonisolated static let minimumDuration: TimeInterval = 0.2

    enum RecorderError: Error, LocalizedError {
        /// 已在录制中再次 start。
        case alreadyRecording
        /// 无音频输入设备（此环境访问 inputNode 会抛 ObjC 异常，须先预检降级）。
        case noInputDevice
        /// 输入格式建不出到文件处理格式的转换器。
        case converterUnavailable

        var errorDescription: String? {
            switch self {
            case .alreadyRecording: return "配音已在录制中"
            case .noInputDevice: return "无音频输入设备"
            case .converterUnavailable: return "麦克风输入格式无法转换"
            }
        }
    }

    @Published private(set) var isRecording = false

    private let engine = AVAudioEngine()
    private var session: VoiceoverWriteSession?
    private var temporaryURL: URL?
    private var destinationURL: URL?

    /// 本进程在途的临时文件路径（孤儿清理时跳过——多窗同目录并录不互删）。
    private static var activeTemporaryPaths: Set<String> = []

    // MARK: - 纯函数面（无头钉测 VoiceoverTests）

    /// 正式文件名：`<去扩展名的原名>_配音.m4a`（**裸文件名**——导出时直接拼进成片同目录）。
    nonisolated static func fileName(forSourceName name: String) -> String {
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        return "\(stem)_配音.m4a"
    }

    /// 临时文件名：`.<目标名>.rec-<UUID>.m4a`（隐藏；保留 .m4a 扩展名——AVAudioFile 按扩展名定容器）。
    nonisolated static func temporaryFileName(forDestination destinationName: String) -> String {
        ".\(destinationName).rec-\(UUID().uuidString).m4a"
    }

    /// 临时文件匹配（孤儿清理用）：隐藏 + `.rec-<合法 UUID>` + `.m4a` 三者齐备才算；取最后一个 `.rec-`。
    nonisolated static func isTemporaryRecording(fileName: String) -> Bool {
        guard fileName.hasPrefix("."), fileName.hasSuffix(".m4a"),
              let marker = fileName.range(of: ".rec-", options: .backwards) else { return false }
        let id = fileName[marker.upperBound...].dropLast(".m4a".count)
        return UUID(uuidString: String(id)) != nil
    }

    /// 时长阈值（Ruling N）：有限且 ≥ 0.2s 才视为有效录音。
    nonisolated static func isUsableDuration(_ duration: TimeInterval) -> Bool {
        duration.isFinite && duration >= minimumDuration
    }

    /// 清掉同目录残留的临时文件（上次异常退出的孤儿）；`excluding` = 本进程在途的临时文件路径。
    nonisolated static func removeOrphanTemporaryFiles(in directory: URL, excluding active: Set<String>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where isTemporaryRecording(fileName: name) {
            let url = directory.appendingPathComponent(name)
            guard !active.contains(url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                NSLog("VoiceoverRecorder: 清理残留配音临时文件 %@", name)
            } catch {
                NSLog("VoiceoverRecorder: 残留临时文件清理失败 %@：\(error)", name)
            }
        }
    }

    /// 收尾替换（Ruling N；纯文件操作）：时长达标 → 临时文件换成正式文件并返回其地址（正式文件
    /// 已在 → `replaceItemAt` 原地替换；不在 → 直接移入）；不足 → 删临时文件返回 nil。
    nonisolated static func finalizeTemporaryFile(
        at temporaryURL: URL, destination: URL, duration: TimeInterval) throws -> URL? {
        guard isUsableDuration(duration) else {
            try? FileManager.default.removeItem(at: temporaryURL)
            return nil
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            return try fileManager.replaceItemAt(destination, withItemAt: temporaryURL) ?? destination
        }
        try fileManager.moveItem(at: temporaryURL, to: destination)
        return destination
    }

    /// 麦克风授权（复用 `PermissionChecker.requestMissing`——以「仅麦克风待定、其余视为已授权」的
    /// 快照驱动，不触发摄像头 / 屏幕请求，不另写一份 requestAccess；PermissionOnboardingView 同款纪律）。
    /// 已授权 → true 不弹窗；已拒绝 / 受限 → false；首次 → 系统对话框结果。
    static func requestMicrophonePermission() async -> Bool {
        let current = PermissionChecker.currentStatus()
        if current.microphone == .authorized { return true }
        let microphoneOnly = PermissionStatus(screen: true, microphone: current.microphone, camera: .authorized)
        return await PermissionChecker.requestMissing(from: microphoneOnly).microphone == .authorized
    }

    // MARK: - 录制面（麦克风硬件；真机验收 Task 18）

    /// 开录：目标 = `directory/<原名>_配音.m4a`，实际写入同目录隐藏临时文件；开录前清孤儿临时文件。
    /// 无输入设备 / 文件建不出 / 引擎起不来 → 抛错（已回滚装配、不留临时文件）。
    func start(directory: URL, sourceName: String) throws {
        guard !isRecording else { throw RecorderError.alreadyRecording }
        let destinationName = Self.fileName(forSourceName: sourceName)
        let destination = directory.appendingPathComponent(destinationName)
        let temporary = directory.appendingPathComponent(Self.temporaryFileName(forDestination: destinationName))
        Self.removeOrphanTemporaryFiles(in: directory, excluding: Self.activeTemporaryPaths)
        // 无音频输入设备的极端环境访问 inputNode 会抛 ObjC 异常（Swift 侧接不住）——先以
        // AVCaptureDevice 预检（SCStreamRecorder.registerMicrophone 同款纪律）。
        guard AVCaptureDevice.default(for: .audio) != nil else { throw RecorderError.noInputDevice }
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw RecorderError.noInputDevice }
        // AAC .m4a，采样率 / 声道数随输入；处理格式 Float32 非交错（与输入一致即免转换）。
        let file: AVAudioFile
        do {
            file = try AVAudioFile(
                forWriting: temporary,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: inputFormat.sampleRate,
                    AVNumberOfChannelsKey: inputFormat.channelCount,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ],
                commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        let processing = file.processingFormat
        let converter: AVAudioConverter? = inputFormat == processing ? nil : AVAudioConverter(from: inputFormat, to: processing)
        if inputFormat != processing, converter == nil {
            try? FileManager.default.removeItem(at: temporary)
            throw RecorderError.converterUnavailable
        }
        let session = VoiceoverWriteSession(file: file, converter: converter)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            session.write(buffer)
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            _ = session.close()
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        self.session = session
        temporaryURL = temporary
        destinationURL = destination
        Self.activeTemporaryPaths.insert(temporary.path)
        isRecording = true
    }

    /// 停录：摘 tap、停引擎、关文件；时长 < 0.2s → 删临时文件返回 nil（误触）；否则替换正式文件并返回其地址。
    /// 未在录制 → nil。替换失败 → 记日志返回 nil（临时文件保留，下次开录按孤儿清理）。
    func stop() -> URL? {
        let torn = teardown()
        guard let torn, torn.session.sampleRate > 0 else { return nil }
        let duration = Double(torn.frames) / torn.session.sampleRate
        do {
            let landed = try Self.finalizeTemporaryFile(
                at: torn.temporary, destination: torn.destination, duration: duration)
            NSLog("VoiceoverRecorder: 配音录制完成 %.2fs → %@", duration,
                  landed?.lastPathComponent ?? "（过短，已丢弃）")
            return landed
        } catch {
            NSLog("VoiceoverRecorder: 配音文件替换失败（临时文件保留）：\(error)")
            return nil
        }
    }

    /// 放弃：摘 tap、停引擎、删临时文件（正式文件不动）。未在录制 → no-op。
    func abort() {
        guard let torn = teardown() else { return }
        try? FileManager.default.removeItem(at: torn.temporary)
    }

    /// 收尾装配（stop / abort 共用）：摘 tap → 停引擎 → 关文件（在途写入排空、文件落盘）。
    private func teardown() -> (session: VoiceoverWriteSession, frames: AVAudioFramePosition,
                                temporary: URL, destination: URL)? {
        guard isRecording, let session, let temporary = temporaryURL, let destination = destinationURL else {
            return nil
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let frames = session.close()
        self.session = nil
        temporaryURL = nil
        destinationURL = nil
        Self.activeTemporaryPaths.remove(temporary.path)
        isRecording = false
        return (session, frames, temporary, destination)
    }
}

/// 录制写入会话：tap 回调（引擎内部线程）写 `AVAudioFile`，主线程 stop / abort 在摘 tap、停引擎后
/// 关闭——NSLock 串行化两侧，close 返回即无在途写入，文件引用随之释放（AVAudioFile dealloc 收尾落盘）。
/// 输入格式 == 文件处理格式直写；否则经 `AVAudioConverter` 排空（SystemAudioMixer.drainConverter 同款范式）。
private final class VoiceoverWriteSession {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private let converter: AVAudioConverter?
    /// 文件处理格式采样率（帧数 → 时长换算）。
    let sampleRate: Double
    private var framesWritten: AVAudioFramePosition = 0

    init(file: AVAudioFile, converter: AVAudioConverter?) {
        self.file = file
        self.converter = converter
        sampleRate = file.processingFormat.sampleRate
    }

    /// tap 回调（实时线程）：只捕获本会话，零主 actor 触达。
    func write(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        if let converter {
            drain(converter, from: buffer, into: file)
        } else {
            append(buffer, to: file)
        }
    }

    /// 关闭（摘 tap 之后、主线程）：返回累计写入帧数；丢弃文件引用。
    func close() -> AVAudioFramePosition {
        lock.lock()
        defer { lock.unlock() }
        file = nil
        return framesWritten
    }

    private func append(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) {
        do {
            try file.write(from: buffer)
            framesWritten += AVAudioFramePosition(buffer.frameLength)
        } catch {
            NSLog("VoiceoverRecorder: 配音写入失败：\(error)")
        }
    }

    /// 单缓冲排空：输入块只交一次、其后 `.noDataNow`；转换器内部缓存的尾段分批吐出，正常 1–2 轮
    /// 即 `.inputRanDry`，上限 16 轮防御。
    private func drain(_ converter: AVAudioConverter, from input: AVAudioPCMBuffer, into file: AVAudioFile) {
        let output = file.processingFormat
        var delivered = false
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if delivered {
                status.pointee = .noDataNow
                return nil
            }
            delivered = true
            status.pointee = .haveData
            return input
        }
        let ratio = output.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + AVAudioFrameCount(output.sampleRate / 10)
        for _ in 0..<16 {
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var error: NSError?
            let status = converter.convert(to: converted, error: &error, withInputFrom: inputBlock)
            guard status != .error, error == nil else {
                NSLog("VoiceoverRecorder: 配音格式转换失败：\(error.map(String.init(describing:)) ?? "status \(status.rawValue)")")
                return
            }
            if converted.frameLength > 0 { append(converted, to: file) }
            if status != .haveData { return } // .inputRanDry / .endOfStream：输入耗尽
        }
    }
}
