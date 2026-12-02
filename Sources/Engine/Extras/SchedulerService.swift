import BelloCore
import Foundation
import Observation
import os

/// What a scheduled run does, injected so the scheduler is tested without a server.
@MainActor
public protocol ScheduleRunner: AnyObject {
    /// Creates a thread in `directory` (nothing is sent yet); returns once the server created it with the given mode.
    func createThread(
        directory: String, title: String, agent: String?, model: ModelSelection?, permissionMode: PermissionMode?
    ) async throws -> SessionID
    /// Sends `prompt` into a thread (queued while it runs); returns once the server accepted it.
    func send(_ prompt: String, to thread: SessionID) async throws
    /// The thread exists (not deleted).
    func threadExists(_ id: SessionID) -> Bool
}

/// BelloCode's scheduler (docs/features/orchestration-extras.md): task definitions and bounded run history in the app
/// store (`app_schedule`, `app_schedule_run`), timing from `ScheduleCalendar`, runs through a `ScheduleRunner`.
///
/// Runs happen while BelloCode is running, with or without a window. While it is quit nothing runs; at the next launch
/// (and after the Mac wakes) each overdue task runs once if its catch-up is on, else a skipped run is recorded: never a
/// burst of missed runs.
///
/// Threading: `@MainActor` (presentation state); store I/O is awaited on the store actor. The timer loop sleeps on the
/// injected `WallClock` until the earliest due time and is owned (and cancelled) by this service.
///
/// Dispatch (1.0.3, A02/A06/A09/F02/F03/F07/F12 in docs/reviews/v1.0.2-*):
/// - Ticks are single-flight: the timer, a wake from sleep, arming and launch all call `tick()`, which joins the pass
///   in flight and asks it for one more pass instead of running beside it. A pass runs in its own task, so nothing that
///   reschedules the timer can cancel a run half way.
/// - Each task is read again and decided again (enabled, approved as defined, still due) immediately before it runs.
/// - A timed occurrence is claimed durably before anything is sent: the advanced schedule (a one-off disabled) is saved
///   first, and a failed save sends nothing. A failed save afterwards cannot replay it. A manual run (Run Now) is marked
///   pending the same way, without moving the schedule, and settled by its ID (W16). A run that did not reach
///   opencode gives the occurrence back (and reuses the thread it already created when it is retried).
/// - The timer only wakes for work a pass can do: it parks while dispatch is disarmed and skips running, deferred
///   and backed-off tasks until their time.
@MainActor
@Observable
public final class SchedulerService {
    /// Every task, by name. Changes on any edit or run.
    public private(set) var tasks: [ScheduledTask] = []
    /// Projects where agents may create tasks without asking (`app_grant`).
    public private(set) var grantedProjects: Set<String> = []
    /// Tasks whose run is in flight (shown as "Running…"; a second run waits).
    public private(set) var running: Set<String> = []
    public private(set) var lastError: String?
    /// Due runs may be dispatched. The engine arms this after its first successful reconcile with opencode and disarms
    /// it while disconnected, so a launch catch-up never runs into a server that is not ready yet.
    public private(set) var isDispatchArmed = true
    /// Tasks whose due run could not reach opencode (offline): the occurrence is kept and retried, not recorded.
    public private(set) var deferred: Set<String> = []
    /// How long a deferred task waits before it is tried again while still armed.
    @ObservationIgnored public var deferralRetry: TimeInterval = 30
    /// When a task may be tried again: a deferred run, or a claim that could not be saved. One entry per task at most.
    @ObservationIgnored private var deferredUntil: [String: Date] = [:]
    /// The thread a deferred new-thread run already created, by task and the occurrence it belongs to (F12): its retry
    /// sends there instead of creating another, provided the thread was made with what the task asks for now (V05).
    /// One entry per task at most.
    @ObservationIgnored private var deferredThreads: [String: (due: Date, launch: ThreadLaunch, thread: SessionID)] = [:]
    /// A timed run whose history entry could not be saved (R07), by task: its claim stays until the entry is saved, and
    /// the task claims no later occurrence until then. One entry per task at most.
    @ObservationIgnored private var unrecorded: [String: ScheduleRun] = [:]

