import AVFoundation
import Flutter
import LocalAuthentication
import UIKit
import UniformTypeIdentifiers
import UserNotifications

private func channelError(_ error: Error) -> FlutterError {
  let code: String
  let message: String
  switch error as? LocalFailure {
  case .busy: (code, message) = ("state", "请回到前台，结束冲突的音频任务后重试。")
  case .denied: (code, message) = ("lock", "请核对当前配对、本机授权和管理锁。")
  case .ended: (code, message) = ("ended", "本次会话已结束或已更换。")
  case .damaged: (code, message) = ("archive", "片段损坏或尚未封存，不能确认为可听覆盖。")
  case .missing: (code, message) = ("archive", "所选范围内没有可读取的片段。")
  case .large: (code, message) = ("archive", "本次实录超过一小时，请分段回放或导出。")
  case .full: (code, message) = ("storage_full", "空间不足，请核对已存片段和最后写入时刻。")
  case .playback: (code, message) = ("playback", "播放器已中断，请核对音频设备后重新收听。")
  case .invalid: (code, message) = ("invalid", "设备、会话或录音参数无效，请刷新后重试。")
  default: (code, message) = ("storage", "本机操作未成功，请核对系统权限、可用空间及录音。")
  }
  return FlutterError(code: code, message: message, details: nil)
}

private func reply(_ result: @escaping FlutterResult, _ value: Any? = nil) {
  DispatchQueue.main.async { result(value) }
}

private enum Purpose: Equatable {
  case delete(String, String)
  case settings, retention, stop(String), eraseConsent, other
}

private struct Proof {
  let owner: String
  let purpose: Purpose
  let expiry: TimeInterval
}

private struct Destination {
  let owner: String
  let source: String
  let id: String?
  let from: Int?
  let until: Int?
  let folder: URL
  let expiry: TimeInterval

  init(args: Fields, folder: URL) throws {
    owner = try Vault.verified(args)
    source = try Vault.source(args)
    id = args["id"] as? String
    from = args["from"] as? Int
    until = args["until"] as? Int
    self.folder = folder
    expiry = ProcessInfo.processInfo.systemUptime + 60
  }

  func matches(_ args: Fields) throws -> Bool {
    let requested = try Destination(args: args, folder: folder)
    return owner == requested.owner && source == requested.source && id == requested.id
      && from == requested.from && until == requested.until && ProcessInfo.processInfo.systemUptime < expiry
  }
}

