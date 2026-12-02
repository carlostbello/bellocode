import BelloCore
import Foundation
import MockOpenCode
import OpenCodeKit
import Testing

@testable import Engine

// 1.0.3 fix round, workstream W1: the app's own wakes respect Stop and the interrupt hold (F04), and agents cannot
// drive a thread or a scheduled run broader than their own permission mode (F05, F09).

@Suite("Wake hold and permission ceiling", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct ThreadAccessTests {
    typealias Fixture = ExtrasToolTests.Fixture

    private static let holdRecord: OpenCodeKit.JSONValue = [
        "by": "ses_caller", "byTitle": "Caller", "reason": "rebasing the same branch", "at": 1, "requested": "stop", "actual": "stopped",
        "held": true,
    ]

    private func hold(_ fixture: Fixture, _ id: SessionID) async throws {
        try await fixture.harness.client.updateSession(id.rawValue, SessionUpdateRequest(metadata: ["bellocode_interrupt": Self.holdRecord]))
    }

    // MARK: F04

    @Test func theHoldComesFromTheInterruptRecordOrAStoppedLastRun() {
        let base = Session(id: SessionID("ses_1"), projectID: ProjectID("p"), directory: "/p", created: .now, updated: .now)
        #expect(WakeHold.of(base) == nil)
        var stopped = base
        stopped.busySince = Timestamp(milliseconds: 10)
        stopped.idleAt = Timestamp(milliseconds: 20)
        stopped.outcome = .interrupted
        #expect(WakeHold.of(stopped) == .stopped)
        var done = stopped
        done.outcome = .succeeded
        #expect(WakeHold.of(done) == nil)
        var held = base
        held.metadata = RawJSON(#"{"bellocode_interrupt":{"by":"ses_c","reason":"r","at":1,"requested":"stop","actual":"stopped","held":true}}"#)
        #expect(WakeHold.of(held).map { if case .interrupted = $0 { true } else { false } } == true)
        var released = base
        released.metadata = RawJSON(#"{"bellocode_interrupt":{"by":"ses_c","reason":"r","at":1,"requested":"stop","actual":"stopped","held":false}}"#)
        #expect(WakeHold.of(released) == nil)
    }

    /// A merge-request wake into a thread another agent stopped is posted without starting a run, so the queue opencode
    /// parked stays held; a thread that is not held is woken as before.
    @Test func aMergeRequestWakeNeverResumesAHeldThread() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let held = try await engine.createThread(in: "/tmp/mock-extras", title: "babysitter")
        let free = try await engine.createThread(in: "/tmp/mock-extras", title: "free")
        try await hold(fixture, held.id)
        try await engine.extras.wake(held.id, text: "[BelloCode MR] pipeline finished (wake-held)", url: "https://gitlab.example/mr/1")
        try await engine.extras.wake(free.id, text: "[BelloCode MR] pipeline finished (wake-free)", url: "https://gitlab.example/mr/2")
        let deliveries = await fixture.harness.server.syntheticDeliveries
        #expect(deliveries.first { $0.text.contains("wake-held") }?.held == true, "held: the text waits in the transcript, no run")
        #expect(deliveries.first { $0.text.contains("wake-free") }?.held == false, "not held: the wake starts a run")
    }

    /// The person's Stop holds the app's wakes too: a push result after a stopped run does not restart the thread.
    @Test func aWakeAfterThePersonsStopDoesNotRestartTheThread() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let thread = try await engine.createThread(in: "/tmp/mock-extras", title: "stopped")
        await fixture.harness.server.enqueueScript(TurnScript(steps: [.text("working"), .interrupt]), for: thread.id.rawValue)
        _ = try await engine.send("start", to: thread.id)
        let stopped = await waitUntilAsync(timeout: .seconds(20)) {
            await fixture.harness.server.session(thread.id.rawValue)?.outcome == "interrupted"
        }
        #expect(stopped)
        #expect(await engine.core.wakeHold(thread.id) == .stopped)
        let hold = try await engine.core.postSynthetic(thread.id, text: "[BelloCode git] push finished (wake-after-stop)")
        #expect(hold == .stopped)
        let deliveries = await fixture.harness.server.syntheticDeliveries
        #expect(deliveries.first { $0.text.contains("wake-after-stop") }?.held == true)
    }

    /// A scheduled message into a held thread is not sent (the run says why), so it cannot start the thread.
    @Test func aScheduledMessageIntoAHeldThreadIsNotSent() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let thread = try await engine.createThread(in: "/tmp/mock-extras", title: "held")
        try await hold(fixture, thread.id)
        let before = await fixture.harness.server.promptBodies().count
        await #expect(throws: ExtrasError.self) { try await engine.extras.send("[Scheduled task “Digest”]\nSummarise", to: thread.id) }
        #expect(await fixture.harness.server.promptBodies().count == before)
    }

    // MARK: F05

    @Test func anAgentCannotSteerTheQueueOfABroaderThread() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let ask = try await engine.createThread(in: "/tmp/mock-extras", title: "untrusted input", permissionMode: .ask)
        let full = try await engine.createThread(in: "/tmp/mock-extras", title: "deploy", permissionMode: .fullAccess)
        let peer = try await engine.createThread(in: "/tmp/mock-extras", title: "peer", permissionMode: .ask)
        try await waitUntil("graph") { [ask, full, peer].allSatisfy { engine.orchestration.node($0.id) != nil } }
        let refused = await fixture.call("queue", ["threadID": .string(full.id.rawValue), "action": "steer", "messageID": "msg_x"], session: ask.id)
        #expect(refused.isError)
        #expect(refused.text.contains("broader permission mode"), "\(refused.text)")
        // Same mode: the ceiling does not apply (the item simply does not exist here).
        let same = await fixture.call("queue", ["threadID": .string(peer.id.rawValue), "action": "steer", "messageID": "msg_x"], session: ask.id)
        #expect(same.text.contains("No queued message"), "\(same.text)")
        // Listing a broader thread's queue is not driving it.
        let listed = await fixture.call("queue", ["threadID": .string(full.id.rawValue), "action": "list"], session: ask.id)
        #expect(!listed.isError)
    }

    // MARK: F09

    @Test func anAgentCannotRunABroaderScheduledTaskNow() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let caller = try await engine.createThread(in: "/tmp/mock-extras", title: "ask caller", permissionMode: .ask)
        try await waitUntil("graph") { engine.orchestration.node(caller.id) != nil }
        let deploy = try await engine.extras.schedules.create(
            ScheduledTask(name: "Deploy staging", prompt: "deploy", rule: .interval(minutes: 60), directory: "/tmp/mock-extras",
                          permissionMode: .fullAccess, created: .now))
        let refused = await fixture.call("run_scheduled_task_now", ["taskID": .string(deploy.id)], session: caller.id)
        #expect(refused.isError)
        #expect(refused.text.contains("broader than this thread's ask"), "\(refused.text)")
        #expect(engine.extras.schedules.task(deploy.id)?.lastRun == nil, "nothing ran")
        // A task no broader than the caller runs.
        let digest = try await engine.extras.schedules.create(
            ScheduledTask(name: "Digest", prompt: "summarise", rule: .interval(minutes: 60), directory: "/tmp/mock-extras",
                          permissionMode: .ask, created: .now))
        let ran = await fixture.call("run_scheduled_task_now", ["taskID": .string(digest.id)], session: caller.id)
        #expect(!ran.isError, "\(ran.text)")
    }

    @Test func runNowIsRateLimitedPerCallingThreadAndBounded() {
        var limiter = RunNowLimiter(perCaller: 3, window: .seconds(600), maxCallers: 4)
        let start = ContinuousClock.now
        let caller = SessionID("ses_a")
        for _ in 0..<3 { #expect(limiter.admit(caller, now: start) == nil) }
        #expect(limiter.admit(caller, now: start + .seconds(10)) != nil)
        #expect(limiter.admit(SessionID("ses_b"), now: start + .seconds(10)) == nil, "per calling thread")
        #expect(limiter.admit(caller, now: start + .seconds(601)) == nil, "the window passes")
        for index in 0..<10 { _ = limiter.admit(SessionID("ses_\(index)"), now: start + .seconds(700)) }
        #expect(limiter.callerCount <= 4)
    }

    @Test func modesAreComparedNarrowestFirstAndAMissingModeIsAsk() {
        #expect(PermissionCeiling.isBroader(.fullAccess, than: .auto))
        #expect(PermissionCeiling.isBroader(.auto, than: .autoEdit))
        #expect(PermissionCeiling.isBroader(.autoEdit, than: nil))
        #expect(!PermissionCeiling.isBroader(nil, than: .ask))
        #expect(!PermissionCeiling.isBroader(.ask, than: .fullAccess))
    }
}