    @ObservationIgnored public let clock: any WallClock
    @ObservationIgnored private let store: ProjectionStore
    @ObservationIgnored public weak var runner: (any ScheduleRunner)?
    /// Called when a task needs the person's approval again (it is now pending): it changed after its approval, or a
    /// timed run was refused by the ceiling (V08; the caution says why). The hub raises a card.
    @ObservationIgnored public var needsApproval: (@MainActor (ScheduledTask, _ caution: String?) async -> Void)?
    /// What an agent thread's rules let it do (`EngineCore.permissionBreadth`), for the permission ceiling of
    /// agent-created tasks (V08). nil (tests without a server): no ceiling is recorded or checked.
    @ObservationIgnored var permissionBreadth: (@MainActor (SessionID) async -> PermissionBreadth?)?
    /// A thread's rules read from the server now, nil when they cannot be read (`EngineCore.serverPermissionBreadth`):
    /// every destination a run acts in is read with it, never from a cached mode (R09), and a deferred retry checks the
    /// thread it created with it before sending there (W11). Unset: `permissionBreadth`.
    @ObservationIgnored var serverPermissionBreadth: (@MainActor (SessionID) async -> PermissionBreadth?)?
    /// The directory a thread runs in now, read from the server; nil when it cannot be read
    /// (`EngineCore.serverSessionDirectory`). A deferred retry reuses its thread only where it was created: a session can
    /// be moved meanwhile (`POST /api/session/{id}/move`; V05). Unset (tests without a server): not checked.
    @ObservationIgnored var serverThreadDirectory: (@MainActor (SessionID) async -> String?)?
    /// The model of a new-thread run whose task names none (Settings ▸ Models ▸ Delegated threads and scheduled tasks;
    /// nil: opencode's default, or the agent's own model).
    @ObservationIgnored public var defaultModel: (@MainActor (ScheduledTask) async -> ModelSelection?)?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// The loop's current sleep; `reschedule()` cancels it so the loop recomputes its deadline. Never the loop itself.
    @ObservationIgnored private var sleeper: Task<Bool, Never>?
    /// The pass in flight (single-flight tick) and whether another pass was asked for while it ran.
    @ObservationIgnored private var pass: (id: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var passRequested = false
    @ObservationIgnored private var passCounter = 0
    /// `mutating`: a read-modify-write of a task is in progress, and the ones waiting their turn (FIFO).
    @ObservationIgnored private var isMutating = false
    @ObservationIgnored private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private let log = Logger(subsystem: "app.bellocode", category: "scheduler")

    public init(store: ProjectionStore, clock: any WallClock = SystemWallClock()) {
        self.store = store
        self.clock = clock
    }

    // MARK: Lifecycle

    /// Loads the tasks, applies the catch-up policy once (when `armed`), then keeps the timer running. With
    /// `armed: false` the definitions are shown at once and nothing runs until `setDispatchArmed(true)`.
    public func start(armed: Bool = true) async {
        guard !started else { return }
        started = true
        isDispatchArmed = armed
        do {
            tasks = try await store.schedules().sorted(by: Self.order)
            grantedProjects = try await store.grants(.schedule)
            // Tasks saved before approvals were bound to a definition: the user's own keep theirs; an agent's approved
            // task cannot prove what was approved, so it asks again (ExtrasHub raises the card).
            for var task in tasks where task.approved == nil && task.approval == .approved {
                if task.createdBy == nil { task.approved = task.definition } else { task.approval = .pending }
                try? await persist(task)
            }
            await reconcileInterruptedDispatches()
        } catch {
            lastError = "Scheduled tasks could not be read: \(error.localizedDescription)"
        }
        await tick()
        startLoop()
    }

    /// Settles every claim a crash interrupted (V04): the claim was saved, so the occurrence is spent, but its outcome
    /// was not recorded. A recorded run with the claim's ID means only the task's own save was lost. Otherwise it is
    /// recorded as failed with the reason, never sent again: the prompt may already have reached opencode, and a run
    /// must not happen twice (A02). A record that cannot be saved keeps the claim for the next launch.
    private func reconcileInterruptedDispatches() async {
        for task in tasks where task.pendingDispatch != nil {
            _ = await settleClaim(task.id, reason: "BelloCode quit while this run was starting; it was not run again, so it cannot run twice")
        }
    }

    /// Settles a task's outstanding claim whose run is not in progress and whose record is not waiting to be saved: its
    /// recorded run when history has the claim's ID, otherwise a failed record with `reason` (never sent again: the
    /// prompt may already have reached opencode). Returns false when the record cannot be saved (the claim stays).
    private func settleClaim(_ id: String, reason: String) async -> Bool {
        await mutating {
            guard var task = self.task(id), let pending = task.pendingDispatch else { return true }
            let history = (try? await store.scheduleRuns(task.id)) ?? []
            if let recorded = history.first(where: { $0.id == pending.runID }) {
                task.lastRun = recorded
            } else {
                var run = ScheduleRun(
                    scheduleID: task.id, started: pending.started, due: pending.due, trigger: pending.trigger,
                    outcome: pending.skipped.map { .skipped($0) } ?? .failed(reason), missed: pending.missed)
                run.id = pending.runID
                guard (try? await store.recordScheduleRun(run)) != nil else { return false }
                log.notice("scheduled run \(task.id, privacy: .public) settled without its outcome; recorded as failed")
                task.lastRun = run
            }
            task.pendingDispatch = nil
            try? await persist(task)
            return self.task(id)?.pendingDispatch == nil
        }
    }

    /// Arms or disarms dispatch. Arming retries deferred runs at once (their original occurrence) and applies catch-up;
    /// disarming parks the timer until dispatch is armed again (A09).
    public func setDispatchArmed(_ armed: Bool) async {
        guard armed != isDispatchArmed else { return }
        isDispatchArmed = armed
        guard started else { return }
        if armed {
            deferredUntil.removeAll()
            await tick()
        }
        reschedule()
    }

    public func shutdown() {
        loop?.cancel()
        loop = nil
        sleeper?.cancel()
        sleeper = nil
        pass?.task.cancel()
        pass = nil
        passRequested = false
        started = false
    }

    /// The one timer loop: sleeps until the next deadline (or until `reschedule()` interrupts the sleep), then ticks.
    private func startLoop() {
        guard started, loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let wake = self.nextWake()
                let clock = self.clock
                let sleeper = Task<Bool, Never> {
                    do {
                        try await clock.sleep(until: wake)
                        return true
                    } catch {
                        return false
                    }
                }
                self.sleeper = sleeper
                let reachedDeadline = await sleeper.value
                if self.sleeper == sleeper { self.sleeper = nil }
                if reachedDeadline && !Task.isCancelled { await self.tick() }
            }
        }
    }

    /// A task or the dispatch state changed: the loop recomputes its deadline. It never cancels a pass in flight (F02).
    private func reschedule() {
        sleeper?.cancel()
    }

    /// When the loop next has work: the earliest due time of a task a pass could run now (not running, not waiting out a
    /// deferral or a failed save), capped at an hour; parked while dispatch is disarmed (A09).
    private func nextWake() -> Date {
        guard isDispatchArmed else { return .distantFuture }
        let due = tasks.filter { $0.isActive && !running.contains($0.id) }.compactMap { task in
            task.nextRun.map { max($0, deferredUntil[task.id] ?? .distantPast) }
        }.min()
        // A run whose history could not be saved is tried again after its back-off (R07), even when nothing else is due.
        let retry = unrecorded.keys.compactMap { deferredUntil[$0] }.min()
        return min(due ?? .distantFuture, retry ?? .distantFuture, clock.now().addingTimeInterval(3_600))
    }

    /// Runs whatever is due now (the timer, a wake from sleep, arming, launch). Single-flight: a call while a pass is in
    /// flight asks it for one more pass and returns when that is done, so two passes never run side by side (A06, F03).
    public func tick() async {
        passRequested = true
        if let pass {
            await pass.task.value
            return
        }
        passCounter += 1
        let id = passCounter
        let task = Task { [weak self] in
            guard let self else { return }
            while self.passRequested && !Task.isCancelled {
                self.passRequested = false
                await self.runPass()
            }
            if self.pass?.id == id { self.pass = nil }
        }
        pass = (id, task)
        await task.value
    }

    /// A tick arrived while a pass was in flight and its extra pass has not started yet (tests).
    var hasPendingPass: Bool { pass != nil && passRequested }

    /// One pass. Each task is read again and decided again immediately before it runs (F07): a task disabled, edited,
    /// deleted or already run while an earlier task of this pass was starting is left alone. Due-ness is judged at the
    /// pass's start, so tasks due at the same minute all count as on time however long the earlier ones take (F02).
    private func runPass() async {
        guard isDispatchArmed else { return }
        let now = clock.now()
        for id in tasks.map(\.id) {
            guard isDispatchArmed, !Task.isCancelled else { return }
            guard !running.contains(id) else { continue }
            if let until = deferredUntil[id], until > now { continue }
            // An earlier run whose history could not be saved is recorded first; until it is, its claim stands and no
            // later occurrence is claimed (R07).
            if let run = unrecorded[id] {
                await finish(id, run: run)
                guard unrecorded[id] == nil else { continue }
            }
            // A claim left without its run or its waiting record (the record was saved but the task's own save was not)
            // is settled before any later occurrence is claimed: a claim is never overwritten (B3).
            if task(id)?.pendingDispatch != nil {
                guard await settleClaim(id, reason: "its outcome could not be recorded; it was not run again, so it cannot run twice") else {
                    deferredUntil[id] = clock.now().addingTimeInterval(deferralRetry)
                    continue
                }
            }
            guard let task = task(id), let decision = ScheduleCalendar.decide(task, now: now), let due = task.nextRun else { continue }
            switch decision {
            case .run(let trigger, let missed):
                await execute(id, trigger: trigger, due: due, missed: missed)
            case .skip(let missed):
                let run = ScheduleRun(
                    scheduleID: id, started: now, due: due, trigger: .catchUp,
                    outcome: .skipped(missed == 1 ? "missed while BelloCode was not running" : "\(missed) runs missed while BelloCode was not running"),
                    missed: missed)
                let pending = PendingDispatch(runID: run.id, due: due, started: now, trigger: .catchUp, missed: missed, skipped: ScheduleRun.skippedReason(run))
                guard await claim(id, due: due, from: now, pending: pending) != nil else { continue }
                await finish(id, run: run)
            }
        }
    }

    // MARK: Reads

    public func task(_ id: String) -> ScheduledTask? { tasks.first { $0.id == id } }

    public func tasks(inProject directory: String) -> [ScheduledTask] { tasks.filter { $0.directory == directory } }

    /// The next active run across every task.
    public var nextRun: (task: ScheduledTask, date: Date)? {
        tasks.filter(\.isActive).compactMap { task in task.nextRun.map { (task, $0) } }.min { $0.1 < $1.1 }
    }

    /// Newest first, bounded.
    public func runs(_ id: String) async -> [ScheduleRun] { (try? await store.scheduleRuns(id)) ?? [] }

    // MARK: Commands

    /// Adds a task (validated). Its first run is computed from now.
    /// `run`: the run's breadth the caller already checked (a task created under a project grant, R09), so its ceiling is
    /// the breadth the grant was checked against, not a second reading.
    @discardableResult
    public func create(_ draft: ScheduledTask, run: AcceptedBreadth = .readNow) async throws -> ScheduledTask {
        if let problem = draft.rule.problem { throw ExtrasError(problem) }
        guard !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ExtrasError("The prompt is empty.") }
        var task = draft
        // The user's own tasks and tasks created under a project grant are approved as they are now.
        task.approved = task.approval == .approved ? task.definition : nil
        task.approvedCeiling = task.approval == .approved ? await currentCeiling(task, run: run) : nil
        let now = clock.now()
        task.created = now
        task.updated = now
        task.anchor = now
        task.nextRun = ScheduleCalendar.next(after: now, rule: task.rule, timeZone: task.timeZone, anchor: now)
        if case .once = task.rule, task.nextRun == nil { throw ExtrasError("That time has already passed.") }
        try await mutatingThrowing { try await persist(task) }
        reschedule()
        return task
    }

    /// Replaces a task's definition. A changed rule or time zone re-anchors and recomputes the next run.
    ///
    /// `consent`: the user made the change (Settings), so an approved task stays approved with its new definition. An
    /// agent's change (`consent: false`) that alters the definition, or turns the task back on, puts it back to
    /// pending: it does not run until the user approves the new definition. Returns true when it now waits. `editor`:
    /// the agent thread making the change (recorded as `editedBy`, R05).
    @discardableResult
    public func update(_ edited: ScheduledTask, consent: Bool = true, editor: SessionID? = nil) async throws -> Bool {
        if let problem = edited.rule.problem { throw ExtrasError(problem) }
        // The person's edit approves the task as it is now, at the run's breadth now (V08).
        let ceiling = consent ? await currentCeiling(edited) : nil
        let waits = try await mutatingThrowing { try await apply(edited, consent: consent, ceiling: ceiling, editor: editor) }
        reschedule()
        return waits
    }

    private func apply(_ edited: ScheduledTask, consent: Bool, ceiling: PermissionMode?, editor: SessionID?) async throws -> Bool {
        guard let old = task(edited.id) else { throw ExtrasError("No scheduled task \(edited.id).") }
        var task = edited
        // The schedule's own bookkeeping is the scheduler's, never an editor's copy of it: an edit based on a copy taken
        // before a run cannot bring back the occurrence that run claimed.
        task.nextRun = old.nextRun
        task.lastRun = old.lastRun
        task.anchor = old.anchor
        task.created = old.created
        task.approved = old.approved
        task.approval = old.approval
        task.pendingDispatch = old.pendingDispatch
        task.approvedCeiling = old.approvedCeiling
        task.refusedOccurrence = old.refusedOccurrence
        task.enabledByAgent = old.enabledByAgent
        // Who last changed it is the scheduler's record too; an agent other than the creator is recorded (R05).
        if let editor, editor != old.createdBy { task.editedBy = editor } else { task.editedBy = old.editedBy }
        if consent {
            if task.approval == .approved {
                task.approved = task.definition
                task.approvedCeiling = ceiling
            }
            // The person turned it on or off: that is theirs, so declining the agent's change keeps it.
            if task.enabled != old.enabled { task.enabledByAgent = nil }
        } else if task.definition != old.approved || (task.enabled && !old.enabled) {
            task.approval = .pending
        }
        // An agent's change that turns it on is remembered until answered, so declining it pauses the task again even
        // when the same change also altered the definition (R05). Turned off again, there is nothing to undo.
        if !consent, task.enabled, !old.enabled { task.enabledByAgent = true }
        if !task.enabled { task.enabledByAgent = nil }
        let now = clock.now()
        task.updated = now
        if task.rule != old.rule || task.timeZoneID != old.timeZoneID || (task.enabled && !old.enabled) {
            task.anchor = now
            task.nextRun = ScheduleCalendar.next(after: now, rule: task.rule, timeZone: task.timeZone, anchor: now)
        }
        try await persist(task)
        return task.approval == .pending
    }

    public func setEnabled(_ id: String, _ enabled: Bool) async throws {
        guard var task = task(id) else { return }
        task.enabled = enabled
        try await update(task)
    }

    /// Deletes a task (its run history too). Returns it so the caller can offer Undo (`restore`).
    @discardableResult
    public func delete(_ id: String) async throws -> ScheduledTask? {
        let task = try await mutatingThrowing { () async throws -> ScheduledTask? in
            guard let task = self.task(id) else { return nil }
            try await store.deleteSchedule(id)
            tasks.removeAll { $0.id == id }
            deferred.remove(id)
            deferredUntil[id] = nil
            deferredThreads[id] = nil
            unrecorded[id] = nil
            return task
        }
        reschedule()
        return task
    }

    /// Undo of `delete`: the same task, next run recomputed from now (run history is not restored).
    public func restore(_ task: ScheduledTask) async throws {
        var restored = task
        restored.pendingDispatch = nil
        let now = clock.now()
        if let next = restored.nextRun, next <= now {
            restored.nextRun = ScheduleCalendar.next(after: now, rule: restored.rule, timeZone: restored.timeZone, anchor: restored.anchor)
        }
        try await mutatingThrowing { try await persist(restored) }
        reschedule()
    }

    /// Runs a task now ("Run Now"); its schedule is unchanged. Like a timed run it is marked pending (with its ID)
    /// before anything is sent and settled by that ID, so every delivery gets exactly one history entry (W16): an
    /// earlier run whose record is not saved yet is recorded first, and while it cannot be, or the marker cannot be
    /// saved, nothing is sent and this throws. It sends only the definition approved when it was pressed: an edit saved
    /// before its marker (an agent's, pending approval) is refused, not sent (W17).
    public func runNow(_ id: String) async throws {
        guard let task = task(id) else { throw ExtrasError("No scheduled task \(id).") }
        guard task.isApprovedAsDefined else { throw ExtrasError("This task waits for your approval.") }
        guard !running.contains(id) else { throw ExtrasError("It is already running.") }
        let now = clock.now()
        if let refusal = await execute(id, trigger: .manual, due: now, missed: 0) { throw ExtrasError(refusal) }
    }

    /// Approves an agent-created task as the card showed it (and, with `always`, lets agents create tasks in its
    /// project without asking; edits still ask). `digest` is the definition the card showed: if the task changed since,
    /// nothing is approved. `run`: the run's breadth the card showed (R09), which the ceiling is bound to; Settings
    /// reads it now.
    public func approve(_ id: String, digest: String?, always: Bool, run: AcceptedBreadth = .readNow) async throws {
        try await mutatingThrowing {
            guard var task = task(id) else { throw ExtrasError("That scheduled task no longer exists.") }
            guard let digest, digest == task.definition.digest else {
                throw ExtrasError("“\(task.name)” changed after this card was shown; nothing was approved. The current version has its own card.")
            }
            task.approval = .approved
            task.approved = task.definition
            task.enabledByAgent = nil
            // The person approves the run as broad as they were shown it (V08, R09): a later widening asks again.
            task.approvedCeiling = await currentCeiling(task, run: run)
            // R04: a one-off whose only occurrence the ceiling refused runs it now that the person said yes.
            if task.refusedOccurrence != nil {
                task.refusedOccurrence = nil
                task.enabled = true
                task.nextRun = clock.now()
            }
            if always { try await setProjectGrant(task.directory, true) }
            try await persist(task)
        }
        reschedule()
    }

    /// Declining an agent's change: back to the definition the user approved (approved again), or nil when there was
    /// never one (the caller deletes the task). With nothing to revert (an agent turned it back on, or a timed run was
    /// refused by the ceiling, V08) declining pauses it, so the declined run does not happen anyway. A change that turned
    /// a paused task back on is declined as a whole: the task is paused again as well as reverted (R05).
    @discardableResult
    public func revertToApproved(_ id: String) async throws -> ScheduledTask? {
        let reverted = try await mutatingThrowing { () async throws -> ScheduledTask? in
            guard var task = task(id), let approved = task.approved else { return nil }
            let ruleChanged = approved.rule != task.rule || approved.timeZoneID != task.timeZoneID
            if task.definition == approved || task.enabledByAgent == true { task.enabled = false }
            task.enabledByAgent = nil
            task.refusedOccurrence = nil
            task.definition = approved
            task.approval = .approved
            if ruleChanged {
                let now = clock.now()
                task.anchor = now
                task.nextRun = ScheduleCalendar.next(after: now, rule: task.rule, timeZone: task.timeZone, anchor: now)
            }
            try await persist(task)
            return task
        }
        reschedule()
        return reverted
    }

    public func setProjectGrant(_ directory: String, _ granted: Bool) async throws {
        try await store.setGrant(.schedule, scope: directory, granted: granted)
        if granted { grantedProjects.insert(directory) } else { grantedProjects.remove(directory) }
    }

    // MARK: Running

    /// Returns why a manual run sent nothing because it could not be recorded (W16), or because its definition or
    /// approval changed after it was admitted (W17); nil otherwise.
    @discardableResult
    private func execute(_ id: String, trigger: ScheduleRun.Trigger, due: Date, missed: Int) async -> String? {
        guard var task = task(id), !running.contains(id) else { return nil }
        // The definition must be exactly the approved one (whatever path changed it).
        guard task.isApprovedAsDefined else {
            await mutating {
                guard var current = self.task(id), !current.isApprovedAsDefined else { return }
                current.approval = .pending
                try? await persist(current)
                task = current
            }
            let run = ScheduleRun(
                scheduleID: id, started: clock.now(), due: due, trigger: trigger,
                outcome: .failed("it changed after it was approved; it waits for approval"), missed: missed)
            try? await store.recordScheduleRun(run)
            reschedule()
            await needsApproval?(task, nil)
            return nil
        }
        running.insert(id)
        defer {
            running.remove(id)
            reschedule()
        }
        let started = clock.now()
        let runID = ScheduleRun.makeID()
        // A timed run claims its occurrence durably before anything is sent (A02): if that cannot be saved nothing is
        // sent, and once it is saved no later failure can make the same occurrence due again. The claim records the
        // run as pending in the same write, so a crash before its outcome is recorded is found at launch (V04).
        var claimed: ScheduledTask?
        if trigger != .manual {
            let pending = PendingDispatch(runID: runID, due: due, started: started, trigger: trigger, missed: missed)
            guard let advanced = await claim(id, due: due, from: started, pending: pending) else { return nil }
            claimed = advanced
            task = advanced
        } else {
            // A manual run is marked the same way, without moving the schedule (W16). An earlier run's record still
            // waiting, or a leftover marker, is settled first; a marker is never overwritten or cleared by another run.
            let unsaved = "Its run history cannot be saved right now, so nothing was sent (a run is never delivered without its record). Try again in a moment."
            if let run = unrecorded[id] {
                await finish(id, run: run)
                guard unrecorded[id] == nil else { return unsaved }
            }
            if self.task(id)?.pendingDispatch != nil {
                guard await settleClaim(id, reason: "its outcome could not be recorded; it was not run again, so it cannot run twice") else { return unsaved }
            }
            let pending = PendingDispatch(runID: runID, due: due, started: started, trigger: trigger, missed: missed)
            switch await mark(id, pending: pending, admitted: task.definition) {
            case .marked(let marked): task = marked
            case .unsaved: return unsaved
            case .changed(let reason): return reason
            }
        }
        // The ceiling is checked again at each timed run (V08), after the claim and immediately before anything is
        // sent: a destination thread widened since the approval (or a task approved before the check existed) gets
        // nothing. A destination whose rules cannot be read from the server now is not sent to either: the occurrence
        // waits for a reading, as for an unreachable server (R09). The person's Run Now is theirs to make; an agent's
        // Run Now was checked by the hub.
        var refusal: String?
        var unverified = false
        if trigger != .manual {
            switch await ceilingCheck(task) {
            case .within: break
            case .refused(let reason): refusal = reason
            case .unverified: unverified = true
            }
        }
        // A retry of an occurrence whose thread was created before opencode became unreachable sends there (F12), only
        // to a thread made for this task as it is now (V05) and still running with the task's mode on the server (W11).
        var reusable: SessionID?
        if refusal == nil, !unverified, trigger != .manual, case .newThread = task.destination, let runner, let reuse = deferredThreads[id],
            reuse.due == due, reuse.launch == ThreadLaunch(task), runner.threadExists(reuse.thread)
        {
            switch await reuseDecision(task, thread: reuse.thread) {
            case .reuse: reusable = reuse.thread
            case .createAnew: break
            case .refuse(let reason): refusal = reason
            }
        }
        let outcome: ScheduleRun.Outcome
        var unreachable = unverified || (refusal == nil && runner == nil)
        var createdThread: SessionID?
        if let refusal {
            outcome = .failed(refusal)
        } else if unverified {
            outcome = .failed("its destination thread's permissions could not be read")
        } else if let runner {
            let prompt = "[Scheduled task “\(task.name)”]\n" + task.prompt
            do {
                switch task.destination {
                case .newThread:
                    // The thread a deferred retry may reuse (above); otherwise a new one, and a stale one receives nothing.
                    let thread: SessionID
                    if let reusable {
                        thread = reusable
                    } else {
                        let title = "\(task.name) · \(Self.runTitle(started, timeZone: task.timeZone))"
                        var model = task.model
                        if model == nil, let defaultModel { model = await defaultModel(task) }
                        thread = try await runner.createThread(
                            directory: task.directory, title: title, agent: task.agent, model: model, permissionMode: task.permissionMode)
                    }
                    createdThread = thread
                    try await runner.send(prompt, to: thread)
                    outcome = .started(thread)
                case .thread(let thread):
                    if runner.threadExists(thread) {
                        try await runner.send(prompt, to: thread)
                        outcome = .started(thread)
                    } else {
                        outcome = .failed("its thread no longer exists")
                    }
                }
            } catch {
                unreachable = Self.isDeferrable(error)
                outcome = .failed(ExtrasError.message(error))
            }
        } else {
            outcome = .failed("BelloCode is not connected")
        }
        // Nothing reached opencode: give this occurrence back (nextRun, enabled one-off) and try again later instead of
        // recording a failure that advances or disables the task. A manual run reports the failure as before.
        if unreachable, let claimed {
            log.info("scheduled run \(task.id, privacy: .public) deferred: opencode unreachable or its destination unverified")
            deferredUntil[id] = clock.now().addingTimeInterval(deferralRetry)
            if let createdThread { deferredThreads[id] = (due, ThreadLaunch(task), createdThread) }
            if await giveBack(id, due: due, claimed: claimed) {
                deferred.insert(id)
                return nil
            }
            // The occurrence could not be given back (storage): it is spent; record why rather than keep it pending.
            deferredUntil[id] = nil
            deferredThreads[id] = nil
            var run = ScheduleRun(
                scheduleID: id, started: started, due: due, trigger: trigger,
                outcome: .failed("opencode was unreachable and the retry could not be saved"), missed: missed)
            run.id = runID
            await finish(id, run: run)
            return nil
        }
        if trigger != .manual {
            deferred.remove(id)
            deferredUntil[id] = nil
            deferredThreads[id] = nil
        }
        log.info("scheduled run \(task.id, privacy: .public): \(trigger.rawValue, privacy: .public)")
        var run = ScheduleRun(scheduleID: task.id, started: started, due: due, trigger: trigger, outcome: outcome, missed: missed)
        run.id = runID
        await finish(task.id, run: run)
        if let refusal { await holdForApproval(id, caution: refusal, refused: due) }
        return nil
    }

    // MARK: Permission ceiling (V08)

    /// What a run of `task` may do: a new thread has the task's mode (none: no rules, everything allowed); a message
    /// into a thread acts under that thread's rules, read from the server now. nil: they cannot be read (R09), never a
    /// cached mode.
    private func runBreadth(_ task: ScheduledTask) async -> PermissionBreadth? {
        switch task.destination {
        case .newThread: PermissionBreadth(created: task.permissionMode)
        case .thread(let thread): await (serverPermissionBreadth ?? permissionBreadth)?(thread)
        }
    }

    /// The ceiling an agent-created task gets when it is approved now: the broader of the asking agents' mode (what they
    /// could do themselves, the creation-time check) and the run's breadth the person accepted (`run`: shown on the card
    /// or checked for the grant, else read now; R09). nil for the person's own tasks, and when that breadth was not
    /// verified: no ceiling is stored, so the agents' mode stands in and a broader run asks again, never Full access by
    /// default (R09).
    private func currentCeiling(_ task: ScheduledTask, run accepted: AcceptedBreadth = .readNow) async -> PermissionMode? {
        guard let agents = await agentsRank(task) else { return nil }
        let runRank: Int
        switch accepted {
        case .readNow:
            guard let run = await runBreadth(task) else { return nil }
            runRank = PermissionCeiling.targetRank(run)
        case .shown(let mode):
            guard let mode else { return nil }
            runRank = PermissionCeiling.rank(mode)
        }
        return PermissionCeiling.order[max(agents.rank, runRank)]
    }

    /// The mode of the agents behind an agent-created task: its creator's, or (R05) the narrower of its creator's and
    /// the agent's that last changed it, so an edit by a narrower agent is not approved at its creator's breadth. Read
    /// now; unknown counts as Ask. nil: the person's own task, or no server.
    private func agentsRank(_ task: ScheduledTask) async -> (rank: Int, text: String)? {
        guard let creator = task.createdBy, let permissionBreadth else { return nil }
        let own = await permissionBreadth(creator)
        var result = (rank: PermissionCeiling.callerRank(own), text: "the thread that created it (\(own?.label ?? "unknown"))")
        if let editor = task.editedBy {
            let edited = await permissionBreadth(editor)
            let rank = PermissionCeiling.callerRank(edited)
            if rank < result.rank { result = (rank, "the thread that last changed it (\(edited?.label ?? "unknown"))") }
        }
        return result
    }

    /// The ceiling a timed run of an agent-created task is held to: the one approved for it, or (a task approved before
    /// the ceiling was recorded) its agents' current mode (`agentsRank`), failing closed when that is unknown. nil: no ceiling (the
    /// person's own task, or no server).
    private func ceiling(_ task: ScheduledTask) async -> (rank: Int, text: String)? {
        guard task.createdBy != nil, permissionBreadth != nil else { return nil }
        if let ceiling = task.approvedCeiling { return (PermissionCeiling.rank(ceiling), "the \(ceiling.rawValue) approved for it") }
        return await agentsRank(task)
    }

    enum CeilingCheck: Equatable {
        case within
        /// Broader than its ceiling: not sent, and the task asks again.
        case refused(String)
        /// The destination's rules cannot be read now (R09): not sent, the occurrence waits for a reading.
        case unverified
    }

    /// Whether a timed run of an agent-created task may be sent: it may not when it is now broader than its approved
    /// ceiling, nor while its destination's rules cannot be read. A destination thread that no longer exists is left
    /// to the run's own check.
    private func ceilingCheck(_ task: ScheduledTask) async -> CeilingCheck {
        guard task.createdBy != nil, permissionBreadth != nil else { return .within }
        if case .thread(let thread) = task.destination, runner?.threadExists(thread) == false { return .within }
        guard let run = await runBreadth(task) else { return .unverified }
        guard let limit = await ceiling(task), PermissionCeiling.targetRank(run) > limit.rank else { return .within }
        let subject = switch task.destination {
        case .newThread: "its new thread would run with \(run.label)"
        case .thread(let thread): "its destination thread \(thread.rawValue) now runs with \(run.label)"
        }
        return .refused("not sent: \(subject), broader than \(limit.text); it waits for your approval")
    }

    enum ReuseDecision: Equatable {
        case reuse
        case createAnew
        case refuse(String)
    }

    /// W11: whether a deferred retry may send into the thread it created for this occurrence, by that thread's location
    /// and rules read from the server now (anything may have changed them while opencode was unreachable). Moved to
    /// another directory, or a location that cannot be read: a new thread, as for a new dispatch, and the old one
    /// receives nothing (V05). The task's mode: reuse it. Rules broader than the approved ceiling (an agent's task):
    /// refused, and the task asks for approval again, as for a destination thread widened after its approval (V08).
    /// Other rules, or rules that cannot be read: a new thread.
    private func reuseDecision(_ task: ScheduledTask, thread: SessionID) async -> ReuseDecision {
        if let locate = serverThreadDirectory {
            guard let directory = await locate(thread), Self.sameDirectory(directory, task.directory) else { return .createAnew }
        }
        guard let read = serverPermissionBreadth ?? permissionBreadth else { return .reuse }
        guard let actual = await read(thread) else { return .createAnew }
        if let limit = await ceiling(task), PermissionCeiling.targetRank(actual) > limit.rank {
            return .refuse(
                "not sent: the thread it created for this run, \(thread.rawValue), now runs with \(actual.label), broader than \(limit.text); it waits for your approval")
        }
        return actual == PermissionBreadth(created: task.permissionMode) ? .reuse : .createAnew
    }

    /// A timed run was refused by the ceiling: the task waits for the person's approval (a card, as at creation). A
    /// one-off whose claim turned it off keeps the refused occurrence, so approving it runs it (R04).
    private func holdForApproval(_ id: String, caution: String, refused due: Date) async {
        let held: ScheduledTask? = await mutating {
            guard var task = self.task(id) else { return nil }
            task.approval = .pending
            if !task.enabled, task.nextRun == nil { task.refusedOccurrence = due }
            try? await persist(task)
            return task
        }
        reschedule()
        if let held { await needsApproval?(held, "⚠︎ A timed run was " + caution + ".") }
    }

    /// Moves the task past `due` (a past one-off is disabled) and saves it, provided `due` is still its active
    /// occurrence. Returns the saved task, or nil: no longer due, or the save failed, in which case the task backs off
    /// for `deferralRetry` instead of being retried at once (A09) and `lastError` says why.
    private func claim(_ id: String, due: Date, from now: Date, pending: PendingDispatch) async -> ScheduledTask? {
        await mutating {
            // An unsettled claim (an earlier occurrence whose record is not saved yet) is never overwritten (B3).
            guard var task = self.task(id), task.isActive, task.nextRun == due, task.pendingDispatch == nil else { return nil }
            task.nextRun = ScheduleCalendar.next(after: now, rule: task.rule, timeZone: task.timeZone, anchor: task.anchor)
            if task.nextRun == nil { task.enabled = false }
            task.pendingDispatch = pending
            do {
                try await persist(task)
                return task
            } catch {
                log.error("scheduled run \(id, privacy: .public) not started: its occurrence could not be saved")
                deferredUntil[id] = clock.now().addingTimeInterval(deferralRetry)
                return nil
            }
        }
    }

    private enum ManualMark {
        case marked(ScheduledTask)
        /// Another run's marker is outstanding, or the save failed.
        case unsaved
        /// The definition or its approval changed after this run was admitted: nothing is sent (W17).
        case changed(String)
    }

    /// Marks a manual run pending (its ID saved on the task) before anything is sent, the schedule unchanged (W16).
    /// The run sends only the definition admitted for it (`admitted`, approved when Run Now was pressed): read again
    /// inside the serialised mutation, the task must still be approved as defined and define exactly that, or nothing is
    /// marked or sent (W17). An agent's edit saved in between (its approval pending) is never dispatched.
    private func mark(_ id: String, pending: PendingDispatch, admitted: ScheduleDefinition) async -> ManualMark {
        await mutating {
            guard var task = self.task(id) else { return .changed("That scheduled task no longer exists.") }
            guard task.isApprovedAsDefined else { return .changed("This task changed and waits for your approval; nothing was sent.") }
            guard task.definition == admitted else {
                return .changed("This task changed as it was starting; nothing was sent. Run it again to send the current version.")
            }
            guard task.pendingDispatch == nil else { return .unsaved }
            task.pendingDispatch = pending
            do {
                try await persist(task)
                return .marked(task)
            } catch {
                log.error("manual run \(id, privacy: .public) not started: its marker could not be saved")
                return .unsaved
            }
        }
    }

    /// Undoes `claim` after a run that did not reach opencode, unless the task was changed in between (then the change
    /// wins). Returns false when the occurrence could not be given back.
    private func giveBack(_ id: String, due: Date, claimed: ScheduledTask) async -> Bool {
        await mutating {
            guard var task = self.task(id), task.nextRun == claimed.nextRun, task.enabled == claimed.enabled,
                  task.pendingDispatch?.runID == claimed.pendingDispatch?.runID
            else { return false }
            task.nextRun = due
            task.enabled = true
            task.pendingDispatch = nil
            do {
                try await persist(task)
                return true
            } catch {
                return false
            }
        }
    }

    /// Records a run on the task (a thread that no longer exists disables the task, so it does not fail forever). The
    /// schedule itself was already moved on by `claim`. The claim of a timed run (the marker of a manual one, W16) is
    /// cleared only once its history entry is saved (R07): otherwise the run is kept and recorded again on a later pass,
    /// and until then the task claims no further occurrence, so a run is never delivered without its record (and a
    /// launch still finds the claim).
    /// Everything is settled by the run's own ID (B3): another run recorded meanwhile (Run Now) neither drops the
    /// waiting record nor clears the claim.
    private func finish(_ id: String, run: ScheduleRun) async {
        await mutating {
            let settlesClaim = self.task(id)?.pendingDispatch?.runID == run.id
            do {
                try await store.recordScheduleRun(run)
                if unrecorded[id]?.id == run.id { unrecorded[id] = nil }
            } catch {
                lastError = "Scheduled runs are not being recorded: \(error.localizedDescription)"
                if settlesClaim {
                    log.error("scheduled run \(id, privacy: .public) not recorded; its claim is kept")
                    unrecorded[id] = run
                    deferredUntil[id] = clock.now().addingTimeInterval(deferralRetry)
                }
                // The task row is left alone, so saving it cannot clear the visible storage error (W16).
                return
            }
            guard var task = self.task(id) else { return }
            task.lastRun = run
            if settlesClaim { task.pendingDispatch = nil }
            if case .failed(let reason) = run.outcome, reason == "its thread no longer exists" { task.enabled = false }
            try? await persist(task)
        }
        reschedule()
    }

    /// Serialises read-modify-write of the task list: each mutation reads the current task after the one before it
    /// was saved, so a claim, a give-back, a recorded run and the person's edit never overwrite each other.
    private func mutating<T>(_ body: () async -> T) async -> T {
        if isMutating {
            await withCheckedContinuation { mutationWaiters.append($0) }
        } else {
            isMutating = true
        }
        defer {
            if mutationWaiters.isEmpty { isMutating = false } else { mutationWaiters.removeFirst().resume() }
        }
        return await body()
    }

    private func mutatingThrowing<T>(_ body: () async throws -> T) async throws -> T {
        let result: Result<T, any Error> = await mutating {
            do { return .success(try await body()) } catch { return .failure(error) }
        }
        return try result.get()
    }

    /// opencode was not reached (no endpoint, connection refused, 503): retrying cannot run the prompt twice. A timeout or
    /// an unknown delivery may have reached it, and a rejection is permanent, so those are recorded as failures.
    static func isDeferrable(_ error: any Error) -> Bool {
        switch EngineError.from(error) {
        case .offline, .cancelled: true
        default: false
        }
    }

    private func persist(_ task: ScheduledTask) async throws {
        do {
            try await store.saveSchedule(task)
            lastError = nil
        } catch {
            lastError = "Scheduled tasks are not being saved: \(error.localizedDescription)"
            throw ExtrasError(lastError ?? "")
        }
        if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index] = task } else { tasks.append(task) }
        tasks.sort(by: Self.order)
    }

    /// Name (case-insensitive), then ID. The tie-break uses the same equality as the primary key, so names that differ
    /// only in case still form a strict weak ordering.
    static func order(_ lhs: ScheduledTask, _ rhs: ScheduledTask) -> Bool {
        let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        return comparison == .orderedAscending || (comparison == .orderedSame && lhs.id < rhs.id)
    }

    /// The same directory, symlinks and `.`/`..` resolved (the server may report the path it resolved).
    static func sameDirectory(_ lhs: String, _ rhs: String) -> Bool {
        func canonical(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        return lhs == rhs || canonical(lhs) == canonical(rhs)
    }

    static func runTitle(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.dateFormat = "d MMM HH:mm"
        return formatter.string(from: date)
    }
}

/// The run's breadth an approval accepts (R09): read now (Settings, the person's own edits), or the one the card showed
/// or the grant was checked against, as a mode (`PermissionCeiling.targetRank`; nil: it could not be read, and no
/// ceiling is stored).
public enum AcceptedBreadth: Sendable, Equatable {
    case readNow
    case shown(PermissionMode?)
}

/// What a scheduled run's new thread was created with (V05): a deferred retry reuses that thread only while the task
/// still asks for the same.
struct ThreadLaunch: Equatable {
    var directory: String
    var agent: String?
    var model: ModelSelection?
    var permissionMode: PermissionMode?

    init(_ task: ScheduledTask) {
        directory = task.directory
        agent = task.agent
        model = task.model
        permissionMode = task.permissionMode
    }
}

extension ScheduleRun {
    /// The reason of a skipped run (nil for any other outcome).
    static func skippedReason(_ run: ScheduleRun) -> String? { if case .skipped(let reason) = run.outcome { reason } else { nil } }
}
