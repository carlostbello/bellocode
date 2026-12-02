import BelloCore
import Darwin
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
        // FV03: the held wake's transcript note says it was held, not delivered; the other has no such label.
        #expect(await fixture.harness.server.syntheticDescription(containing: "wake-held")?.hasPrefix("Held, not started (it was stopped by") == true)
        #expect(await fixture.harness.server.syntheticDescription(containing: "wake-free") == nil)
        // R14: the held message records its disposition, so a later check for it recovers it as held, not as a wake.
        let posted = await fixture.harness.server.syntheticMetadata(containing: "wake-held")
        #expect(posted?[EngineCore.heldWakeMetadataKey]?.stringValue?.hasPrefix("it was stopped by") == true, "\(String(describing: posted))")
        #expect(posted?["bellocode"]?["wake"]?.stringValue == "merge_request", "the wake's own metadata is kept")
        #expect(await fixture.harness.server.syntheticMetadata(containing: "wake-free")?[EngineCore.heldWakeMetadataKey] == nil)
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
        #expect(refused.text.contains("broader permissions"), "\(refused.text)")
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
        // FV02: a "Project default" task (no mode) runs in a thread without rules, which opencode allows everything.
        let projectDefault = try await engine.extras.schedules.create(
            ScheduledTask(name: "Project default", prompt: "deploy", rule: .interval(minutes: 60), directory: "/tmp/mock-extras", created: .now))
        let refusedDefault = await fixture.call("run_scheduled_task_now", ["taskID": .string(projectDefault.id)], session: caller.id)
        #expect(refusedDefault.isError, "\(refusedDefault.text)")
        #expect(refusedDefault.text.contains("no permission mode"), "\(refusedDefault.text)")
        #expect(engine.extras.schedules.task(projectDefault.id)?.lastRun == nil, "nothing ran")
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

    @Test func modesAreComparedNarrowestFirstAndNoRulesRankAsFullAccess() {
        func mode(_ mode: PermissionMode) -> PermissionBreadth { .mode(mode) }
        #expect(PermissionCeiling.isBroader(mode(.fullAccess), than: mode(.auto)))
        #expect(PermissionCeiling.isBroader(mode(.auto), than: mode(.autoEdit)))
        #expect(!PermissionCeiling.isBroader(mode(.ask), than: mode(.fullAccess)))
        // FV02: no rules is what opencode allows everything with, on either side.
        #expect(PermissionCeiling.isBroader(.unrestricted, than: mode(.ask)))
        #expect(PermissionCeiling.isBroader(.unrestricted, than: mode(.auto)))
        #expect(!PermissionCeiling.isBroader(.unrestricted, than: mode(.fullAccess)))
        #expect(!PermissionCeiling.isBroader(mode(.fullAccess), than: .unrestricted))
        // Unknown breadth fails closed: a custom or unreadable target is the broadest, such a caller the narrowest.
        #expect(PermissionCeiling.isBroader(.custom, than: mode(.auto)))
        #expect(PermissionCeiling.isBroader(nil, than: mode(.auto)))
        #expect(PermissionCeiling.isBroader(mode(.autoEdit), than: .custom))
        #expect(PermissionBreadth(rules: nil) == .unrestricted)
        #expect(PermissionBreadth(rules: []) == .unrestricted)
        #expect(PermissionBreadth(rules: PermissionModeRules.rules(for: .ask, agentRules: [])) == .mode(.ask))
        #expect(PermissionBreadth(rules: [PermissionRule(action: "read", resource: "*", effect: .deny)]) == .custom)
        #expect(PermissionBreadth(created: nil) == .unrestricted)
    }

    // MARK: FV02: a thread or run without a mode is as broad as Full access

    /// Steering the queue of a thread without a mode (Move Changes to New Worktree, a scheduled run) needs the user.
    @Test func anAgentCannotSteerTheQueueOfAThreadWithoutAMode() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let ask = try await engine.createThread(in: "/tmp/mock-extras", title: "ask", permissionMode: .ask)
        let none = try await engine.createThread(in: "/tmp/mock-extras", title: "no mode")
        try await waitUntil("graph") { [ask, none].allSatisfy { engine.orchestration.node($0.id) != nil } }
        let refused = await fixture.call("queue", ["threadID": .string(none.id.rawValue), "action": "steer", "messageID": "msg_x"], session: ask.id)
        #expect(refused.isError)
        #expect(refused.text.contains("no permission mode"), "\(refused.text)")
        // A thread without a mode is as broad as Full access, so it steers any thread of its project.
        let full = try await engine.createThread(in: "/tmp/mock-extras", title: "full", permissionMode: .fullAccess)
        try await waitUntil("graph") { engine.orchestration.node(full.id) != nil }
        let allowed = await fixture.call("queue", ["threadID": .string(full.id.rawValue), "action": "steer", "messageID": "msg_x"], session: none.id)
        #expect(allowed.text.contains("No queued message"), "\(allowed.text)")
    }

    /// Leaving permissionMode out of a schedule makes each run's thread rule-less (everything allowed): an Ask thread
    /// cannot create or edit such a task, as it cannot name fullAccess.
    @Test func aScheduleWithoutAModeIsAsBroadAsFullAccess() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let ask = try await engine.createThread(in: "/tmp/mock-extras", title: "ask", permissionMode: .ask)
        try await waitUntil("graph") { engine.orchestration.node(ask.id) != nil }
        let omitted = await fixture.call("schedule_task", ["name": "Nightly", "prompt": "deploy", "everyMinutes": 60], session: ask.id)
        #expect(omitted.isError, "\(omitted.text)")
        #expect(omitted.text.contains("Without permissionMode"), "\(omitted.text)")
        #expect(engine.extras.schedules.tasks(inProject: "/tmp/mock-extras").isEmpty, "nothing was created")
        // With its own mode it is created; editing it back to "no mode" is refused the same way.
        let created = await fixture.call(
            "schedule_task", ["name": "Nightly", "prompt": "deploy", "everyMinutes": 60, "permissionMode": "ask"], session: ask.id)
        #expect(!created.isError, "\(created.text)")
        let task = try #require(engine.extras.schedules.tasks(inProject: "/tmp/mock-extras").first)
        let cleared = await fixture.call("update_scheduled_task", ["taskID": .string(task.id), "permissionMode": ""], session: ask.id)
        #expect(cleared.isError, "\(cleared.text)")
        #expect(engine.extras.schedules.task(task.id)?.permissionMode == .ask, "unchanged")
        // A thread without a mode may leave it out: the run is no broader than itself.
        let none = try await engine.createThread(in: "/tmp/mock-extras", title: "no mode")
        try await waitUntil("graph") { engine.orchestration.node(none.id) != nil }
        let fromNone = await fixture.call("schedule_task", ["name": "Other", "prompt": "x", "everyMinutes": 60], session: none.id)
        #expect(!fromNone.isError, "\(fromNone.text)")
    }

    /// A message scheduled into a broader (or mode-less) thread takes the person's approval, as thread_send does: the
    /// project's "always" for schedules does not cover it, the card says why and cannot be saved. Editing a task to
    /// point at such a thread does the same.
    @Test func aScheduleIntoABroaderThreadAlwaysAsksThePerson() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let ask = try await engine.createThread(in: "/tmp/mock-extras", title: "ask", permissionMode: .ask)
        let full = try await engine.createThread(in: "/tmp/mock-extras", title: "deploy", permissionMode: .fullAccess)
        let none = try await engine.createThread(in: "/tmp/mock-extras", title: "no mode")
        let peer = try await engine.createThread(in: "/tmp/mock-extras", title: "peer", permissionMode: .ask)
        try await waitUntil("graph") { [ask, full, none, peer].allSatisfy { engine.orchestration.node($0.id) != nil } }
        // The person chose "always" for this project's schedules.
        let seed = await fixture.call(
            "schedule_task", ["name": "Seed", "prompt": "x", "everyMinutes": 60, "permissionMode": "ask"], session: ask.id)
        #expect(!seed.isError, "\(seed.text)")
        let seedTask = try #require(engine.extras.schedules.tasks(inProject: "/tmp/mock-extras").first)
        try await engine.extras.schedules.approve(seedTask.id, digest: seedTask.definition.digest, always: true)
        #expect(engine.extras.schedules.grantedProjects.contains("/tmp/mock-extras"))

        for target in [full, none] {
            let result = await fixture.call(
                "schedule_task", ["name": .string("Into \(target.title ?? "")"), "prompt": "run it", "everyMinutes": 60, "destination": .string(target.id.rawValue)],
                session: ask.id)
            #expect(!result.isError, "\(result.text)")
            #expect(result.text.contains("broader permissions"), "\(result.text)")
            let task = try #require(engine.extras.schedules.tasks(inProject: "/tmp/mock-extras").first { $0.destination == .thread(target.id) })
            #expect(task.approval == .pending, "not covered by the project's always")
            let card = await engine.core.appRequests().compactMap { request -> AppApproval? in
                if case .approval(let approval) = request.kind, approval.subjectID == task.id { approval } else { nil }
            }.first
            #expect(card?.allowsAlways == false)
            #expect(card?.detail.contains("broader permissions") == true, "\(card?.detail ?? "no card")")
        }
        // Same mode: the project's always still applies.
        let samePeer = await fixture.call(
            "schedule_task", ["name": "Into peer", "prompt": "x", "everyMinutes": 60, "destination": .string(peer.id.rawValue)], session: ask.id)
        #expect(samePeer.text.contains("Scheduled"), "\(samePeer.text)")
        // Editing an approved task to point at the broader thread waits for the person, with the caution on the card.
        let peerTask = try #require(engine.extras.schedules.tasks(inProject: "/tmp/mock-extras").first { $0.destination == .thread(peer.id) })
        let moved = await fixture.call("update_scheduled_task", ["taskID": .string(peerTask.id), "destination": .string(full.id.rawValue)], session: ask.id)
        #expect(!moved.isError, "\(moved.text)")
        let card = await engine.core.appRequests().compactMap { request -> AppApproval? in
            if case .approval(let approval) = request.kind, approval.subjectID == peerTask.id { approval } else { nil }
        }.first
        #expect(card?.detail.contains("broader permissions") == true, "\(card?.detail ?? "no card")")
        #expect(engine.extras.schedules.task(peerTask.id)?.approval == .pending)
    }

    /// R09 (1.0.3 Astra re-verification): the card shows the destination's breadth and carries it. The destination is
    /// widened before the person answers: approving binds the ceiling to what the card showed, not to the new reading.
    @Test func approvingAScheduleCardBindsTheCeilingToTheBreadthItShowed() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let ask = try await engine.createThread(in: "/tmp/mock-extras", title: "ask", permissionMode: .ask)
        let peer = try await engine.createThread(in: "/tmp/mock-extras", title: "peer", permissionMode: .ask)
        try await waitUntil("graph") { [ask, peer].allSatisfy { engine.orchestration.node($0.id) != nil } }
        let result = await fixture.call(
            "schedule_task", ["name": "Into peer", "prompt": "x", "everyMinutes": 60, "destination": .string(peer.id.rawValue)], session: ask.id)
        #expect(!result.isError, "\(result.text)")
        let task = try #require(engine.extras.schedules.tasks(inProject: "/tmp/mock-extras").first { $0.destination == .thread(peer.id) })
        let request = try #require(
            await engine.core.appRequests().first { request in
                if case .approval(let approval) = request.kind { approval.subjectID == task.id } else { false }
            })
        guard case .approval(let card) = request.kind else { return }
        #expect(card.runCeiling == .ask)
        #expect(card.detail.contains("Each run acts with the permissions of thread \(peer.id.rawValue): ask"), "\(card.detail)")
        try await engine.setPermissionMode(.fullAccess, for: peer.id)
        try await engine.extras.respond(to: request.id, .approve(always: false))
        #expect(engine.extras.schedules.task(task.id)?.approval == .approved)
        #expect(engine.extras.schedules.task(task.id)?.approvedCeiling == .ask, "bound to the breadth the card showed")
    }

    /// Run-now of a task whose destination is a broader or mode-less thread is refused; into a thread no broader, it runs.
    @Test func runNowIntoABroaderThreadIsRefused() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let ask = try await engine.createThread(in: "/tmp/mock-extras", title: "ask", permissionMode: .ask)
        let none = try await engine.createThread(in: "/tmp/mock-extras", title: "no mode")
        try await waitUntil("graph") { [ask, none].allSatisfy { engine.orchestration.node($0.id) != nil } }
        let task = try await engine.extras.schedules.create(
            ScheduledTask(name: "Into no mode", prompt: "go", rule: .interval(minutes: 60), directory: "/tmp/mock-extras",
                          destination: .thread(none.id), permissionMode: .ask, created: .now))
        let refused = await fixture.call("run_scheduled_task_now", ["taskID": .string(task.id)], session: ask.id)
        #expect(refused.isError, "\(refused.text)")
        #expect(refused.text.contains("no permission mode"), "\(refused.text)")
        #expect(engine.extras.schedules.task(task.id)?.lastRun == nil)
    }
}

