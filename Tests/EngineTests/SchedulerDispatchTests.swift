import BelloCore
import Foundation
import GRDB
import Synchronization
import Testing

@testable import Engine

/// 1.0.3 scheduler dispatch (docs/reviews/v1.0.2-astra-review-and-parity.md A02, A06, A09;
/// docs/reviews/v1.0.2-fable-review-and-parity.md F02, F03, F07, F12).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct SchedulerDispatchTests {
    /// A runner that records the task name of every delivered run and can hold, fail or observe a run.
    final class Runner: ScheduleRunner {
        /// Task names (the title's part before " · ") whose prompt was delivered, in order.
        var names: [String] = []
        /// Threads created, in order.
        var created: [SessionID] = []
        /// Names whose run waits at `createThread` until `open(_:)`.
        var held: Set<String> = []
        var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        /// Errors the next sends throw, in order.
        var sendFailures: [any Error] = []
        /// Called when a thread is created (before the prompt is sent).
        var onCreate: (@MainActor (String) async -> Void)?
        /// A cancelled task cannot reach the server (as an HTTP call cannot).
        var cancelledCalls = 0
        private var titles: [SessionID: String] = [:]

        func createThread(
            directory: String, title: String, agent: String?, model: ModelSelection?, permissionMode: PermissionMode?
        ) async throws -> SessionID {
            let name = String(title.split(separator: " · ").first ?? "")
            if held.contains(name) { await withCheckedContinuation { waiting[name] = $0 } }
            if Task.isCancelled {
                cancelledCalls += 1
                throw CancellationError()
            }
            let id = SessionID("ses_run\(created.count + 1)")
            created.append(id)
            titles[id] = name
            await onCreate?(name)
            return id
        }

        func send(_ prompt: String, to thread: SessionID) async throws {
            if Task.isCancelled {
                cancelledCalls += 1
                throw CancellationError()
            }
            if !sendFailures.isEmpty { throw sendFailures.removeFirst() }
            names.append(titles[thread] ?? thread.rawValue)
        }

        func threadExists(_ id: SessionID) -> Bool { titles[id] != nil }

        func isWaiting(_ name: String) -> Bool { waiting[name] != nil }

        func open(_ name: String) {
            held.remove(name)
            waiting.removeValue(forKey: name)?.resume()
        }
    }

    /// Counts sleeps that return at once because their date already passed (a busy timer).
    final class CountingClock: WallClock {
        let base: ManualWallClock
        private let pastSleeps = Mutex(0)
        init(_ start: Date) { base = ManualWallClock(start) }
        func now() -> Date { base.now() }
        func sleep(until date: Date) async throws {
            if date <= base.now() { pastSleeps.withLock { $0 += 1 } }
            try await base.sleep(until: date)
        }
        var immediateWakes: Int { pastSleeps.withLock { $0 } }
    }

    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func make(_ clock: any WallClock, store: ProjectionStore? = nil) throws -> (SchedulerService, Runner, ProjectionStore) {
        let store = try store ?? ProjectionStore(location: .inMemory)
        let service = SchedulerService(store: store, clock: clock)
        let runner = Runner()
        service.runner = runner
        return (service, runner, store)
    }

    func once(_ name: String, at date: Date) -> ScheduledTask {
        ScheduledTask(name: name, prompt: "do \(name)", rule: .once(date), directory: "/r", created: start)
    }

    /// Refuses every later save of an existing schedule row (the store cannot record that a run happened).
    func refuseScheduleUpdates(_ store: ProjectionStore) async throws {
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_schedule_update BEFORE INSERT ON app_schedule
                WHEN EXISTS (SELECT 1 FROM app_schedule WHERE id = NEW.id)
                BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END
                """)
        }
    }

    func allowScheduleUpdates(_ store: ProjectionStore) async throws {
        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse_schedule_update") }
    }

    // MARK: F02

    /// Tasks due at the same minute all run in the timer's pass: finishing the first no longer cancels the timer task
    /// the others run in (which made each later one fail as "unreachable" and wait 30 s).
    @Test func tasksDueTogetherAllRunPromptlyFromTheTimer() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, _) = try make(clock)
        await service.start()
        for name in ["Alpha", "Beta", "Gamma"] {
            try await service.create(ScheduledTask(name: name, prompt: "p", rule: .interval(minutes: 5), directory: "/r", created: start))
        }
        try await waitUntil("the timer sleeps", timeout: .seconds(30)) { clock.sleeperCount > 0 }
        clock.advance(by: 300)
        try await waitUntil("all three run", timeout: .seconds(30)) { runner.names.count == 3 }
        try await waitUntil("all three are recorded", timeout: .seconds(30)) { service.tasks.allSatisfy { $0.lastRun != nil } }
        #expect(Set(runner.names) == ["Alpha", "Beta", "Gamma"])
        #expect(runner.cancelledCalls == 0)
        #expect(service.deferred.isEmpty)
        for task in service.tasks { #expect(task.lastRun?.label == "Started") }
        service.shutdown()
    }

    // MARK: A06, F03

    /// A second tick while the first is held in an earlier task's run does not run anything beside it: each task runs
    /// once, in one pass.
    @Test func overlappingTicksRunEachDueTaskOnce() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, _) = try make(clock)
        try await service.create(once("Alpha", at: start.addingTimeInterval(60)))
        try await service.create(once("Beta", at: start.addingTimeInterval(60)))
        runner.held = ["Alpha"]
        clock.advance(by: 60)
        let first = Task { await service.tick() }
        try await waitUntil("Alpha is starting") { runner.isWaiting("Alpha") }
        let second = Task { await service.tick() }
        // The second tick either joined the first (fixed) or ran Beta beside it (the defect).
        try await waitUntil("the second tick is in") { service.hasPendingPass || runner.names.contains("Beta") }
        runner.open("Alpha")
        await first.value
        await second.value
        #expect(runner.names == ["Alpha", "Beta"])
        #expect(await service.runs(service.tasks[1].id).count == 1)
        for task in service.tasks { #expect(!task.enabled, "a one-off is done after its run") }
        // The app's wake tick afterwards finds nothing due.
        await service.tick()
        #expect(runner.names == ["Alpha", "Beta"])
    }

    // MARK: F07

    /// A task switched off, or moved to a later time, while an earlier task of the same pass is starting is left alone.
    @Test func aTaskDisabledOrMovedDuringThePassDoesNotRun() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, _) = try make(clock)
        try await service.create(once("Alpha", at: start.addingTimeInterval(60)))
        let beta = try await service.create(once("Beta", at: start.addingTimeInterval(60)))
        let gamma = try await service.create(once("Gamma", at: start.addingTimeInterval(60)))
        runner.held = ["Alpha"]
        clock.advance(by: 60)
        let pass = Task { await service.tick() }
        try await waitUntil("Alpha is starting") { runner.isWaiting("Alpha") }
        try await service.setEnabled(beta.id, false)
        var moved = try #require(service.task(gamma.id))
        moved.rule = .once(clock.now().addingTimeInterval(3_600))
        try await service.update(moved)
        runner.open("Alpha")
        await pass.value
        #expect(runner.names == ["Alpha"])
        #expect(service.task(beta.id)?.lastRun == nil)
        #expect(service.task(gamma.id)?.nextRun == clock.now().addingTimeInterval(3_600))
    }

    // MARK: A02

    /// A one-off whose completion cannot be saved runs once: the occurrence was claimed (saved as done) before it was
    /// sent, so the failed save afterwards cannot make it due again.
    @Test func aOneOffWhoseCompletionCannotBeSavedRunsOnce() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, store) = try make(clock)
        await service.start()
        let task = try await service.create(once("Report", at: start.addingTimeInterval(60)))
        runner.onCreate = { _ in try? await refuseScheduleUpdates(store) }
        try await waitUntil("the timer sleeps", timeout: .seconds(30)) { clock.sleeperCount > 0 }
        clock.advance(by: 60)
        try await waitUntil("the run is sent", timeout: .seconds(30)) { runner.names.count == 1 }
        try await waitUntil("the timer sleeps again", timeout: .seconds(30)) { clock.sleeperCount > 0 && service.running.isEmpty }
        for _ in 0..<5 {
            clock.advance(by: service.deferralRetry)
            await service.tick()
        }
        #expect(runner.names == ["Report"], "dispatched once, not once per failed save")
        #expect(service.lastError != nil, "the failed save is shown")
        let current = try #require(service.task(task.id))
        #expect(!current.enabled)
        #expect(current.nextRun == nil)
        // A relaunch reads the claim: the one-off stays done.
        let (relaunched, again, _) = try make(clock, store: store)
        await relaunched.start()
        #expect(again.names.isEmpty)
        #expect(relaunched.task(task.id)?.enabled == false)
        relaunched.shutdown()
        service.shutdown()
    }

    /// When the claim itself cannot be saved, nothing is sent; the task backs off (no busy retry) and runs once when
    /// saving works again.
    @Test func anOccurrenceThatCannotBeClaimedIsNotSent() async throws {
        let clock = CountingClock(start)
        let (service, runner, store) = try make(clock)
        await service.start()
        try await service.create(once("Report", at: start.addingTimeInterval(60)))
        try await refuseScheduleUpdates(store)
        try await waitUntil("the timer sleeps", timeout: .seconds(30)) { clock.base.sleeperCount > 0 }
        clock.base.advance(by: 60)
        try await waitUntil("the claim fails", timeout: .seconds(30)) { service.lastError != nil }
        try await waitUntil("the timer backs off", timeout: .seconds(30)) { clock.base.sleeperCount > 0 && service.running.isEmpty }
        #expect(runner.names.isEmpty, "nothing is sent without a saved claim")
        #expect(runner.created.isEmpty)
        #expect(clock.immediateWakes <= 1, "the timer does not spin on the occurrence it could not claim")
        try await allowScheduleUpdates(store)
        clock.base.advance(by: service.deferralRetry)
        try await waitUntil("it runs once saving works", timeout: .seconds(30)) { runner.names.count == 1 }
        try await waitUntil("the timer sleeps again", timeout: .seconds(30)) { clock.base.sleeperCount > 0 && service.running.isEmpty }
        #expect(runner.names == ["Report"])
        #expect(service.lastError == nil)
        service.shutdown()
    }

    // MARK: A09

    /// While dispatch is disarmed (offline) the timer parks instead of waking again and again for an overdue task.
    @Test func aDisarmedSchedulerParksItsTimer() async throws {
        let clock = CountingClock(start)
        let store = try ProjectionStore(location: .inMemory)
        var task = ScheduledTask(name: "Due", prompt: "p", rule: .interval(minutes: 30), directory: "/r", created: start.addingTimeInterval(-3_600))
        task.nextRun = start.addingTimeInterval(-60)
        try await store.saveSchedule(task)
        let (service, runner, _) = try make(clock, store: store)
        await service.start(armed: false)
        try await waitUntil("the timer parks", timeout: .seconds(30)) { clock.base.sleeperCount > 0 }
        #expect(clock.immediateWakes == 0)
        #expect(runner.names.isEmpty)
        await service.setDispatchArmed(true)
        #expect(runner.names == ["Due"])
        // Disarmed again: parked again (no wake at the next due time).
        await service.setDispatchArmed(false)
        try await waitUntil("the timer parks again", timeout: .seconds(30)) { clock.base.sleeperCount > 0 }
        clock.base.advance(by: 3_600)
        try await waitUntil("still parked", timeout: .seconds(30)) { clock.base.sleeperCount > 0 }
        #expect(runner.names == ["Due"])
        #expect(clock.immediateWakes == 0)
        service.shutdown()
    }

    /// A due task whose manual run is in flight does not make the timer spin until that run ends.
    @Test func aRunningTaskDoesNotMakeTheTimerSpin() async throws {
        let clock = CountingClock(start)
        let (service, runner, _) = try make(clock)
        await service.start()
        let task = try await service.create(ScheduledTask(name: "Slow", prompt: "p", rule: .interval(minutes: 5), directory: "/r", created: start))
        runner.held = ["Slow"]
        let manual = Task { try await service.runNow(task.id) }
        try await waitUntil("the manual run is starting") { runner.isWaiting("Slow") }
        clock.base.advance(by: 300)
        try await waitUntil("the timer sleeps past the running task", timeout: .seconds(30)) { clock.base.sleeperCount > 0 }
        #expect(clock.immediateWakes <= 1)
        runner.open("Slow")
        try await manual.value
        // Once it ends, the due occurrence runs.
        try await waitUntil("the due run follows", timeout: .seconds(30)) { runner.names.count == 2 }
        service.shutdown()
    }

    // MARK: F12

    /// A run deferred after its thread was created sends into that thread on the retry instead of creating another.
    @Test func aDeferredRunReusesTheThreadItCreated() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, _) = try make(clock)
        let task = try await service.create(once("Nightly", at: start.addingTimeInterval(60)))
        runner.sendFailures = [EngineError.offline]
        clock.advance(by: 60)
        await service.tick()
        #expect(runner.created.count == 1)
        #expect(runner.names.isEmpty)
        #expect(service.deferred.contains(task.id))
        let waiting = try #require(service.task(task.id))
        #expect(waiting.enabled && waiting.nextRun == start.addingTimeInterval(60), "the occurrence is kept")
        clock.advance(by: service.deferralRetry)
        await service.tick()
        #expect(runner.created.count == 1, "no second thread")
        #expect(runner.names == ["Nightly"])
        #expect(service.task(task.id)?.lastRun?.sessionID == runner.created[0])
        #expect(!service.deferred.contains(task.id))
    }
}
