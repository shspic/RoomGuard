import Foundation

struct SegmentPlan {
    static let seconds = 300.0
    static let segmentsPerGroup = 12
    let sampleRate: Double

    init(sampleRate: Double) throws {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 192_000 else {
            throw AudioFailure("format", "当前输入采样率不受支持")
        }
        self.sampleRate = sampleRate
    }

    var frameLimit: Int64 { Int64((sampleRate * Self.seconds).rounded()) }

    func nextCount(available: Int, written: Int64) -> Int {
        max(0, min(available, Int(frameLimit - written)))
    }

    static func group(ordinal: Int) -> Int { ordinal / segmentsPerGroup }
}

struct AudioFailure: LocalizedError {
    let code: String
    let message: String
    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
    var errorDescription: String? { message }
}
