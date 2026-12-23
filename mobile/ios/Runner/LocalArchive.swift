import CryptoKit
import Foundation
import Security
import SQLite3

typealias Fields = [String: Any]
func clockMS() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
func freshID() -> String { UUID().uuidString.lowercased() }

enum LocalFailure: Error {
  case invalid, storage, full, damaged, busy, denied, ended, large, missing, playback
}

func identifier(_ value: Any?) throws -> String {
  guard let text = value as? String, let uuid = UUID(uuidString: text) else {
    throw LocalFailure.invalid
  }
  return uuid.uuidString.lowercased()
}

enum Vault {
  static func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  static var installation: String {
    let prefs = UserDefaults.standard
    if let id = prefs.string(forKey: "installation") { return id }
    let id = freshID()
    prefs.set(id, forKey: "installation")
    return id
  }

  static func space(_ args: Fields) throws -> String {
    guard let origin = args["origin"] as? String,
          let url = URL(string: origin), url.scheme == "https", url.host != nil,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          url.path.isEmpty || url.path == "/" else { throw LocalFailure.invalid }
    let account = try identifier(args["account"])
    return digest("\(installation)|\(origin)|\(account)")
  }

  static func scope(_ args: Fields) throws -> String {
    try digest(space(args) + "|" + identifier(args["device"]))
  }

