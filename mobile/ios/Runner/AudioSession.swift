import AVFoundation
import Foundation

struct Protection {
  let owner: String
  static let names = ["quiet", "protected", "lockAllowed", "locked", "soundAlert"]
  private let defaults = UserDefaults.standard

  init(owner: String) { self.owner = owner }

  func enabled(_ key: String) -> Bool { defaults.bool(forKey: owner + "." + key) }

  func set(_ key: String, _ value: Bool) {
    defaults.set(value, forKey: owner + "." + key)
  }

  func task(_ value: Int?) {
    defaults.set(value, forKey: owner + ".task")
  }

  func settings(active: Bool) -> Fields {
    var values: Fields = [:]
    for name in Self.names { values[name] = enabled(name) }
    if !active { values["unknownSince"] = defaults.object(forKey: owner + ".task") }
    return values
  }

  // 留存建议只影响列表中的提示，清理仍逐段确认和验证。
  func retention(_ source: String, update: Fields? = nil) throws -> [String: Int] {
    let key = owner + ".retention." + Vault.digest(source)
    if let update {
      guard let days = update["days"] as? Int, [0, 7, 30, 90].contains(days),
            let mib = update["mib"] as? Int, [0, 256, 1024, 4096].contains(mib)
      else { throw LocalFailure.invalid }
      defaults.set(["days": days, "mib": mib], forKey: key)
    }
    return defaults.dictionary(forKey: key) as? [String: Int] ?? ["days": 0, "mib": 0]
  }
}

// 20 毫秒窗与 Android 相同，只生成待复核提示。没有任何声音识别结果能改变采集授权。
final class SoundDetector {
  private var peak = 0, sum = 0, count = 0, crossings = 0, previous = 0
  private var impact = 0, high = 0, sustained = 0
  private var floor = 0.025
  private var last: [String: Int] = [:]

  func accept(_ pcm: Data, at: Int) -> [Fields] {
    var result: [Fields] = []
    func emit(_ kind: String, _ when: Int, _ confidence: Double) {
      guard when - (last[kind] ?? -10000) >= 10000 else { return }
      last[kind] = when
      result.append(["id": freshID(), "kind": kind, "at": when, "confidence": min(0.98, confidence)])
    }
    pcm.withUnsafeBytes { raw in
      for (i, sample) in raw.bindMemory(to: Int16.self).enumerated() {
        let x = Int(sample)
        sum += x * x
        peak = max(peak, abs(x))
        if (x < 0) != (previous < 0) { crossings += 1 }
        previous = x
        count += 1
        guard count == 320 else { continue }
        let now = at + i / 16
        let rms = sqrt(Double(sum) / 320) / 32768
        let amplitude = Double(peak) / 32768
        if rms > max(0.38, floor * 3.2) { emit("loud", now, 0.55 + rms * 0.5) }
        if amplitude > 0.73 && rms > 0.04 && amplitude > rms * 3.5 {
          impact = now
          high = 0
          emit("impact", now, 0.48 + amplitude * 0.43)
        }
        if impact > 0 && now - impact <= 500 && crossings > 95 && rms > 0.055 {
          high += 1
          if high >= 3 {
            emit("glass", now, 0.58 + Double(crossings) / 1000)
            impact = 0
          }
        }
        sustained = rms >= 0.14 ? sustained + 1 : 0
        if sustained >= 150 { emit("noise", now, 0.55 + min(0.36, rms)) }
        floor = 0.97 * floor + 0.03 * rms
        count = 0
        peak = 0
        crossings = 0
        sum = 0
      }
    }
    return result
  }
}

final class LiveFrames {
  private var poll: TimeInterval?
  private var pending = Data()
  private var frames: [(TimeInterval, Data)] = []
  private var offset: UInt64 = 0
  private var sequence: UInt32 = 0
  private var first = 0

  func detach() {
    poll = nil
    frames.removeAll()
    pending.removeAll()
  }

  func next() -> Data? {
    let now = ProcessInfo.processInfo.systemUptime
    if let poll, now - poll > 0.5 { detach() }
    poll = now
    while let item = frames.first {
      frames.removeFirst()
      if now - item.0 <= 0.5 { return item.1 }
    }
    return nil
  }

  func offer(_ pcm: Data, at: Int) {
    let now = ProcessInfo.processInfo.systemUptime
    defer { offset += UInt64(pcm.count / 2) }
    guard let poll, now - poll <= 0.5 else { detach(); return }
    if pending.isEmpty { first = at }
    var position = offset - UInt64(pending.count / 2)
    pending.append(pcm)
    while pending.count >= 3200 {
      var data = Data("RG01".utf8)
      sequence &+= 1
      data.appendNumber(sequence.bigEndian)
      data.appendNumber(UInt64(first).bigEndian)
      data.appendNumber(position.bigEndian)
      data.append(pending.prefix(3200))
      pending.removeFirst(3200)
      if frames.count == 5 { frames.removeFirst() }
      frames.append((now, data))
      position += 1600
      first += 100
    }
  }
}

