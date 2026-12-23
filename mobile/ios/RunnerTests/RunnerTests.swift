import Foundation
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testMuLawAndWavePreserveSampleCount() {
    let pcm = Data([0, 0, 255, 127, 0, 128])
    let compressed = AudioBytes.compress(pcm)
    XCTAssertEqual(compressed, Data([0xff, 0x80, 0]))
    let decoded = AudioBytes.expand(compressed)
    XCTAssertEqual(decoded, Data([0, 0, 0x7c, 0x7d, 0x84, 0x82]))
    let wav = AudioBytes.wav(decoded)
    XCTAssertEqual(wav.count, 44 + pcm.count)
    XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8))
    XCTAssertEqual(wav.subdata(in: 24..<28), Data([0x80, 0x3e, 0, 0]))
    XCTAssertEqual(wav.subdata(in: 40..<44), Data([6, 0, 0, 0]))
    XCTAssertEqual(wav.dropFirst(44), decoded)
  }

  func testLiveFramesCarryOnlyNewAudioAndRespectDetach() throws {
    let frames = LiveFrames()
    frames.offer(Data(repeating: 1, count: 3200), at: 900)
    XCTAssertNil(frames.next())
    let pcm = Data(repeating: 2, count: 3200)
    frames.offer(pcm, at: 1000)
    let packet = try XCTUnwrap(frames.next())
    XCTAssertEqual(packet.count, 3224)
    XCTAssertEqual(packet.prefix(4), Data("RG01".utf8))
    XCTAssertEqual(packet.subdata(in: 4..<8), Data([0, 0, 0, 1]))
    XCTAssertEqual(packet.subdata(in: 8..<16), Data([0, 0, 0, 0, 0, 0, 3, 232]))
    XCTAssertEqual(packet.subdata(in: 16..<24), Data([0, 0, 0, 0, 0, 0, 6, 64]))
    XCTAssertEqual(packet.dropFirst(24), pcm)
    frames.offer(pcm, at: 1100)
    frames.detach()
    XCTAssertNil(frames.next())
  }

  func testRolesAndCommandDeadline() throws {
    let scope: Fields = ["role": "monitor", "role_version": 0]
    XCTAssertEqual(try Vault.roleVersion(scope, required: "monitor"), 0)
    XCTAssertThrowsError(try Vault.roleVersion(scope, required: "controller"))
    XCTAssertThrowsError(try Vault.roleVersion(["role": "monitor"], required: "monitor"))
    XCTAssertThrowsError(try Vault.checkCommand(["remote": true]))
    XCTAssertThrowsError(try Vault.checkCommand(["remote": true, "expires": clockMS() - 1]))
    XCTAssertThrowsError(try Vault.checkCommand(["remote": false, "expires": clockMS() + 60000]))
    XCTAssertNoThrow(try Vault.checkCommand(["remote": true, "expires": clockMS() + 60000]))
  }

  func testSourcesAndPartialClip() throws {
    let device = freshID()
    XCTAssertEqual(try Vault.source(["kind": "copy", "source": device]), "copy." + device)
    XCTAssertThrowsError(try Vault.source(["kind": "copy"]))
    XCTAssertThrowsError(try Vault.source([:]))
    var clip = Clip(id: freshID(), session: freshID(), group: 1, part: 1, start: 1000)
    clip.samples = 17
    XCTAssertEqual(clip.end, 1002)
    clip.samples = AudioBytes.segment
    XCTAssertEqual(clip.end, 301000)
  }
}