  private static func query(_ id: String) -> Fields {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.roomguard.monitor.v1",
     kSecAttrAccount as String: id]
  }

  private static func load(_ id: String) throws -> Data? {
    var request = query(id)
    request[kSecReturnData as String] = true
    var data: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &data)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let value = data as? Data else { throw LocalFailure.storage }
    return value
  }

  private static func save(_ id: String, _ data: Data) throws {
    let request = query(id)
    let values: Fields = [kSecValueData as String: data,
                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    let status = SecItemUpdate(request as CFDictionary, values as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound,
          SecItemAdd(request.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess
    else { throw LocalFailure.storage }
  }

  static func key(_ owner: String, create: Bool) throws -> SymmetricKey {
    let id = "audio." + owner
    if let data = try load(id), data.count == 32 { return SymmetricKey(data: data) }
    guard create else { throw LocalFailure.storage }
    let result = SymmetricKey(size: .bits256)
    try save(id, result.withUnsafeBytes { Data($0) })
    return result
  }

  static func binding(_ args: Fields) throws -> String? {
    guard let data = try load("pair." + space(args)) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func remember(_ args: Fields) throws {
    guard let text = args["binding"] as? String,
          let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Fields,
          let secret = fields["device_key"] as? String, secret.utf8.count == 43
    else { throw LocalFailure.invalid }
    _ = try identifier(fields["device_id"])
    try save("pair." + space(args), Data(text.utf8))
  }

  static func forget(_ args: Fields) throws {
    let request = try query("pair." + space(args))
    let code = SecItemDelete(request as CFDictionary)
    guard code == errSecSuccess || code == errSecItemNotFound else { throw LocalFailure.storage }
  }

  static func pairedOwner(_ args: Fields) throws -> String? {
    guard let text = try binding(args) else { return nil }
    guard let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Fields
    else { throw LocalFailure.denied }
    return try digest(space(args) + "|" + identifier(fields["device_id"]))
  }

  static func verified(_ args: Fields) throws -> String {
    let owner = try scope(args)
    guard try pairedOwner(args) == owner else { throw LocalFailure.denied }
    return owner
  }

  static func roleVersion(_ args: Fields, required: String) throws -> Int {
    guard args["role"] as? String == required, let version = args["role_version"] as? Int,
          version >= 0 else { throw LocalFailure.denied }
    return version
  }

  static func checkCommand(_ args: Fields) throws {
    guard args["remote"] as? Bool == true, let expires = args["expires"] as? Int,
          expires > clockMS() else { throw LocalFailure.ended }
  }

  static func source(_ args: Fields) throws -> String {
    switch args["kind"] as? String {
    case "monitor": return "monitor"
    case "local": return "local"
    case "copy": return try "copy." + identifier(args["source"])
    default: throw LocalFailure.invalid
    }
  }
}

enum AudioBytes {
  static let rate = 16_000
  static let segment = 300 * rate

  // G.711 μ 律。索引始终按输入样本计时，不把压缩长度当成 PCM 字节数。
  static func compress(_ pcm: Data) -> Data {
    var result = Data(capacity: pcm.count / 2)
    pcm.withUnsafeBytes { raw in
      for sample in raw.bindMemory(to: Int16.self) {
        let x = Int(Int16(littleEndian: sample))
        let value = min(abs(x), 32635) + 132
        let exponent = Int.bitWidth - value.leadingZeroBitCount - 8
        let mantissa = (value >> (exponent + 3)) & 15
        let sign = x < 0 ? 128 : 0
        result.append(~UInt8(sign | (exponent << 4) | mantissa))
      }
    }
    return result
  }

  static func expand(_ bytes: Data) -> Data {
    var result = Data(count: bytes.count * 2)
    result.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: Int16.self)
      for (i, byte) in bytes.enumerated() {
        let value = Int(~byte)
        let amount = ((((value & 15) << 3) + 132) << ((value >> 4) & 7)) - 132
        out[i] = Int16(value & 128 == 0 ? amount : -amount).littleEndian
      }
    }
    return result
  }

  static func wav(_ pcm: Data) -> Data {
    var result = Data("RIFF".utf8)
    result.appendNumber(UInt32(pcm.count + 36).littleEndian)
    result.append(Data("WAVEfmt ".utf8))
    result.appendNumber(UInt32(16).littleEndian)
    result.appendNumber(UInt16(1).littleEndian)
    result.appendNumber(UInt16(1).littleEndian)
    result.appendNumber(UInt32(rate).littleEndian)
    result.appendNumber(UInt32(rate * 2).littleEndian)
    result.appendNumber(UInt16(2).littleEndian)
    result.appendNumber(UInt16(16).littleEndian)
    result.append(Data("data".utf8))
    result.appendNumber(UInt32(pcm.count).littleEndian)
    result.append(pcm)
    return result
  }
}

extension Data {
  mutating func appendNumber<T: FixedWidthInteger>(_ value: T) {
    Swift.withUnsafeBytes(of: value) { append(contentsOf: $0) }
  }
}

struct Clip: Codable {
  let id: String
  let session: String
  let group: Int
  let part: Int
  let start: Int
  var samples = 0
  var bytes = 0
  var state = "writing"
  var end: Int { start + (samples + 15) / 16 }
  var fields: Fields {
    ["id": id, "session": session, "group": group, "part": part, "start": start,
     "end": end, "samples": samples, "bytes": bytes, "state": state]
  }
}

// 一个配对一个数据库。索引与密文块一起提交，异常退出后只读取已提交且可认证的块。
final class LocalArchive {
  private let owner: String
  private let key: SymmetricKey
  private var db: OpaquePointer?
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(owner: String) throws {
    self.owner = owner
    let manager = FileManager.default
    let base = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                               appropriateFor: nil, create: true)
    var folder = base.appendingPathComponent("RoomGuard", isDirectory: true)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [
      .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
    ])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
    let path = folder.appendingPathComponent(owner + ".sqlite").path
    key = try Vault.key(owner, create: !manager.fileExists(atPath: path))
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw LocalFailure.storage }
    try sql("PRAGMA foreign_keys=ON")
    try sql("PRAGMA synchronous=FULL")
    try sql("PRAGMA secure_delete=ON")
    try sql("""
      CREATE TABLE IF NOT EXISTS clips(
        id TEXT PRIMARY KEY, source TEXT NOT NULL, start INTEGER NOT NULL,
        end INTEGER NOT NULL, meta BLOB NOT NULL)
      """)
    try sql("CREATE INDEX IF NOT EXISTS by_time ON clips(source,start)")
    try sql("""
      CREATE TABLE IF NOT EXISTS blocks(
        id TEXT NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
        pos INTEGER NOT NULL, body BLOB NOT NULL, PRIMARY KEY(id,pos))
      """)
    try sql("CREATE TABLE IF NOT EXISTS erase_times(command TEXT PRIMARY KEY,completed_ms INTEGER NOT NULL)")
    try sql("CREATE TABLE IF NOT EXISTS erase_log(command TEXT PRIMARY KEY,clip TEXT NOT NULL,version TEXT NOT NULL)")
    try sql("CREATE TABLE IF NOT EXISTS events(id TEXT PRIMARY KEY, body BLOB NOT NULL)")
  }

  deinit { sqlite3_close(db) }

  private func sql(_ text: String, _ values: [Any] = [],
                   row: ((OpaquePointer) throws -> Void)? = nil) throws {
    var pointer: OpaquePointer?
    guard sqlite3_prepare_v2(db, text, -1, &pointer, nil) == SQLITE_OK, let stmt = pointer
    else { throw LocalFailure.storage }
    defer { sqlite3_finalize(stmt) }
    for (index, value) in values.enumerated() {
      let i = Int32(index + 1)
      let code: Int32
      switch value {
      case let n as Int: code = sqlite3_bind_int64(stmt, i, Int64(n))
      case let s as String: code = sqlite3_bind_text(stmt, i, s, -1, Self.transient)
      case let data as Data:
        code = data.withUnsafeBytes {
          sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32($0.count), Self.transient)
        }
      default: throw LocalFailure.invalid
      }
      guard code == SQLITE_OK else { throw LocalFailure.storage }
    }
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_DONE: return
      case SQLITE_ROW: try row?(stmt)
      case SQLITE_FULL: throw LocalFailure.full
      default: throw LocalFailure.storage
      }
    }
  }

  private func blob(_ stmt: OpaquePointer, _ col: Int32) throws -> Data {
    let count = Int(sqlite3_column_bytes(stmt, col))
    guard (28...16100).contains(count), let ptr = sqlite3_column_blob(stmt, col)
    else { throw LocalFailure.damaged }
    return Data(bytes: ptr, count: count)
  }

  private func seal(_ data: Data, _ label: String) throws -> Data {
    let box = try AES.GCM.seal(data, using: key, authenticating: Data((owner + "|" + label).utf8))
    guard let combined = box.combined else { throw LocalFailure.storage }
    return combined
  }

  private func open(_ data: Data, _ label: String) throws -> Data {
    do {
      return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                              authenticating: Data((owner + "|" + label).utf8))
    } catch { throw LocalFailure.damaged }
  }

  private func blockLabel(_ source: String, _ clip: Clip, _ pos: Int) -> String {
    "v1|\(source)|\(clip.session)|\(clip.id)|\(clip.group)|\(clip.part)|\(clip.start)|\(pos)"
  }

  func commit(_ clip: Clip, source: String, compressed: Data, state: String) throws -> Clip {
    var next = clip
    next.state = state
    let data = compressed.isEmpty ? nil : try seal(compressed, blockLabel(source, clip, clip.samples))
    next.samples += compressed.count
    next.bytes += data?.count ?? 0
    guard (1...AudioBytes.segment).contains(next.samples) else { throw LocalFailure.invalid }
    let meta = try seal(JSONEncoder().encode(next), "meta|\(source)|\(clip.id)")
    try sql("BEGIN IMMEDIATE")
    do {
      if clip.samples == 0 {
        try sql("INSERT INTO clips VALUES(?,?,?,?,?)", [clip.id, source, clip.start, next.end, meta])
      } else {
        try sql("UPDATE clips SET end=?,meta=? WHERE id=? AND source=?", [next.end, meta, clip.id, source])
        guard sqlite3_changes(db) == 1 else { throw LocalFailure.storage }
      }
      if let data {
        try sql("INSERT INTO blocks VALUES(?,?,?)", [clip.id, clip.samples, data])
      }
      try sql("COMMIT")
    } catch {
      try? sql("ROLLBACK")
      throw error
    }
    return next
  }

  private func read(_ clip: Clip, _ source: String) throws -> Data {
    var result = Data(capacity: clip.samples)
    var size = 0
    try sql("SELECT pos,body FROM blocks WHERE id=? ORDER BY pos", [clip.id]) { stmt in
      let pos = Int(sqlite3_column_int64(stmt, 0))
      guard pos == result.count else { throw LocalFailure.damaged }
      let ciphertext = try self.blob(stmt, 1)
      size += ciphertext.count
      result.append(try self.open(ciphertext, self.blockLabel(source, clip, pos)))
      guard result.count <= clip.samples else { throw LocalFailure.damaged }
    }
    guard result.count == clip.samples, size == clip.bytes else { throw LocalFailure.damaged }
    return result
  }

  func clips(_ source: String, from: Int, until: Int, id: String? = nil,
             active: Set<String> = []) throws -> [Clip] {
    guard from >= 0, from < until else { throw LocalFailure.invalid }
    var result: [Clip] = []
    let query = "SELECT id,start,end,meta FROM clips WHERE source=? AND start<? AND end>?"
    var params: [Any] = [source, until, from]
    if let id { params.append(id) }
    try sql(query + (id == nil ? "" : " AND id=?") + " ORDER BY start,id", params) { stmt in
      guard let rawID = sqlite3_column_text(stmt, 0) else { throw LocalFailure.damaged }
      let key = String(cString: rawID)
      let meta = try self.open(self.blob(stmt, 3), "meta|\(source)|\(key)")
      var clip = try JSONDecoder().decode(Clip.self, from: meta)
      guard clip.id == key, clip.start == sqlite3_column_int64(stmt, 1),
            clip.end == sqlite3_column_int64(stmt, 2) else { throw LocalFailure.damaged }
      if clip.state == "writing", !active.contains(clip.id) {
        do {
          _ = try self.read(clip, source)
          clip.state = "recovered"
        } catch LocalFailure.damaged { clip.state = "damaged" }
      }
      result.append(clip)
    }
    return result
  }

  func wav(_ args: Fields, single: Bool, active: Set<String> = []) throws -> Data {
    let source = try Vault.source(args)
    let id = try args["id"].map { try identifier($0) }
    guard let from = args["from"] as? Int, let until = args["until"] as? Int,
          !single || (source == "monitor" && id != nil) else {
      throw LocalFailure.invalid
    }
    let rows = try clips(source, from: from, until: until, id: id, active: active)
    var output = Data()
    var cursor = from
    for row in rows where row.end > cursor {
      guard ["tail", "complete", "interrupted", "recovered"].contains(row.state) else {
        throw LocalFailure.damaged
      }
      let left = max(0, cursor - row.start) * 16
      let right = until >= row.end ? row.samples : (until - row.start) * 16
      guard right > left else { continue }
      guard output.count + 2 * (right - left) <= AudioBytes.rate * 2 * 3600 else {
        throw LocalFailure.large
      }
      let compressed = try read(row, source)
      output.append(AudioBytes.expand(compressed.subdata(in: left..<right)))
      cursor = row.end
    }
    guard !output.isEmpty else { throw LocalFailure.missing }
    return AudioBytes.wav(output)
  }

  func latestWrite() throws -> Int? {
    var latest: Int?
    try sql("SELECT max(end) FROM clips WHERE end>start") { stmt in
      if sqlite3_column_type(stmt, 0) != SQLITE_NULL {
        latest = Int(sqlite3_column_int64(stmt, 0))
      }
    }
    return latest
  }

  func usage() throws -> Int64 {
    var size: Int64 = 0
    try sql("SELECT COALESCE(SUM(length(body)),0) FROM blocks", []) { stmt in
      size = sqlite3_column_int64(stmt, 0)
    }
    return size
  }

  func remoteRemove(_ id: String, command: String, version: String, expiry: Int) throws {
    try sql("BEGIN IMMEDIATE")
    do {
      guard expiry > clockMS() else { throw LocalFailure.denied }
      try sql("INSERT INTO erase_log VALUES(?,?,?)", [command, id, version])
      try remove(id, source: "monitor")
      try sql("INSERT INTO erase_times VALUES(?,?)", [command, clockMS()])
      try sql("COMMIT")
    } catch {
      try? sql("ROLLBACK")
      throw error
    }
  }

  func eraseResult(_ id: String, command: String, version: String) throws -> Fields {
    var result = "unknown"
    try sql("""
      SELECT EXISTS(SELECT 1 FROM erase_log WHERE command=? AND clip=? AND version=?),
             EXISTS(SELECT 1 FROM clips WHERE id=? AND source='monitor'),
             EXISTS(SELECT 1 FROM blocks WHERE id=?)
      """, [command, id, version, id, id]) { row in
        let applied = sqlite3_column_int(row, 0) == 1
        let present = sqlite3_column_int(row, 1) == 1
        if applied && !present && sqlite3_column_int(row, 2) == 0 { result = "success" }
        if !applied && present { result = "failed" }
      }
    var receipt: Fields = ["result": result]
    if result == "success" {
      try sql("SELECT completed_ms FROM erase_times WHERE command=?", [command]) { row in
        receipt["completed_ms"] = Int(sqlite3_column_int64(row, 0))
      }
    }
    return receipt
  }

  func remove(_ id: String, source: String) throws {
    try sql("DELETE FROM clips WHERE id=? AND source=?", [id, source])
    guard sqlite3_changes(db) == 1 else { throw LocalFailure.missing }
  }

  func storeEvent(_ event: Fields) throws {
    let id = try identifier(event["id"])
    let body = try seal(JSONSerialization.data(withJSONObject: event), "event|" + id)
    try sql("INSERT INTO events VALUES(?,?)", [id, body])
  }

  func events() throws -> [Fields] {
    var events: [Fields] = []
    try sql("SELECT id,body FROM events ORDER BY rowid LIMIT 50") { stmt in
      guard let rawID = sqlite3_column_text(stmt, 0) else { throw LocalFailure.damaged }
      let body = try self.open(self.blob(stmt, 1), "event|" + String(cString: rawID))
      guard let fields = try JSONSerialization.jsonObject(with: body) as? Fields else {
        throw LocalFailure.damaged
      }
      events.append(fields)
    }
    return events
  }

  func acknowledge(_ ids: [String]) throws {
    guard !ids.isEmpty, ids.count <= 50 else { throw LocalFailure.invalid }
    let markers = Array(repeating: "?", count: ids.count).joined(separator: ",")
    try sql("DELETE FROM events WHERE id IN (" + markers + ")", try ids.map { try identifier($0) })
  }
}

