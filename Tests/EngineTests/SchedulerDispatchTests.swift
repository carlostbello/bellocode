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
        /// The project and mode each thread was created with, in order.
        var launches: [(directory: String, mode: PermissionMode?)] = []
        /// Each delivered prompt with its thread, in order.
        var deliveries: [(thread: SessionID, prompt: String)] = []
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
            launches.append((directory, permissionMode))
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
            deliveries.append((thread, prompt))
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

    // MARK: V05

    /// A run deferred after its thread was created, then edited (another project, prompt and mode), creates a thread
    /// for the edited task on the retry: the thread made for the old definition receives nothing.
    @Test func aDeferredRetryAfterAnEditDoesNotReuseTheOldThread() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, _) = try make(clock)
        let task = try await service.create(once("Nightly", at: start.addingTimeInterval(60)))
        runner.sendFailures = [EngineError.offline]
        clock.advance(by: 60)
        await service.tick()
        #expect(runner.created.count == 1)
        #expect(service.deferred.contains(task.id))
        var edited = try #require(service.task(task.id))
        edited.directory = "/b"
        edited.prompt = "do B"
        edited.permissionMode = .ask
        try await service.update(edited)
        clock.advance(by: service.deferralRetry)
        await service.tick()
        #expect(runner.created.count == 2, "a thread for the edited task")
        #expect(runner.launches.last?.directory == "/b" && runner.launches.last?.mode == .ask)
        #expect(runner.deliveries.count == 1)
        #expect(runner.deliveries.first?.thread == runner.created[1], "nothing is sent into the thread made for the old definition")
        #expect(runner.deliveries.first?.prompt.hasSuffix("do B") == true)
        #expect(service.task(task.id)?.lastRun?.sessionID == runner.created[1])
    }

    // MARK: W11 (deferred retry and the reused thread's rules)

    /// What the server reports for each thread's rules (nil: the read failed).
    final class Rules {
        var values: [SessionID: PermissionBreadth] = [:]
    }

    /// Runs `task`'s occurrence once with the send failing as offline, so the thread it created is kept for the retry.
    func deferAfterCreating(_ service: SchedulerService, _ runner: Runner, _ clock: ManualWallClock, _ task: ScheduledTask) async {
        runner.sendFailures = [EngineError.offline]
        clock.advance(by: 60)
        await service.tick()
        #expect(runner.created.count == 1)
        #expect(service.deferred.contains(task.id))
    }

    /// The retry reads the thread it created from the server: still the task's mode, it is reused; other rules (changed
    /// while opencode was unreachable) or rules that cannot be read get a new thread, and the old one receives nothing.
    @Test func aDeferredRetryReusesItsThreadOnlyWhileItStillHasTheTasksMode() async throws {
        for (label, reported, reuses) in [
            ("unchanged", PermissionBreadth?.some(.mode(.ask)), true), ("widened", .mode(.auto), false),
            ("narrowed", .mode(.ask), false), ("unreadable", nil, false),
        ] {
            let clock = ManualWallClock(start)
            let (service, runner, _) = try make(clock)
            let rules = Rules()
            service.permissionBreadth = { rules.values[$0] }
            var draft = once("Nightly", at: start.addingTimeInterval(60))
            draft.permissionMode = label == "narrowed" ? .autoEdit : .ask
            let task = try await service.create(draft)
            await deferAfterCreating(service, runner, clock, task)
            if let reported { rules.values[runner.created[0]] = reported }
            clock.advance(by: service.deferralRetry)
            await service.tick()
            #expect(runner.created.count == (reuses ? 1 : 2), "\(label): threads created")
            #expect(runner.deliveries.count == 1, "\(label): one delivery")
            #expect(runner.deliveries.first?.thread == runner.created.last, "\(label): delivered to \(String(describing: runner.deliveries.first?.thread))")
            #expect(runner.launches.allSatisfy { $0.mode == draft.permissionMode }, "\(label): created with the task's mode")
            #expect(!service.deferred.contains(task.id))
        }
    }

    /// V05 (1.0.3 Astra re-verification, moved session): the thread a deferred run created is moved to another location
    /// while opencode is unreachable. The retry reads where it runs now: moved (or unreadable), a new thread is created
    /// in the task's project and the moved one receives nothing; still in place, it is reused.
    @Test func aDeferredRetryDoesNotReuseAThreadMovedElsewhere() async throws {
        for (label, moved, reuses) in [
            ("in place", String?.some("/r"), true), ("in place, path spelt differently", "/r/./", true), ("moved", "/r-worktree", false),
            ("unreadable", nil, false),
        ] {
            let clock = ManualWallClock(start)
            let (service, runner, _) = try make(clock)
            var directories: [SessionID: String] = [:]
            service.serverThreadDirectory = { directories[$0] }
            let task = try await service.create(once("Nightly", at: start.addingTimeInterval(60)))
            await deferAfterCreating(service, runner, clock, task)
            if let moved { directories[runner.created[0]] = moved }
            clock.advance(by: service.deferralRetry)
            await service.tick()
            #expect(runner.created.count == (reuses ? 1 : 2), "\(label): threads created")
            #expect(runner.deliveries.count == 1, "\(label): one delivery")
            #expect(runner.deliveries.first?.thread == runner.created.last, "\(label): delivered to the thread in the task's project")
            #expect(runner.launches.allSatisfy { $0.directory == "/r" }, "\(label): created in the task's project")
        }
    }

    /// An agent's task whose deferred thread was widened beyond the approved ceiling while opencode was unreachable: the
    /// retry sends nothing anywhere, records why, and the task asks for the person's approval again (V08's rule).
    @Test func aDeferredRetryIntoAThreadWidenedBeyondTheCeilingIsRefused() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, _) = try make(clock)
        let rules = Rules()
        let creator = SessionID("ses_agent")
        rules.values[creator] = .mode(.ask)
        service.permissionBreadth = { rules.values[$0] }
        var cautions: [String?] = []
        service.needsApproval = { _, caution in cautions.append(caution) }
        var draft = once("Nightly", at: start.addingTimeInterval(60))
        draft.permissionMode = .ask
        draft.approval = .pending
        draft.createdBy = creator
        let created = try await service.create(draft)
        try await service.approve(created.id, digest: created.definition.digest, always: false)
        #expect(service.task(created.id)?.approvedCeiling == .ask)
        await deferAfterCreating(service, runner, clock, created)
        rules.values[runner.created[0]] = .mode(.fullAccess)
        clock.advance(by: service.deferralRetry)
        await service.tick()
        #expect(runner.created.count == 1, "no other thread is created")
        #expect(runner.deliveries.isEmpty, "the widened thread receives nothing")
        let refused = service.task(created.id)
        guard case .failed(let reason) = refused?.lastRun?.outcome else {
            Issue.record("the refused retry is recorded as failed: \(String(describing: refused?.lastRun?.outcome))")
            return
        }
        #expect(reason.contains("the thread it created for this run") && reason.contains("fullAccess"), "\(reason)")
        #expect(refused?.approval == .pending, "it waits for approval")
        #expect(cautions.count == 1)
        #expect(!service.deferred.contains(created.id))
    }

    // MARK: V04

    /// The process dies after the claim was saved and before anything is sent. The next launch finds the claim: the
    /// one-off is recorded as failed with the reason (history and last run), and it is not sent again.
    @Test func aCrashAfterTheClaimIsRecordedAtLaunchNotLost() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, store) = try make(clock)
        await service.start()
        let task = try await service.create(once("Report", at: start.addingTimeInterval(60)))
        runner.held = ["Report"]
        try await waitUntil("the timer sleeps", timeout: .seconds(30)) { clock.sleeperCount > 0 }
        clock.advance(by: 60)
        try await waitUntil("the run reaches the runner", timeout: .seconds(30)) { runner.isWaiting("Report") }
        // What a second launch reads at this point (the process dies here).
        let (relaunched, again, _) = try make(clock, store: store)
        await relaunched.start()
        let current = try #require(relaunched.task(task.id))
        #expect(current.pendingDispatch == nil, "the interrupted claim is settled")
        #expect(!current.enabled, "the one-off stays spent: it may have reached opencode")
        let history = try await store.scheduleRuns(task.id)
        #expect(history.count == 1, "the occurrence has a history entry")
        guard case .failed(let reason) = current.lastRun?.outcome else {
            Issue.record("expected a failed run, got \(String(describing: current.lastRun))")
            relaunched.shutdown()
            runner.open("Report")
            service.shutdown()
            return
        }
        #expect(reason.contains("quit"), "\(reason)")
        #expect(again.names.isEmpty && again.created.isEmpty, "never dispatched twice")
        relaunched.shutdown()
        service.shutdown()
        runner.open("Report")
    }

    /// R07 (1.0.3 Astra re-verification): the run's history entry cannot be saved. Its claim stays (a launch would find
    /// it), no later occurrence is claimed or delivered meanwhile, and once history can be written the run is recorded
    /// and the next occurrence follows: every delivery has its entry.
    @Test func aRunWhoseHistoryCannotBeSavedKeepsItsClaimUntilItIs() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, store) = try make(clock)
        let task = try await service.create(ScheduledTask(name: "Digest", prompt: "p", rule: .interval(minutes: 5), directory: "/r", created: start))
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_run_history BEFORE INSERT ON app_schedule_run
                BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END
                """)
        }
        clock.advance(by: 300)
        await service.tick()
        #expect(runner.names == ["Digest"])
        #expect(try await store.scheduleRuns(task.id).isEmpty)
        let saved = try await store.schedules().first { $0.id == task.id }
        let claim = try #require(saved?.pendingDispatch, "the claim is kept while its run is not recorded")
        #expect(service.lastError != nil, "the storage problem is shown")
        clock.advance(by: 300)
        await service.tick()
        #expect(runner.names.count == 1, "no later occurrence is delivered before the first is recorded")
        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse_run_history") }
        clock.advance(by: service.deferralRetry)
        await service.tick()
        let history = try await store.scheduleRuns(task.id)
        #expect(runner.names.count == 2, "the due occurrence follows once the first is recorded")
        #expect(history.count == runner.names.count, "every delivery has its history entry")
        #expect(history.contains { $0.id == claim.runID })
        #expect(try await store.schedules().first { $0.id == task.id }?.pendingDispatch == nil)
    }

    /// B3 (Astra): a timed run's history insert fails; writes come back and the person uses Run Now before the automatic
    /// retry; then the next interval arrives. The manual run's record must not drop the timed run's waiting record, and
    /// the next claim must not overwrite the first one: three deliveries, three history entries, one per delivery, the
    /// timed run's with its own ID and outcome.
    @Test func runNowDuringAHistoryRetryKeepsTheTimedRunsRecord() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, store) = try make(clock)
        let task = try await service.create(ScheduledTask(name: "Digest", prompt: "p", rule: .interval(minutes: 5), directory: "/r", created: start))
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_run_history BEFORE INSERT ON app_schedule_run
                BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END
                """)
        }
        clock.advance(by: 300)
        await service.tick()
        #expect(runner.names == ["Digest"])
        let claim = try #require(service.task(task.id)?.pendingDispatch, "the claim is kept while its run is not recorded")
        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse_run_history") }

        try await service.runNow(task.id)
        #expect(runner.names.count == 2)
        // W16: Run Now records the waiting timed run (by its own ID) before its own run, and settles only its own marker.
        #expect(try await store.scheduleRuns(task.id).contains { $0.id == claim.runID }, "the timed run is recorded first")
        #expect(service.task(task.id)?.pendingDispatch == nil, "both runs are settled")

        clock.advance(by: 300)
        await service.tick()
        let history = try await store.scheduleRuns(task.id)
        #expect(runner.names.count == 3, "the next occurrence is delivered")
        #expect(history.count == runner.names.count, "every delivery has its history entry")
        #expect(Set(history.map(\.id)).count == history.count, "exactly one entry each")
        let first = try #require(history.first { $0.id == claim.runID }, "the timed run is in history")
        #expect(first.trigger == .scheduled && first.succeeded)
        #expect(history.filter { $0.trigger == .manual }.count == 1)
        #expect(history.filter { $0.trigger == .scheduled }.count == 2)
        #expect(try await store.schedules().first { $0.id == task.id }?.pendingDispatch == nil, "every claim is settled")
    }

    /// W16 (Astra's re-check): the history-insert fault stays active through two Run Nows after a timed run whose entry
    /// failed. Nothing is sent that could not be recorded: both Run Nows are refused while the timed run's record waits.
    /// A manual run whose own entry fails keeps its marker (its ID), refuses a further Run Now and holds back the next
    /// occurrence until it is recorded. After recovery and a restart on the same database every delivery has exactly
    /// one history entry, each manual ID included, and no claim or marker remains.
    @Test func runNowWhileHistoryCannotBeSavedNeverDeliversWithoutARecord() async throws {
        let directory = Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "projection.sqlite")
        let clock = ManualWallClock(start)
        let (service, runner, store) = try make(clock, store: try ProjectionStore(location: .file(url)))
        let task = try await service.create(ScheduledTask(name: "Digest", prompt: "p", rule: .interval(minutes: 5), directory: "/r", created: start))
        func refuseHistory() async throws {
            try await store.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER refuse_run_history BEFORE INSERT ON app_schedule_run BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END")
            }
        }
        func allowHistory() async throws {
            try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse_run_history") }
        }
        try await refuseHistory()
        clock.advance(by: 300)
        await service.tick()
        #expect(runner.names.count == 1)
        let timed = try #require(service.task(task.id)?.pendingDispatch)
        for _ in 0..<2 {
            await #expect(throws: ExtrasError.self) { try await service.runNow(task.id) }
        }
        #expect(runner.names.count == 1, "a Run Now that could not be recorded sends nothing")
        #expect(service.task(task.id)?.pendingDispatch == timed, "the timed run's claim is left alone")
        #expect(service.lastError != nil, "the storage problem stays visible")

        try await allowHistory()
        try await service.runNow(task.id)
        #expect(runner.names.count == 2, "Run Now records the waiting timed run first, then runs")
        #expect(try await store.scheduleRuns(task.id).contains { $0.id == timed.runID })

        try await refuseHistory()
        try await service.runNow(task.id)
        #expect(runner.names.count == 3, "delivered; its record waits")
        let manual = try #require(service.task(task.id)?.pendingDispatch, "the manual run keeps its marker")
        #expect(manual.trigger == .manual)
        await #expect(throws: ExtrasError.self) { try await service.runNow(task.id) }
        clock.advance(by: 300)
        await service.tick()
        #expect(runner.names.count == 3, "no later run is delivered before the manual run is recorded")
        #expect(try await store.schedules().first { $0.id == task.id }?.pendingDispatch == manual, "the marker is saved")

        try await allowHistory()
        clock.advance(by: service.deferralRetry)
        await service.tick()
        #expect(runner.names.count == 4, "the due occurrence follows once the manual run is recorded")
        service.shutdown()

        let (relaunched, again, reopened) = try make(clock, store: try ProjectionStore(location: .file(url)))
        await relaunched.start()
        clock.advance(by: 300)
        await relaunched.tick()
        let history = try await reopened.scheduleRuns(task.id)
        #expect(runner.names.count + again.names.count == 5)
        #expect(history.count == runner.names.count + again.names.count, "every delivery has its history entry")
        #expect(Set(history.map(\.id)).count == history.count, "exactly one entry each")
        #expect(history.filter { $0.trigger == .manual }.count == 2)
        #expect(history.first { $0.id == manual.runID }?.succeeded == true, "the manual run is recorded as delivered")
        #expect(relaunched.task(task.id)?.pendingDispatch == nil, "no claim or marker remains")
        relaunched.shutdown()
    }

    /// Holds the next save of a schedule row inside SQLite (a trigger calls this gate's function), so the mutation making
    /// it stays open: the test learns when the save is held (`entered`) and lets it finish (`open`). One-shot.
    final class ScheduleSaveGate: Sendable {
        private let state = Mutex<(fired: Bool, held: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, false, nil))
        private let release = DispatchSemaphore(value: 0)

        func install(on store: ProjectionStore) async throws {
            try await store.writer.write { db in
                db.add(function: DatabaseFunction("w17_hold_save", argumentCount: 0, pure: false) { [self] _ in
                    hold()
                    return nil
                })
                try db.execute(sql: "CREATE TRIGGER w17_hold BEFORE INSERT ON app_schedule BEGIN SELECT w17_hold_save(); END")
            }
        }

        /// On the database's thread, inside the write: signals `entered` and waits for `open` (the first save only).
        private func hold() {
            let waiter: CheckedContinuation<Void, Never>?? = state.withLock { state in
                guard !state.fired else { return .none }
                state.fired = true
                state.held = true
                defer { state.waiter = nil }
                return .some(state.waiter)
            }
            guard case .some(let continuation) = waiter else { return }
            continuation?.resume()
            release.wait()
        }

        func entered() async {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if state.held { return true }
                    state.waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func open() { release.signal() }
    }

    /// W17 (Astra's final re-check): the person presses Run Now while an edit of the approved task is being saved. Run
    /// Now's first check sees the approved definition; the edit (an agent's, which makes it wait for approval, or the
    /// person's own) is saved before the manual marker. Run Now must send only the definition admitted for it: it is
    /// refused, nothing is sent, no marker or history entry is left, and the agent's edit still waits for approval.
    /// The interleaving is forced by gates: the edit's save is held inside SQLite until Run Now has been admitted.
    @Test(arguments: [false, true])
    func runNowDuringAnEditNeverSendsTheEditedDefinition(_ consent: Bool) async throws {
        let (service, runner, store) = try make(ManualWallClock(start))
        let task = try await service.create(
            ScheduledTask(name: "Digest", prompt: "approved prompt", rule: .interval(minutes: 60), directory: "/r", created: start))
        #expect(task.isApprovedAsDefined)
        let gate = ScheduleSaveGate()
        try await gate.install(on: store)
        var edited = task
        edited.prompt = "edited prompt"
        let edit = Task { try await service.update(edited, consent: consent, editor: consent ? nil : SessionID("ses_agent")) }
        await gate.entered()
        #expect(service.task(task.id)?.prompt == "approved prompt", "the edit is not saved yet: Run Now is admitted on the approved one")

        let run = Task { try await service.runNow(task.id) }
        // Run Now passed its approval check and waits for the edit's serialised mutation.
        while !service.running.contains(task.id) { await Task.yield() }
        gate.open()
        let waits = try await edit.value
        #expect(waits == !consent, "an agent's edit waits for approval; the person's is approved")
        do {
            try await run.value
            Issue.record("Run Now sent a definition other than the one admitted")
        } catch let error as ExtrasError {
            #expect(error.message.contains("nothing was sent"), "\(error.message)")
        }
        #expect(runner.deliveries.isEmpty, "nothing was sent: \(runner.deliveries.map(\.prompt))")
        #expect(runner.created.isEmpty)
        #expect(service.task(task.id)?.pendingDispatch == nil, "no marker is left")
        #expect(try await store.scheduleRuns(task.id).isEmpty, "no run happened")
        #expect(service.task(task.id)?.prompt == "edited prompt")
        #expect(service.task(task.id)?.isApprovedAsDefined == consent)

        // The next Run Now sends the current approved definition, or is refused while the agent's edit waits.
        if consent {
            try await service.runNow(task.id)
            #expect(runner.deliveries.map(\.prompt).last?.hasSuffix("edited prompt") == true)
        } else {
            await #expect(throws: ExtrasError.self) { try await service.runNow(task.id) }
            try await service.revertToApproved(task.id)
            try await service.runNow(task.id)
            #expect(runner.deliveries.map(\.prompt) == ["[Scheduled task “Digest”]\napproved prompt"])
        }
    }

    /// The run was recorded but the task's own save was lost before a crash: the launch does not record it again.
    @Test func aRunRecordedBeforeACrashIsNotRecordedTwice() async throws {
        let clock = ManualWallClock(start)
        let (service, runner, store) = try make(clock)
        await service.start()
        let task = try await service.create(once("Report", at: start.addingTimeInterval(60)))
        runner.onCreate = { _ in try? await refuseScheduleUpdates(store) }
        try await waitUntil("the timer sleeps", timeout: .seconds(30)) { clock.sleeperCount > 0 }
        clock.advance(by: 60)
        try await waitUntil("the run is sent", timeout: .seconds(30)) { runner.names.count == 1 }
        try await waitUntil("the run ends", timeout: .seconds(30)) { service.running.isEmpty && service.task(task.id)?.lastRun == nil }
        service.shutdown()
        try await allowScheduleUpdates(store)
        let (relaunched, again, _) = try make(clock, store: store)
        await relaunched.start()
        let history = try await store.scheduleRuns(task.id)
        #expect(history.count == 1, "one entry, the started run")
        #expect(relaunched.task(task.id)?.lastRun?.succeeded == true)
        #expect(relaunched.task(task.id)?.pendingDispatch == nil)
        #expect(again.names.isEmpty)
        relaunched.shutdown()
    }
}
