import AVFoundation
import Foundation

// 写入与索引均在同一串行队列，切段依据帧数，Flutter 定时器不参与采集。
final class SegmentedWriter {
    private let index: RecordingIndex
    private let session: String
    private let format: AVAudioFormat
    private let plan: SegmentPlan
    private var file: AVAudioFile?
    private var currentID: String?
    private var currentURL: URL?
    private var currentStart: Date?
    private var ordinal = 0
    private var frames: Int64 = 0
    private(set) var totalFrames: Int64 = 0
    var seconds: Double { Double(totalFrames) / format.sampleRate }

    init(index: RecordingIndex, session: String, format: AVAudioFormat) throws {
        self.index = index
        self.session = session
        self.format = format
        plan = try SegmentPlan(sampleRate: format.sampleRate)
        guard format.channelCount > 0, format.channelCount <= 2 else {
            throw AudioFailure("format", "当前输入声道数不受支持")
        }
    }

    func append(_ buffer: AVAudioPCMBuffer, at capturedAt: Date) throws {
        var offset = 0
        while offset < Int(buffer.frameLength) {
            let start = capturedAt.addingTimeInterval(Double(offset) / format.sampleRate)
            if file == nil { try open(at: start) }
            let count = plan.nextCount(available: Int(buffer.frameLength) - offset, written: frames)
            guard count > 0 else { throw AudioFailure("segment", "分段状态无效") }
            let portion = try Self.copy(buffer, offset: offset, count: count)
            try write(portion)
            frames += Int64(count)
            totalFrames += Int64(count)
            offset += count
            if frames == plan.frameLimit { try seal(reason: "five_minutes") }
        }
    }

    private func open(at date: Date) throws {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: index.directory.path)
        guard let free = attributes[.systemFreeSize] as? NSNumber, free.int64Value > 50 * 1_024 * 1_024 else {
            throw AudioFailure("storage_low", "可用存储空间不足 50 MB，录音已停止")
        }
        let id = UUID().uuidString
        let name = "\(Int64(date.timeIntervalSince1970 * 1_000))_\(id).m4a"
        let url = index.directory.appendingPathComponent(name)
        try index.begin(id: id, session: session, ordinal: ordinal, name: name, at: date, rate: format.sampleRate)
        currentID = id
        currentURL = url
        currentStart = date
        frames = 0
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitRateKey: 64_000]
        file = try AVAudioFile(forWriting: url, settings: settings,
                              commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path)
    }

    private func write(_ portion: AVAudioPCMBuffer) throws {
        guard let file else { throw AudioFailure("segment", "录音文件尚未打开") }
        try file.write(from: portion)
    }

    func seal(reason: String, untrusted: Bool = false) throws {
        guard let id = currentID, let url = currentURL, let start = currentStart else { return }
        // AVAudioFile 在释放最后一个引用时关闭并完成容器，不依赖新版本 close API。
        file = nil
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let status = untrusted ? "recovery_required" :
            (frames == plan.frameLimit && size > 0 ? "sealed" : (frames > 0 && size > 0 ? "partial" : "failed"))
        try index.seal(id: id, at: start.addingTimeInterval(Double(frames) / format.sampleRate),
                       frames: frames, bytes: size, status: status, reason: reason)
        currentID = nil
        currentURL = nil
        currentStart = nil
        ordinal += 1
        frames = 0
    }

    // tap 的缓冲区属于系统；复制后才交给异步队列，禁止保存借用的指针。
    static func copy(_ source: AVAudioPCMBuffer, offset: Int = 0, count: Int? = nil) throws -> AVAudioPCMBuffer {
        let count = count ?? Int(source.frameLength)
        guard count > 0, offset >= 0, offset + count <= Int(source.frameLength),
              let target = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: AVAudioFrameCount(count)) else {
            throw AudioFailure("buffer", "无法分配录音缓冲区")
        }
        target.frameLength = AVAudioFrameCount(count)
        let input = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let output = UnsafeMutableAudioBufferListPointer(target.mutableAudioBufferList)
        guard input.count == output.count else { throw AudioFailure("buffer_format", "音频缓冲格式发生变化") }
        for position in 0..<input.count {
            let stride = Int(source.format.streamDescription.pointee.mBytesPerFrame)
            let length = count * stride
            guard stride > 0, (offset + count) * stride <= Int(input[position].mDataByteSize),
                  length <= Int(output[position].mDataByteSize),
                  let from = input[position].mData, let to = output[position].mData else {
                throw AudioFailure("buffer_size", "音频缓冲长度无效")
            }
            memcpy(to, from.advanced(by: offset * stride), length)
        }
        return target
    }
}