final class SegmentWriter {
  private let archive: LocalArchive
  let source: String
  private let session = freshID()
  private var first: Int?
  private var count = 0
  private var buffer = Data()
  private var clip: Clip?
  private(set) var reliable: Int?
  var currentID: String? { clip?.id }

  init(_ archive: LocalArchive, _ source: String) {
    self.archive = archive
    self.source = source
  }

  func accept(_ pcm: Data, at: Int) throws {
    guard at > 0, pcm.count.isMultiple(of: 2) else { throw LocalFailure.invalid }
    if first == nil { first = at }
    buffer.append(pcm)
    let bytes = AudioBytes.rate * 2
    while buffer.count >= bytes {
      let block = Data(buffer.prefix(bytes))
      try flush(block, end: nil)
      buffer.removeFirst(bytes)
    }
  }

  func finish(interrupted: Bool) throws {
    if clip != nil || !buffer.isEmpty {
      try flush(buffer, end: interrupted ? "interrupted" : "tail")
      buffer = Data()
    }
  }

  private func flush(_ pcm: Data, end: String?) throws {
    guard let first else { return }
    let n = count / AudioBytes.segment
    let current = clip ?? Clip(id: freshID(), session: session, group: n / 12 + 1, part: n % 12 + 1,
                               start: first + count / 16)
    let compressed = AudioBytes.compress(pcm)
    let complete = current.samples + compressed.count == AudioBytes.segment
    let next = try archive.commit(current, source: source, compressed: compressed,
                                  state: complete ? "complete" : end ?? "writing")
    reliable = min(clockMS(), next.end)
    count += compressed.count
    clip = next.state == "writing" ? next : nil
  }
}