/// FV02 on the pinned opencode with the bundled plugin, no model prompt: a thread without a mode really is allowed
/// everything, and the app's ceiling treats it (and a "Project default" schedule) as Full access: an Ask thread cannot
/// steer it, schedule an unrestricted run, run a "Project default" task now, or schedule into it without the person.
@Suite("Permission ceiling real binary", .serialized, .enabled(if: EngineRepo.vendoredOpencode != nil, "run Scripts/fetch-opencode.sh"),
       .timeLimit(.minutes(10)))
@MainActor
struct PermissionCeilingRealBinaryTests {
    @Test func aThreadWithoutAModeRanksAsFullAccess() async throws {
        let executable = try #require(EngineRepo.vendoredOpencode)
        let main = try await TempRepo.make("project")
        defer { main.remove() }
        let supervisor = ServerSupervisor(
            configuration: ServerConfiguration(
                executableURL: executable, dataRoot: main.base.appending(path: "server", directoryHint: .isDirectory),
                expectedVersion: EngineRepo.pinnedVersion, pluginDirectory: OrchestrationRealBinaryTests.pluginDirectory))
        var configuration = EngineConfiguration(server: .supervised(supervisor), store: .inMemory)
        configuration.defaultDirectory = main.path
        let engine = try Engine(configuration: configuration)
        await engine.start()
        await engine.addProject(directory: main.path)
        try await waitUntil("live", timeout: .seconds(30)) { engine.root.connection == .live }
        let client = try await engine.core.currentClient()

        let none = try await engine.createThread(in: main.path, title: "no mode")
        let ask = try await engine.createThread(in: main.path, title: "ask", permissionMode: .ask)
        let full = try await engine.createThread(in: main.path, title: "full", permissionMode: .fullAccess)
        try await waitUntil("graph", timeout: .seconds(20)) { [none, ask, full].allSatisfy { engine.orchestration.node($0.id) != nil } }

        // The premise: opencode allows a rule-less thread everything an Ask thread is asked about.
        for action in ["shell", "edit", "external_directory", "bellocode_other_project"] {
            let request = PermissionCreateRequest(action: action, resources: ["*"], save: [])
            let free = try await client.evaluatePermission(sessionID: none.id.rawValue, request)
            #expect(free.effect == .allow, "\(action) for a thread without a mode: \(free.effect)")
        }
        #expect(await engine.core.permissionBreadth(none.id) == .unrestricted)
        // FV05: Full access reaches other projects without a card (the guidance says so); Ask asks.
        let otherProject = PermissionCreateRequest(action: "bellocode_other_project", resources: ["/elsewhere"], save: [])
        #expect(try await client.evaluatePermission(sessionID: full.id.rawValue, otherProject).effect == .allow)
        #expect(try await client.evaluatePermission(sessionID: ask.id.rawValue, otherProject).effect == .ask)
        #expect(await engine.core.permissionBreadth(ask.id) == .mode(.ask))

        func call(_ tool: String, _ arguments: [String: OpenCodeKit.JSONValue], as caller: SessionID) async -> ClientMCPResult {
            await engine.orchestration.handleAppTool(
                ClientMCPCall(tool: tool, arguments: .object(arguments), sessionID: caller.rawValue, directory: main.path))
        }
        let steer = await call("queue", ["threadID": .string(none.id.rawValue), "action": "steer", "messageID": "msg_x"], as: ask.id)
        #expect(steer.isError && steer.text.contains("no permission mode"), "\(steer.text)")
        let omitted = await call("schedule_task", ["name": "Unrestricted", "prompt": "x", "everyMinutes": 60], as: ask.id)
        #expect(omitted.isError && omitted.text.contains("Without permissionMode"), "\(omitted.text)")
        // The person's "always" for schedules in this project does not cover a message into a broader thread.
        let seed = try await engine.extras.schedules.create(
            ScheduledTask(name: "Seed", prompt: "x", rule: .interval(minutes: 60), directory: main.path, permissionMode: .ask,
                          approval: .pending, createdBy: ask.id, created: .now))
        try await engine.extras.schedules.approve(seed.id, digest: seed.definition.digest, always: true)
        for target in [full, none] {
            let into = await call(
                "schedule_task", ["name": .string("Into \(target.title ?? "")"), "prompt": "x", "everyMinutes": 60, "destination": .string(target.id.rawValue)],
                as: ask.id)
            #expect(!into.isError && into.text.contains("paused until the user approves"), "\(into.text)")
            #expect(engine.extras.schedules.tasks(inProject: main.path).first { $0.destination == .thread(target.id) }?.approval == .pending)
        }
        let projectDefault = try await engine.extras.schedules.create(
            ScheduledTask(name: "Deploy staging", prompt: "deploy", rule: .interval(minutes: 60), directory: main.path, created: .now))
        let runNow = await call("run_scheduled_task_now", ["taskID": .string(projectDefault.id)], as: ask.id)
        #expect(runNow.isError && runNow.text.contains("no permission mode"), "\(runNow.text)")
        #expect(engine.extras.schedules.task(projectDefault.id)?.lastRun == nil, "nothing ran")

        let pid = await supervisor.childPID
        await engine.stop()
        if let pid { #expect(kill(pid, 0) != 0, "server child \(pid) still running") }
    }
}
