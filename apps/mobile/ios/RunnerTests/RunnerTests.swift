import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
    func testSegmentSplitsBufferAtFiveMinutes() throws {
        let plan = try SegmentPlan(sampleRate: 44_100)
        XCTAssertEqual(plan.frameLimit, 13_230_000)
        XCTAssertEqual(plan.nextCount(available: 4_096, written: plan.frameLimit - 10), 10)
    }

    func testTwelveSegmentsStartANewGroup() {
        XCTAssertEqual(SegmentPlan.group(ordinal: 11), 0)
        XCTAssertEqual(SegmentPlan.group(ordinal: 12), 1)
    }

    func testInvalidInputRateFails() {
        XCTAssertThrowsError(try SegmentPlan(sampleRate: .nan))
        XCTAssertThrowsError(try SegmentPlan(sampleRate: 0))
    }
}