// 采集回调只做重采样和有界交接，不在音频线程触碰文件、Flutter 或网络。
final class Microphone {
  private let engine = AVAudioEngine()
  private var installed = false
  private let capacity = DispatchSemaphore(value: 64)
  private let failure = DispatchSemaphore(value: 1)

  func start(on queue: DispatchQueue, receive: @escaping (Data?, Int) -> Void) throws {
    let session = AVAudioSession.sharedInstance()
    guard session.recordPermission == .granted else { throw LocalFailure.denied }
    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
    try session.setActive(true)
    guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic })
    else { throw LocalFailure.denied }
    try session.setPreferredInput(mic)
    guard session.currentRoute.inputs.first?.portType == .builtInMic else { throw LocalFailure.denied }
    let node = engine.inputNode
    let source = node.outputFormat(forBus: 0)
    guard source.channelCount > 0, source.sampleRate > 0,
          let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                     channels: 1, interleaved: true),
          let converter = AVAudioConverter(from: source, to: target)
    else { throw LocalFailure.invalid }
    node.installTap(onBus: 0, bufferSize: 2048, format: source) { [capacity, failure] input, _ in
      let now = clockMS()
      func fail() {
        if failure.wait(timeout: .now()) == .success {
          queue.async { receive(nil, now) }
        }
      }
      let count = Double(input.frameLength) * target.sampleRate / source.sampleRate
      guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(ceil(count) + 64))
      else { fail(); return }
      var supplied = false
      var error: NSError?
      let status = converter.convert(to: out, error: &error) { _, state in
        if supplied { state.pointee = .noDataNow; return nil }
        supplied = true
        state.pointee = .haveData
        return input
      }
      guard status != .error, error == nil, let bytes = out.int16ChannelData?[0] else {
        fail()
        return
      }
      guard out.frameLength > 0 else { return }
      guard capacity.wait(timeout: .now()) == .success else { fail(); return }
      let data = Data(bytes: bytes, count: Int(out.frameLength) * 2)
      queue.async {
        defer { capacity.signal() }
        receive(data, now)
      }
    }
    installed = true
    engine.prepare()
    try engine.start()
  }

  func close() {
    engine.stop()
    if installed { engine.inputNode.removeTap(onBus: 0); installed = false }
  }
}

final class CaptureTask {
  let owner: String
  let roleVersion: Int
  let session = freshID()
  let kind: String
  let frames = LiveFrames()
  let options: Protection
  private var archive: LocalArchive?
  private var writer: SegmentWriter?
  private var mic: Microphone?
  private var detector = SoundDetector()
  private var issue: String?
  private var writeIssue: String?
  private var silent = false
  private var reliable: Int?
  private var input: Int?
  private var started = clockMS()
  private(set) var active = false
  private(set) var paused = false
  private(set) var alertFailed = false
  var currentID: String? { writer?.currentID }

  init(owner: String, kind: String, roleVersion: Int, archive: LocalArchive?) {
    self.owner = owner
    self.kind = kind
    self.roleVersion = roleVersion
    self.archive = archive
    options = Protection(owner: owner)
    if archive == nil { writeIssue = "failed" }
  }

  func start(queue: DispatchQueue, failed: @escaping () -> Void) throws {
    let device = Microphone()
    mic = device
    do {
      try device.start(on: queue) { [weak self, weak device] pcm, now in
        guard let self, let device, self.active, self.mic === device else { return }
        guard let pcm else { failed(); return }
        let session = AVAudioSession.sharedInstance()
        guard session.recordPermission == .granted,
              session.currentRoute.inputs.first?.portType == .builtInMic else { failed(); return }
        self.accept(pcm, now)
      }
    } catch {
      device.close()
      mic = nil
      throw error
    }
    active = true
    paused = false
    started = clockMS()
    input = nil
    issue = nil
    options.task(started)
    if let archive, writeIssue == nil { writer = SegmentWriter(archive, kind) }
  }

  private func failedWrite(_ error: Error) {
    writeIssue = (error as? LocalFailure) == .full ? "storage_full" : "failed"
    writer = nil
  }

