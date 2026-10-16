import AVFoundation
import Darwin
import Flutter
import Foundation
import os
import UIKit

// Flutter 只发送用户动作。单一原生对象拥有采集、写入和播放资源。
final class NativeAudioCoordinator: NSObject, AVAudioPlayerDelegate {
    private let queue = DispatchQueue(label: "com.roomguard.audio", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 8)
    private let logger = Logger(subsystem: "com.roomguard.roomguard", category: "audio")
    private var observers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var index: RecordingIndex?
    private var writer: SegmentedWriter?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayer?
    private var playbackID: String?
    private var epoch: UUID?
    private var sessionID: String?
    private var state = "idle"
    private var lastError: String?
    private var recordedSeconds = 0.0
    private var lastFrame: Date?
    private var lastFrameUptime: Double?
    private var previousSampleEnd: Double?
    private var startedUptime: Double?

    override init() {
        super.init()
        queue.async { [weak self] in self?.prepareIndex() }
        observe(AVAudioSession.interruptionNotification) { coordinator, note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            if type == AVAudioSession.InterruptionType.began.rawValue {
                coordinator.stopCapture(state: "interrupted", reason: "system_interruption")
                coordinator.stopPlayback()
                coordinator.event("interruption_began", "系统音频中断；等待用户手动恢复")
            } else {
                coordinator.event("interruption_ended", "中断结束；未自动重新启麦")
            }
        }
        observe(AVAudioSession.routeChangeNotification) { coordinator, note in
            let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
            if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable || reason == .noSuitableRouteForCategory {
                coordinator.stopCapture(state: "interrupted", reason: "route_changed_\(raw)")
                coordinator.stopPlayback()
                coordinator.event("route_changed", "输入或输出设备变化；请检查后手动恢复")
            }
        }
        for name in [AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observe(name) { coordinator, _ in
                coordinator.stopCapture(state: "interrupted", reason: "media_services_reset")
                coordinator.stopPlayback()
                coordinator.event("media_services_reset", "系统音频服务变化；未自动恢复")
            }
        }
        observe(UIApplication.didBecomeActiveNotification) { coordinator, _ in
            if Self.permission() != "granted" { coordinator.stopCapture(state: "interrupted", reason: "permission_changed") }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkHealth() }
        timer.resume()
        self.timer = timer
    }

    deinit {
        timer?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        engine?.stop()
        player?.stop()
    }

