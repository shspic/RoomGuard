import Foundation

func require(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() { fatalError(message) }
}

let plan = try SegmentPlan(sampleRate: 48_000)
require(plan.frameLimit == 14_400_000, "五分钟帧边界错误")
require(plan.nextCount(available: 4_096, written: plan.frameLimit - 2_048) == 2_048, "跨片缓冲必须精确切开")
require(plan.nextCount(available: 4_096, written: plan.frameLimit) == 0, "完整片段不得超写")
require(SegmentPlan.group(ordinal: 11) == 0 && SegmentPlan.group(ordinal: 12) == 1, "每组应容纳十二片")
do {
    _ = try SegmentPlan(sampleRate: 0)
    fatalError("无效采样率必须拒绝")
} catch is AudioFailure {}
print("原生分段策略 5 项检查通过；此检查不采集音频，不代表真机验证。")
