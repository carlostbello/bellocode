import AppKit
import BelloCore
import Testing

@testable import TranscriptKit

/// F13: past the limit the transcript forgets the oldest reasoning duration, not every one at once.
@MainActor
@Suite struct ReasoningDurationTests {
    @Test func theOldestDurationIsEvictedFirst() {
        _ = NSApplication.shared
        let controller = TranscriptController()
        defer { controller.close() }
        let limit = TranscriptController.reasoningDurationLimit
        for index in 0...limit { controller.recordReasoningDuration(Double(index), for: PartID("prt_\(index)")) }
        #expect(controller.reasoningDurations.count == limit)
        #expect(controller.reasoningDurations[PartID("prt_0")] == nil, "the oldest is gone")
        #expect(controller.reasoningDurations[PartID("prt_1")] == 1, "the others keep their time")
        #expect(controller.reasoningDurations[PartID("prt_\(limit)")] == Double(limit))
    }
}