    private func observe(_ name: Notification.Name, handler: @escaping (NativeAudioCoordinator, Notification) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
            self?.queue.async { [weak self] in
                guard let self else { return }
                handler(self, note)
            }
        })
    }

    private func prepareIndex() {
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            index = try RecordingIndex(directory: root.appendingPathComponent("RoomGuard", isDirectory: true))
            event("app_open", "应用启动；没有自动开启录音；未封存文件标记为需要恢复检查")
        } catch { fail(error) }
    }

    static func permission() -> String {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: return "granted"
        case .denied: return "denied"
        default: return "undetermined"
        }
    }

    // 此入口由 Flutter 的主线程方法回调调用；只有显式按钮才发起系统许可。
    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let foreground = UIApplication.shared.applicationState == .active
        if call.method == "requestPermission" {
            guard foreground else {
                result(FlutterError(code: "foreground_required", message: "请打开应用后主动申请麦克风权限", details: nil))
                return
            }
            let reply: (Bool) -> Void = { allowed in
                DispatchQueue.main.async { result(allowed ? "granted" : "denied") }
            }
            if #available(iOS 17.0, *) { AVAudioApplication.requestRecordPermission(completionHandler: reply) }
            else { AVAudioSession.sharedInstance().requestRecordPermission(reply) }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let value: Any?
                switch call.method {
                case "status": value = try self.snapshot()
                case "start":
                    guard foreground else { throw AudioFailure("foreground_required", "请打开应用后点击开始录音") }
                    try self.startCapture()
                    value = try self.snapshot()
                case "stop":
                    self.stopCapture(state: "stopped", reason: "user_stop")
                    value = try self.snapshot()
                case "play":
                    guard let args = call.arguments as? [String: Any], let id = args["id"] as? String else {
                        throw AudioFailure("argument", "缺少录音文件编号")
                    }
                    try self.play(id: id)
                    value = try self.snapshot()
                case "stopPlayback":
                    self.stopPlayback()
                    value = try self.snapshot()
                default:
                    DispatchQueue.main.async { result(FlutterMethodNotImplemented) }
                    return
                }
                DispatchQueue.main.async { result(value) }
            } catch {
                let failure = self.describe(error)
                DispatchQueue.main.async { result(FlutterError(code: failure.code, message: failure.message, details: nil)) }
            }
        }
    }

    private func startCapture() throws {
        guard engine == nil else { throw AudioFailure("already_running", "录音已经启动") }
        guard player == nil else { throw AudioFailure("playback_active", "请先停止播放") }
        guard Self.permission() == "granted" else { throw AudioFailure("permission_required", "请先主动授予麦克风权限") }
        guard let index else { throw AudioFailure("storage_unavailable", "本地索引不可用，请检查存储后重新打开应用") }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
            let audioEngine = AVAudioEngine()
            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            let id = UUID()
            let sessionID = UUID().uuidString
            let writer = try SegmentedWriter(index: index, session: sessionID, format: format)
            self.engine = audioEngine
            self.writer = writer
            self.epoch = id
            self.sessionID = sessionID
            self.recordedSeconds = 0
            self.lastFrame = nil
            self.lastFrameUptime = nil
            self.previousSampleEnd = nil
            self.startedUptime = ProcessInfo.processInfo.systemUptime
            self.lastError = nil
            self.state = "starting"
            input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, when in
                guard let self else { return }
                guard self.slots.wait(timeout: .now()) == .success else {
                    self.queue.async { [weak self] in
                        guard let self, self.epoch == id else { return }
                        self.fail(AudioFailure("writer_overrun", "写入队列已满，已停止录音并记录缺口"))
                    }
                    return
                }
                do {
                    let copy = try SegmentedWriter.copy(buffer)
                    let now = Date()
                    let uptime = ProcessInfo.processInfo.systemUptime
                    let hostNow = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                    let sampleStart = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil
                    self.queue.async { [weak self] in
                        defer { self?.slots.signal() }
                        guard let self, self.epoch == id else { return }
                        do {
                            if let sampleStart, let previous = self.previousSampleEnd, sampleStart - previous > 0.25 {
                                self.event("frame_gap", "音频帧时间缺口 \(sampleStart - previous) 秒")
                                throw AudioFailure("frame_gap", "检测到音频时间缺口，已停止；请查看运行记录")
                            }
                            let firstSampleAt = sampleStart.map { now.addingTimeInterval($0 - hostNow) } ?? now
                            try writer.append(copy, at: firstSampleAt)
                            self.recordedSeconds = writer.seconds
                            self.lastFrame = now
                            self.lastFrameUptime = uptime
                            if let sampleStart {
                                self.previousSampleEnd = sampleStart + Double(copy.frameLength) / format.sampleRate
                            }
                            self.state = "recording"
                        } catch { self.fail(error) }
                    }
                } catch {
                    self.slots.signal()
                    self.queue.async { [weak self] in
                        guard let self, self.epoch == id else { return }
                        self.fail(AudioFailure("buffer_copy", "音频缓冲复制失败，已停止录音"))
                    }
                }
            }
            audioEngine.prepare()
            try audioEngine.start()
            event("capture_requested", "用户开始录音；等待首批有效写入帧")
        } catch {
            fail(error)
            throw describe(error)
        }
    }

    private func stopCapture(state requestedState: String, reason: String) {
        guard let engine else { return }
        epoch = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.reset()
        self.engine = nil
        recordedSeconds = writer?.seconds ?? recordedSeconds
        do { try writer?.seal(reason: reason, untrusted: requestedState == "error") }
        catch {
            lastError = describe(error).message
            if let sessionID {
                do { try index?.recoverSession(sessionID, reason: "seal_failed") }
                catch { lastError = "封存和索引更新失败；未封存文件需要恢复检查" }
            }
        }
        writer = nil
        state = lastError == nil || requestedState == "error" ? requestedState : "error"
        startedUptime = nil
        do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        catch { lastError = "录音已停止，但系统会话释放报告异常"; state = "error" }
        event(reason, "采集已停止；记录实际时长，不自动重新启麦")
    }

    private func checkHealth() {
        guard let engine else { return }
        if Self.permission() != "granted" { fail(AudioFailure("permission_changed", "麦克风权限变化，录音已停止")); return }
        let age = ProcessInfo.processInfo.systemUptime - (lastFrameUptime ?? startedUptime ?? 0)
        if !engine.isRunning || age > 5 { fail(AudioFailure("frames_stale", "超过 5 秒没有有效写入帧，录音已停止")) }
    }

    private func play(id: String) throws {
        guard engine == nil else { throw AudioFailure("capture_active", "录音期间不能播放，请先停止录音") }
        guard let index else { throw AudioFailure("storage_unavailable", "录音索引不可用") }
        stopPlayback()
        do {
            let url = try index.playableURL(id: id)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            guard player.prepareToPlay(), player.play() else { throw AudioFailure("play_failed", "系统无法播放此录音") }
            self.player = player
            playbackID = id
        } catch {
            stopPlayback()
            throw AudioFailure("play_failed", "播放失败；请检查文件是否损坏或当前是否已解锁")
        }
    }

    private func stopPlayback() {
        let hadPlayback = player != nil
        player?.stop()
        player = nil
        playbackID = nil
        if hadPlayback || engine == nil {
            do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
            catch { lastError = "播放已停止，但系统会话释放报告异常" }
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        queue.async { [weak self] in
            guard let self, self.player === player else { return }
            self.stopPlayback()
            if !flag { self.event("playback_failed", "播放未正常完成") }
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        queue.async { [weak self] in
            guard let self, self.player === player else { return }
            self.stopPlayback()
            self.lastError = "录音解码失败，此文件需要检查"
            self.event("decode_error", "录音文件解码失败")
        }
    }

    private func snapshot() throws -> [String: Any] {
        var snapshot: [String: Any] = [
            "state": state, "permission": Self.permission(), "seconds": recordedSeconds,
            "engineRunning": engine?.isRunning ?? false, "session": sessionID as Any? ?? NSNull(),
            "lastFrame": lastFrame?.timeIntervalSince1970 as Any? ?? NSNull(),
            "lastError": lastError as Any? ?? NSNull(), "playbackId": playbackID as Any? ?? NSNull(),
            "segments": try index?.segments() ?? [], "events": try index?.events() ?? [],
            "nativeVersion": "0.1.0", "requiresManualResume": true,
            "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString
        ]
        snapshot["frameAgeSeconds"] = lastFrameUptime.map { ProcessInfo.processInfo.systemUptime - $0 } as Any? ?? NSNull()
        return snapshot
    }

    private func describe(_ error: Error) -> AudioFailure {
        if let failure = error as? AudioFailure { return failure }
        let raw = error as NSError
        // 不输出文件绝对路径或音频；保留系统 domain/code 便于设备故障定位。
        return AudioFailure("native_\(raw.domain)_\(raw.code)", "音频或存储操作失败（\(raw.domain) / \(raw.code)）")
    }

    private func fail(_ error: Error) {
        let failure = describe(error)
        lastError = failure.message
        stopCapture(state: "error", reason: failure.code)
        state = "error"
        event(failure.code, failure.message)
    }

    private func event(_ code: String, _ detail: String) {
        logger.info("\(code, privacy: .public): \(detail, privacy: .public)")
        do { try index?.event(code, detail) }
        catch {
            lastError = "运行记录写入失败；请检查本地存储"
            if engine != nil { stopCapture(state: "error", reason: "index_log_failed") }
        }
    }
}