  private func accept(_ pcm: Data, _ now: Int) {
    let first = now - pcm.count / 32
    if let input, first - input > 500 || first + 500 < input {
      seal(interrupted: true)
      if let archive, writeIssue == nil { writer = SegmentWriter(archive, kind) }
      frames.detach()
      detector = SoundDetector()
    }
    input = now
    silent = pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self).allSatisfy { abs(Int($0)) <= 2 } }
    if let writer {
      do {
        try writer.accept(pcm, at: first)
        if let point = writer.reliable, reliable != point {
          reliable = point
          options.task(point)
        }
      } catch { failedWrite(error) }
    }
    guard kind == "monitor" else { return }
    frames.offer(pcm, at: first)
    if options.enabled("soundAlert") {
      for event in detector.accept(pcm, at: first) {
        do {
          guard let archive else { throw LocalFailure.storage }
          try archive.storeEvent(event)
        } catch { alertFailed = true }
      }
    }
  }

  func resetDetector() { detector = SoundDetector() }

  func recover(_ storage: LocalArchive) throws {
    guard active, !paused, issue == nil, writeIssue != nil, mic != nil else {
      throw LocalFailure.denied
    }
    archive = storage
    writer = SegmentWriter(storage, kind)
    started = clockMS()
    writeIssue = nil
  }

  private func seal(interrupted: Bool) {
    if let writer {
      do {
        try writer.finish(interrupted: interrupted)
        reliable = writer.reliable ?? reliable
        self.writer = nil
      } catch { failedWrite(error) }
    }
  }

  func pause() {
    mic?.close()
    mic = nil
    frames.detach()
    paused = true
    issue = "interrupted"
    seal(interrupted: true)
    resetDetector()
  }

  func finish(reason: String?) throws {
    mic?.close()
    mic = nil
    active = false
    paused = false
    frames.detach()
    issue = reason
    seal(interrupted: reason != nil)
    if reason == nil && writeIssue == nil { options.task(nil) }
    if let writeIssue { throw writeIssue == "storage_full" ? LocalFailure.full : LocalFailure.storage }
  }

  var healthIssue: String? {
    guard active else { return nil }
    let session = AVAudioSession.sharedInstance()
    if session.recordPermission != .granted { return "permission_required" }
    if paused { return nil }
    if session.currentRoute.inputs.first?.portType != .builtInMic { return "interrupted" }
    if clockMS() - (input ?? started) > 5000 { return "interrupted" }
    return nil
  }

  var status: Fields {
    func state(_ value: Int?, timeout: Int, ok: String, failed: String) -> String {
      guard active else { return "stopped" }
      if paused { return "unknown" }
      guard let value else { return clockMS() - started > timeout ? failed : "unknown" }
      let age = clockMS() - value
      return age < 0 ? "unknown" : (age > timeout ? failed : ok)
    }
    var result: Fields = [
      "active": active, "mine": true, "session": session, "kind": kind, "silent": silent,
      "stopping": false, "alertFailed": alertFailed,
      "capture": issue ?? state(input, timeout: 5000, ok: "capturing", failed: "interrupted"),
      "writing": writeIssue ?? state(reliable, timeout: 10000, ok: "writing", failed: "failed")
    ]
    result["input"] = input
    if let reliable, reliable <= clockMS() { result["reliable"] = reliable }
    return result
  }
}

final class Receiver {
  let owner: String
  let session: String
  let source: String
  private let archive: LocalArchive?
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let format: AVAudioFormat
  private let queue: DispatchQueue
  private var writer: SegmentWriter?
  private var generation = 0
  private(set) var head = 0
  private(set) var copyFailed = false
  private var outstanding = 0
  private var lastFrame: TimeInterval?
  var currentID: String? { writer?.currentID }

  init(owner: String, session: String, source: String, archive: LocalArchive?,
       recording: Bool, queue: DispatchQueue) throws {
    self.owner = owner
    self.session = session
    self.source = "copy." + source
    self.archive = archive
    self.queue = queue
    guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
    else { throw LocalFailure.playback }
    self.format = format
    let audio = AVAudioSession.sharedInstance()
    if !recording {
      try audio.setCategory(.playback, mode: .default)
      try audio.setActive(true)
    }
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    engine.prepare()
    try engine.start()
    player.play()
  }

  func receive(_ pcm: Data, at: Int, save: Bool, gap: Bool) throws {
    guard pcm.count >= 2, pcm.count <= 3200, pcm.count.isMultiple(of: 2), at > 0
    else { throw LocalFailure.invalid }
    let now = ProcessInfo.processInfo.systemUptime
    let discontinuity = gap || lastFrame.map { now - $0 > 0.65 } == true
    lastFrame = now
    do {
      if discontinuity || !save { try seal(interrupted: discontinuity) }
      if save && !copyFailed {
        guard let archive else { throw LocalFailure.storage }
        if writer == nil { writer = SegmentWriter(archive, source) }
        try writer?.accept(pcm, at: at)
      }
    } catch { writer = nil; copyFailed = true }
    let samples = pcm.count / 2
    guard engine.isRunning, player.isPlaying, outstanding + samples <= 16000,
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples)),
          let floats = buffer.floatChannelData?[0]
    else { throw LocalFailure.playback }
    buffer.frameLength = AVAudioFrameCount(samples)
    pcm.withUnsafeBytes { raw in
      for (i, value) in raw.bindMemory(to: Int16.self).enumerated() {
        floats[i] = Float(value) / 32768
      }
    }
    outstanding += samples
    let current = generation
    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] type in
      guard type == .dataPlayedBack else { return }
      self?.queue.async { [weak self] in
        guard let self, self.generation == current, self.engine.isRunning, self.player.isPlaying else { return }
        self.outstanding -= samples
        self.head += samples
      }
    }
  }

  func seal(interrupted: Bool = false) throws {
    defer { writer = nil }
    do { try writer?.finish(interrupted: interrupted) }
    catch { copyFailed = true; throw error }
  }

  func close(interrupted: Bool) throws {
    generation += 1
    player.stop()
    engine.stop()
    try seal(interrupted: interrupted)
  }
}