final class LocalBridge: NSObject, UNUserNotificationCenterDelegate, UIDocumentPickerDelegate, AVAudioPlayerDelegate {
  private static let noticeID = "roomguard.recording"
  private static let actionID = "roomguard.stop"
  private let messages = UNUserNotificationCenter.current()
  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "com.roomguard.monitor.capture", qos: .userInitiated)
  private let decoder = DispatchQueue(label: "com.roomguard.monitor.archive", qos: .userInitiated)
  private var watch: DispatchSourceTimer?
  private var capture: CaptureTask?
  private var unpairedSession: String?
  private var receiver: Receiver?
  private var player: AVAudioPlayer?
  private var erasePermit: (String, Int)?
  private var archiveReads = 0
  private var playerID: String?
  private var playerOwner: String?
  private var playbackError = false
  private var version = 0
  private var proof: Proof?
  private var destination: Destination?
  private var visible = false
  private var notice: String?
  // 仅在主线程使用以下系统对话框状态。
  private var requesting = false
  private var activation = 0
  private var signing = false
  private var picking: (Fields, FlutterResult)?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "com.roomguard.monitor/local", binaryMessenger: messenger)
    super.init()
    visible = UIApplication.shared.applicationState == .active
    let stop = UNNotificationAction(identifier: Self.actionID, title: "停止本机录音", options: [.destructive])
    let category = UNNotificationCategory(identifier: Self.noticeID, actions: [stop],
                                          intentIdentifiers: [], options: [])
    messages.setNotificationCategories([category])
    messages.delegate = self
    clearNotice()
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(deactivate(_:)), name: UIScene.willDeactivateNotification, object: nil)
    center.addObserver(self, selector: #selector(activate(_:)), name: UIScene.didActivateNotification, object: nil)
    center.addObserver(self, selector: #selector(interrupted(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
    center.addObserver(self, selector: #selector(servicesReset(_:)),
                       name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(channelError(LocalFailure.ended)); return }
      self.dispatch(call, result)
    }
  }

  @objc private func activate(_ notification: Notification) { queue.async { self.visible = true } }

  @objc private func deactivate(_ notification: Notification) {
    activation += 1
    queue.async {
      self.visible = false
      self.proof = nil
      self.stopPlayback()
      try? self.endReceiver(interrupted: true)
    }
  }

  @objc private func servicesReset(_ notification: Notification) {
    queue.async {
      self.stopPlayback()
      try? self.endReceiver(interrupted: true)
      try? self.stop(reason: "interrupted")
    }
  }

  @objc private func interrupted(_ notification: Notification) {
    guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
    queue.async {
      if type == .began {
        self.stopPlayback()
        try? self.endReceiver(interrupted: true)
        if let task = self.capture, task.active {
          task.pause()
          self.updateNotice(task)
        }
      } else if type == .ended, let task = self.capture, task.active, task.paused {
        // 系统允许恢复且原采集对象仍有效才恢复。停用、失权或新进程都不经过这里开麦。
        guard AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume),
              AVAudioSession.sharedInstance().recordPermission == .granted
        else { try? self.stop(reason: "interrupted"); return }
        do { try self.openDevice(task) }
        catch { try? self.stop(reason: "interrupted") }
      }
    }
  }

  private func dispatch(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? Fields ?? [:]
    switch call.method {
    case "settings":
      guard let url = URL(string: UIApplication.openSettingsURLString) else {
        result(channelError(LocalFailure.invalid))
        return
      }
      UIApplication.shared.open(url)
      result(nil)
    case "start": requestAccess(args, result)
    case "authenticate": authenticate(args, result)
    case "pickExport": chooseFolder(args, result)
    default:
      let foreground = UIApplication.shared.applicationState == .active
      queue.async {
        do {
          if ["play", "export", "readRange"].contains(call.method) {
            guard foreground else { throw LocalFailure.busy }
            try self.render(call.method, args, result)
          } else {
            let response = try self.handle(call, args)
            reply(result, response)
          }
        } catch { reply(result, channelError(error)) }
      }
    }
  }

  private func requestAccess(_ args: Fields, _ result: @escaping FlutterResult) {
    guard !requesting, UIApplication.shared.applicationState == .active,
          args["remote"] as? Bool != true,
          let kind = args["kind"] as? String, ["monitor", "local"].contains(kind),
          let roleVersion = try? Vault.roleVersion(args, required: kind == "local" ? "controller" : "monitor")
    else {
      result(channelError(LocalFailure.busy))
      return
    }
    requesting = true
    let originalActivation = activation
    let audio = AVAudioSession.sharedInstance()
    let initial = audio.recordPermission
    let completion: (Bool) -> Void = { allowed in
      guard allowed else {
        DispatchQueue.main.async {
          self.requesting = false
          result(FlutterError(code: "permission", message: "未获得麦克风权限，请在系统设置核对。", details: nil))
        }
        return
      }
      self.messages.getNotificationSettings { before in
        self.messages.requestAuthorization(options: [.alert]) { granted, _ in
          self.messages.getNotificationSettings { settings in
            DispatchQueue.main.async {
              self.requesting = false
              guard granted, settings.notificationCenterSetting == .enabled else {
                result(FlutterError(code: "notification", message: "请允许通知中心显示录音与停止入口。", details: nil))
                return
              }
              guard initial == .granted, before.authorizationStatus == .authorized else {
                result(FlutterError(code: "permission", message: "已授权，请回到本机再次确认开始录音。", details: nil))
                return
              }
              guard self.activation == originalActivation, UIApplication.shared.applicationState == .active else {
                result(channelError(LocalFailure.busy))
                return
              }
              self.queue.async {
                do {
                  let owner = try Vault.verified(args)
                  guard self.visible, self.capture?.active != true, self.player == nil,
                        !Protection(owner: owner).enabled("locked"),
                        self.receiver == nil || (kind == "local" && self.receiver?.owner == owner)
                  else { throw LocalFailure.busy }
                  let task = CaptureTask(owner: owner, kind: kind, roleVersion: roleVersion,
                                         archive: try? LocalArchive(owner: owner))
                  self.capture = task
                  try self.openDevice(task)
                  self.startWatch()
                  reply(result)
                } catch {
                  self.releaseIfIdle()
                  reply(result, channelError(error))
                }
              }
            }
          }
        }
      }
    }
    if initial == .undetermined { audio.requestRecordPermission(completion) }
    else { completion(initial == .granted) }
  }

  private func openDevice(_ task: CaptureTask) throws {
    try task.start(queue: queue) { [weak self, weak task] in
      guard let self, let task, self.capture === task else { return }
      try? self.stop(reason: "interrupted")
    }
    updateNotice(task)
  }

  private func startWatch() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self, let task = self.capture, task.active else { return }
      if let issue = task.healthIssue {
        try? self.stop(reason: issue)
        return
      }
      self.updateNotice(task)
    }
    watch = timer
    timer.resume()
  }

  private func clearNotice() {
    messages.removePendingNotificationRequests(withIdentifiers: [Self.noticeID])
    messages.removeDeliveredNotifications(withIdentifiers: [Self.noticeID])
    notice = nil
  }

  private func updateNotice(_ task: CaptureTask) {
    let body: String
    let status = task.status
    if task.paused { body = "系统中断，当前未采集。可在这里停止会话。" }
    else if ["failed", "storage_full"].contains(status["writing"] as? String ?? "") {
      body = "存档中断，请核对空间及录音。"
    } else if status["writing"] as? String == "writing" { body = "本机正在录音，展开通知可停止。" }
    else { body = "正在启动，请核对输入和写入。" }
    if notice == body { return }
    notice = body
    let content = UNMutableNotificationContent()
    content.title = "RoomGuard · 本机麦克风"
    content.body = body
    content.categoryIdentifier = Self.noticeID
    content.userInfo = ["session": task.session]
    let request = UNNotificationRequest(identifier: Self.noticeID, content: content, trigger: nil)
    messages.add(request) { [weak self, weak task] error in
      guard let self, let task, error != nil else { return }
      self.queue.async {
        if self.capture === task { try? self.stop(reason: "permission_required") }
      }
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    queue.async {
      let quiet = self.capture?.options.enabled("quiet") == true
      completionHandler(quiet ? [.list] : [.list, .banner])
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                              withCompletionHandler completionHandler: @escaping () -> Void) {
    let session = response.notification.request.content.userInfo["session"] as? String
    queue.async {
      if response.actionIdentifier == Self.actionID, let session, self.capture?.session == session {
        try? self.stop(reason: nil)
      }
      completionHandler()
    }
  }

  private func releaseIfIdle() {
    if capture?.active != true && player == nil && receiver == nil {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  private func stop(reason: String?) throws {
    guard let capture, capture.active else { return }
    watch?.cancel()
    watch = nil
    clearNotice()
    defer { releaseIfIdle() }
    try capture.finish(reason: reason)
  }

  private func authenticate(_ args: Fields, _ result: @escaping FlutterResult) {
    guard UIApplication.shared.applicationState == .active, !signing,
          let reason = args["reason"] as? String, !reason.isEmpty else {
      result(channelError(LocalFailure.busy))
      return
    }
    signing = true
    queue.async {
      self.proof = nil
      let stopping = reason == "停止本机录音"
      let task = self.capture
      let owner = stopping ? task?.owner : (try? Vault.verified(args))
      let purpose: Purpose
      switch reason {
      case "删除录音":
        guard let source = try? Vault.source(args), let id = try? identifier(args["id"]) else {
          DispatchQueue.main.async { self.signing = false; result(false) }
          return
        }
        purpose = .delete(source, id)
      case "更改本机保护设置": purpose = .settings
      case "允许主控逐段删除": purpose = .eraseConsent
      case "更改留存建议": purpose = .retention
      case "停止本机录音", "解除配对", "切换到主控", "切换到监测端":
        purpose = .stop(task?.session ?? "")
      default: purpose = .other
      }
      DispatchQueue.main.async {
        guard let owner else { self.signing = false; result(false); return }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
          self.signing = false
          result(FlutterError(code: "lock", message: "请先在系统设置中设置设备口令。", details: nil))
          return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
          DispatchQueue.main.async {
            self.signing = false
            self.queue.async {
              guard ok, !stopping || (task === self.capture && task?.active == true) else {
                reply(result, false)
                return
              }
              self.proof = Proof(owner: owner, purpose: purpose,
                                 expiry: ProcessInfo.processInfo.systemUptime + 30)
              reply(result, true)
            }
          }
        }
      }
    }
  }

  private func consume(_ owner: String, _ purpose: Purpose) throws {
    defer { proof = nil }
    guard let proof, proof.owner == owner, proof.purpose == purpose,
          proof.expiry > ProcessInfo.processInfo.systemUptime else { throw LocalFailure.denied }
  }

  private func options(_ args: Fields) throws {
    let owner = try Vault.verified(args)
    let options = Protection(owner: owner)
    let names = Protection.names.filter { args[$0] is Bool }
    guard names.count == 1, let name = names.first, let value = args[name] as? Bool
    else { throw LocalFailure.invalid }
    if args["remote"] as? Bool == true {
      _ = try activeMonitor(args, command: true)
      guard name == "locked", value, options.enabled("lockAllowed") else { throw LocalFailure.denied }
    } else {
      guard visible, !options.enabled("locked") || (name == "locked" && !value)
      else { throw LocalFailure.denied }
      if options.enabled("protected") || ["locked", "protected", "lockAllowed"].contains(name) {
        try consume(owner, .settings)
      }
    }
    options.set(name, value)
    if name == "soundAlert", capture?.owner == owner { capture?.resetDetector() }
    if name == "locked", value {
      destination = nil
      stopPlayback()
      try? endReceiver(interrupted: true)
    }
  }

  private func activeMonitor(_ args: Fields, command: Bool = false) throws -> CaptureTask {
    guard let capture, capture.active, capture.kind == "monitor",
          capture.session != unpairedSession,
          try Vault.roleVersion(args, required: "monitor") == capture.roleVersion,
          try Vault.scope(args) == capture.owner, args["session"] as? String == capture.session
    else { throw LocalFailure.ended }
    if command {
      _ = try Vault.verified(args)
      try Vault.checkCommand(args)
    }
    return capture
  }

  private var writing: Set<String> {
    Set([capture?.currentID, receiver?.currentID].compactMap { $0 })
  }

  private func handle(_ call: FlutterMethodCall, _ args: Fields) throws -> Any? {
    switch call.method {
    case "origin": return UserDefaults.standard.string(forKey: "origin")
    case "saveOrigin":
      guard let value = call.arguments as? String,
            let url = URL(string: value), url.scheme == "https", url.host != nil,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.path.isEmpty || url.path == "/" else { throw LocalFailure.invalid }
      UserDefaults.standard.set(value, forKey: "origin")
    case "installation": return Vault.installation
    case "binding": return try Vault.binding(args)
    case "remember": try Vault.remember(args)
    case "forget":
      proof = nil
      destination = nil
      stopPlayback()
      try? endReceiver(interrupted: true)
      if let task = capture, task.active, try Vault.pairedOwner(args) == task.owner {
        // 解绑撤销传输权。本机主动开启的录音仍由持机人和系统停止。
        unpairedSession = task.session
        task.frames.detach()
      }
      try Vault.forget(args)
    case "status":
      let active = capture?.active == true
      var fields: Fields = ["active": active, "mine": false,
                            "stopProtected": active && capture?.options.enabled("protected") == true]
      guard let owner = try? Vault.verified(args) else { return fields }
      if let capture, capture.owner == owner {
        fields.merge(capture.status) { _, new in new }
      } else if !active { fields["capture"] = "stopped"; fields["writing"] = "stopped" }
      fields.merge(Protection(owner: owner).settings(active: active && capture?.owner == owner)) { _, new in new }
      if receiver?.owner == owner {
        fields["head"] = receiver?.head
        fields["copyFailed"] = receiver?.copyFailed
        fields["listening"] = receiver?.session
      }
      if playerOwner == owner {
        fields["playing"] = playerID
        fields["playbackError"] = playbackError
      }
      return fields
    case "options": try options(args)
    case "stop":
      if args["remote"] as? Bool == true {
        _ = try activeMonitor(args, command: true)
      } else if let capture, capture.active {
        if let session = args["session"] as? String, session != capture.session { throw LocalFailure.ended }
        if capture.options.enabled("protected") { try consume(capture.owner, .stop(capture.session)) }
      }
      try stop(reason: nil)
    case "recover":
      let task = try activeMonitor(args, command: true)
      let storage = try LocalArchive(owner: task.owner)
      try Vault.checkCommand(args)
      try task.recover(storage)
    case "mediaRead":
      let task = try activeMonitor(args)
      if let bytes = task.frames.next() { return FlutterStandardTypedData(bytes: bytes) }
    case "mediaDetach":
      if args["session"] as? String == capture?.session { capture?.frames.detach() }
    case "events", "eventsAck":
      let archive = try LocalArchive(owner: Vault.verified(args))
      if call.method == "events" { return try archive.events() }
      guard let ids = args["ids"] as? [String] else { throw LocalFailure.invalid }
      try archive.acknowledge(ids)
    case "listenStart":
      let owner = try Vault.verified(args)
      let roleVersion = try Vault.roleVersion(args, required: args["role"] as? String == "listener" ? "listener" : "controller")
      guard visible, receiver == nil, player == nil, !Protection(owner: owner).enabled("locked"),
            capture?.active != true || (capture?.owner == owner && capture?.kind == "local"
                                      && capture?.roleVersion == roleVersion)
      else { throw LocalFailure.busy }
      do {
        receiver = try Receiver(owner: owner, session: identifier(args["session"]),
                                source: identifier(args["source"]), archive: try? LocalArchive(owner: owner),
                                recording: capture?.active == true, queue: queue)
      } catch { releaseIfIdle(); throw error }
    case "listenData", "listenEnd", "saveEnd":
      guard let receiver, receiver.owner == (try Vault.scope(args)),
            receiver.session == args["session"] as? String else {
        if call.method == "listenData" { throw LocalFailure.ended }
        return nil
      }
      let gap = args["gap"] as? Bool == true
      if call.method == "listenEnd" { try endReceiver(interrupted: gap) }
      else if call.method == "saveEnd" { try receiver.seal(interrupted: gap) }
      else {
        guard visible, let pcm = args["pcm"] as? FlutterStandardTypedData,
              let at = args["at"] as? Int, abs(Double(at) - Double(clockMS())) <= 10000
        else { throw LocalFailure.invalid }
        try receiver.receive(pcm.data, at: at, save: args["save"] as? Bool == true, gap: gap)
      }
    case "stopPlayback": stopPlayback()
    case "retention", "setRetention":
      let owner = try Vault.verified(args)
      let options = Protection(owner: owner)
      let source = try Vault.source(args)
      guard visible, !options.enabled("locked") else { throw LocalFailure.denied }
      if call.method == "retention" { return try options.retention(source) }
      if options.enabled("protected") { try consume(owner, .retention) }
      _ = try options.retention(source, update: args)
    case "fleetStorage":
      let archive = try LocalArchive(owner: Vault.verified(args))
      let disk = try FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
      guard let capacity = (disk[.systemSize] as? NSNumber)?.int64Value,
            let available = (disk[.systemFreeSize] as? NSNumber)?.int64Value,
            capacity > 0, available >= 0, available <= capacity else { throw LocalFailure.invalid }
      var storage: Fields = ["capacity": capacity, "available": available, "used": capacity - available,
                             "recordings": try archive.usage()]
      storage["last_write_ms"] = try archive.latestWrite()
      return storage
    case "allowErase":
      erasePermit = nil
      if args["allow"] as? Bool == true {
        let owner = try Vault.verified(args)
        guard visible, !Protection(owner: owner).enabled("locked") else { throw LocalFailure.denied }
        try consume(owner, .eraseConsent)
        erasePermit = (owner, try Vault.roleVersion(args, required: "monitor"))
      }
    case "eraseResult":
      let owner = try Vault.verified(args)
      guard visible, !Protection(owner: owner).enabled("locked"),
            let version = args["version"] as? String else { throw LocalFailure.denied }
      return try LocalArchive(owner: owner).eraseResult(identifier(args["clip"]),
            command: identifier(args["command"]), version: version)
    case "remoteErase":
      let owner = try Vault.verified(args)
      let id = try identifier(args["id"])
      guard visible, !Protection(owner: owner).enabled("locked"), !writing.contains(id),
            player == nil, destination == nil, archiveReads == 0,
            let permit = erasePermit, permit.0 == owner,
            try Vault.roleVersion(args, required: "monitor") == permit.1,
            let start = args["start"] as? Int, start > 0, start < Int.max,
            let expiry = args["expires"] as? Int else { throw LocalFailure.denied }
      let archive = try LocalArchive(owner: owner)
      guard let clip = try archive.clips("monitor", from: start, until: start + 1, id: id, active: writing).first,
            clip.session == args["session"] as? String, let version = args["version"] as? String,
            clip.start == start, clip.end == args["end"] as? Int, clip.bytes == args["bytes"] as? Int,
            clip.samples == args["samples"] as? Int, clip.state == args["state"] as? String,
            !["writing","damaged"].contains(clip.state), expiry > clockMS() else { throw LocalFailure.denied }
      let command = try identifier(args["command"])
      try archive.remoteRemove(id, command: command, version: version, expiry: expiry)
      return try archive.eraseResult(id, command: command, version: version) == "success"
    case "clips", "delete":
      let owner = try Vault.verified(args)
      let source = try Vault.source(args)
      guard visible, !Protection(owner: owner).enabled("locked") else { throw LocalFailure.denied }
      let archive = try LocalArchive(owner: owner)
      if call.method == "clips" {
        guard let from = args["from"] as? Int, let until = args["until"] as? Int
        else { throw LocalFailure.invalid }
        return try archive.clips(source, from: from, until: until, active: writing).reversed().map { $0.fields }
      }
      let id = try identifier(args["id"])
      guard !writing.contains(id) else { throw LocalFailure.busy }
      try consume(owner, .delete(source, id))
      stopPlayback()
      try archive.remove(id, source: source)
    default: return FlutterMethodNotImplemented
    }
    return nil
  }

  private func endReceiver(interrupted: Bool) throws {
    guard let current = receiver else { return }
    receiver = nil
    defer { releaseIfIdle() }
    try current.close(interrupted: interrupted)
  }

  private func chooseFolder(_ args: Fields, _ result: @escaping FlutterResult) {
    guard picking == nil, UIApplication.shared.applicationState == .active,
          let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
          var root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
    else { result(channelError(LocalFailure.busy)); return }
    while let child = root.presentedViewController { root = child }
    queue.async { self.destination = nil }
    picking = (args, result)
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    picker.delegate = self
    root.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    picking?.1(false)
    picking = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let (args, result) = picking else { return }
    picking = nil
    guard let folder = urls.first, folder.isFileURL else { result(false); return }
    queue.async {
      do {
        self.destination = try Destination(args: args, folder: folder)
        reply(result, true)
      } catch { reply(result, channelError(error)) }
    }
  }

  private func render(_ method: String, _ args: Fields, _ result: @escaping FlutterResult) throws {
    let owner = try Vault.verified(args)
    guard visible, !Protection(owner: owner).enabled("locked") else { throw LocalFailure.denied }
    if method == "readRange" { _ = try Vault.roleVersion(args, required: "monitor") }
    var folder: URL?
    if method == "export" {
      defer { destination = nil }
      guard let destination, try destination.matches(args) else { throw LocalFailure.denied }
      folder = destination.folder
    }
    stopPlayback()
    let request = version
    let active = writing
    let target = folder
    archiveReads += 1
    decoder.async {
      defer { self.queue.async { self.archiveReads -= 1 } }
      do {
        let data: Data
        if let received = args["received"] as? FlutterStandardTypedData {
          guard let role = args["role"] as? String, ["controller","listener"].contains(role),
                args["kind"] as? String == "copy", method != "readRange",
                (46...9600044).contains(received.data.count), received.data.count.isMultiple(of: 2)
          else { throw LocalFailure.denied }
          data = received.data
        } else {
          data = try LocalArchive(owner: owner).wav(args, single: method == "readRange", active: active)
        }
        self.queue.async {
          do {
            guard self.visible, self.version == request, try Vault.verified(args) == owner,
                  !Protection(owner: owner).enabled("locked") else { throw LocalFailure.ended }
            if method == "readRange" {
              reply(result, FlutterStandardTypedData(bytes: data))
            } else if let target {
              let file = target.appendingPathComponent("RoomGuard-\(clockMS())-\(freshID().prefix(8)).wav")
              self.archiveReads += 1
              self.decoder.async {
                defer { self.queue.async { self.archiveReads -= 1 } }
                guard target.startAccessingSecurityScopedResource() else {
                  reply(result, channelError(LocalFailure.denied))
                  return
                }
                defer { target.stopAccessingSecurityScopedResource() }
                do {
                  try data.write(to: file, options: .withoutOverwriting)
                  reply(result)
                } catch { reply(result, channelError(error)) }
              }
            } else {
              guard self.capture?.active != true, self.receiver == nil else { throw LocalFailure.busy }
              let audio = AVAudioSession.sharedInstance()
              try audio.setCategory(.playback, mode: .default)
              try audio.setActive(true)
              let player = try AVAudioPlayer(data: data)
              player.delegate = self
              guard player.prepareToPlay(), player.play() else { throw LocalFailure.playback }
              self.player = player
              self.playerOwner = owner
              self.playerID = args["id"] as? String ?? "range"
              reply(result)
            }
          } catch {
            self.releaseIfIdle()
            reply(result, channelError(error))
          }
        }
      } catch { reply(result, channelError(error)) }
    }
  }

  private func stopPlayback(failed: Bool = false) {
    version += 1
    player?.stop()
    player = nil
    playerID = nil
    playbackError = failed
    releaseIfIdle()
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    queue.async { if self.player === player { self.stopPlayback(failed: !flag) } }
  }

  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    queue.async { if self.player === player { self.stopPlayback(failed: true) } }
  }
}
