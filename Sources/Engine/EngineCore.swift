import BelloCore
import Foundation
import OpenCodeKit

/// Everything the presentation layer needs at launch, read from the cache before any server answers.
public struct EngineSnapshot: Sendable {
    public var projects: [BelloCore.Project]
    public var registry: [ProjectEntry]
    public var sessions: [Session]
    public var statuses: [SessionID: SessionAttention]
    public var attention: AttentionSummary
    public var catalogs: [Catalog]
    public var connection: ConnectionStatus
    public var syncGaps = SyncGaps()
    /// Every thread's sidebar organisation (threads without app state are absent: `.none`).
    public var organisation: [SessionID: ThreadOrganisation] = [:]
    public var organisationRules: OrganisationRules = .default
}

/// A thread as it opens: the newest window of messages plus everything pinned around the composer.
public struct ThreadSnapshot: Sendable {
    public var session: Session?
    public var status: SessionAttention?
    /// Oldest first.
    public var messages: [Message]
    /// Older messages exist (in the cache or on the server).
    public var hasOlder: Bool
    public var pending: [PendingRequest]
    public var queue: [QueuedPrompt]
    /// Sends whose delivery is unknown or that a retry found not sent, oldest first.
    public var unconfirmed: [UnconfirmedSend] = []
    public var ui: ThreadUIState
}

/// A send whose answers were all lost: opencode may or may not have admitted it. Kept (with its prompt ID) until a check
/// finds it on the server, a retry under the same ID is answered, or the server definitively refuses it.
public struct UnconfirmedSend: Hashable, Sendable, Identifiable {
    public enum State: Hashable, Sendable {
        /// Not known whether opencode has it. Offer Retry (same ID; at most once on the server).
        case unknown
        /// A check or retry is in flight.
        case checking
        /// opencode answered and does not have it: definitively not sent. Offer to put the text back in the composer.
        case notSent(String)
    }

    /// The prompt ID: opencode's user message ID once delivered.
    public var id: MessageID
    public var sessionID: SessionID
    public var text: String
    /// It was a follow-up for a running turn (queue or steer), not a direct send.
    public var isFollowUp: Bool
    public var state: State
}

/// A page of older messages, oldest first.
public struct OlderMessages: Sendable {
    public var messages: [Message]
    public var hasOlder: Bool
}

/// The engine's actor: owns the in-memory projection, the event loop, resync, write-behind persistence and commands.
///
/// Threading: everything here is isolated to this actor (off the main actor). Network and database calls are awaited;
/// state is only changed in synchronous sections after an await, re-checking the sync generation and cancellation
/// first (AGENTS.md rule 8). Every task it starts is stored and cancelled by `stop()` (rule 9).
///
/// Data flow: EventHub → `EventPipeline` (dedupe, coalesce, reduce) → `commit` → ChangeBus (live, to presentation
/// models) and write-behind batches to the `ProjectionStore`. On every `.resync` it rebuilds from the list endpoints.
actor EngineCore {
    let store: ProjectionStore
    let configuration: EngineConfiguration
    private var bus: ChangeBus { store.changes }
    private var time: any TimeSource { configuration.time }

    private var pipeline: EventPipeline
    private var ids = IdentifierFactory()
    private(set) var connection: ConnectionStatus = .cached
    /// Lists the last resync (or gap retry) could not read; their last-known rows are kept.
    private(set) var syncGaps = SyncGaps()
    private var statuses: [SessionID: SessionAttention] = [:]
    private var summary = AttentionSummary.empty
    private var catalogs: [String: Catalog] = [:]

    private var hub: EventHub?
    private var eventTask: Task<Void, Never>?
    private var deltaTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?
    /// A write is in flight (at most one); callers of `flushWrites` wait in `writeWaiters` until it ends.
    private var writing = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    private var consecutiveWriteFailures = 0
    private var failedCacheWrites = 0
    /// Failed attempts after which a batch's opencode-cache rows are dropped for a resync (app-owned rows never are).
    let cacheWriteAttempts = 3
    private(set) var storage: StorageStatus = .ok
    private var effectTask: Task<Void, Never>?
    private var backgroundTasks: [Int: Task<Void, Never>] = [:]
    private var nextTaskID = 0
    private var pendingWrites = StoreBatch()
    private var effectQueue: [SyncEffect] = []
    /// Wakes the Auto service when requests enter triage (a signal only: the requests stay in the projection state, so
    /// nothing is lost when signals coalesce).
    private var autoTriageSignal: AsyncStream<Void>.Continuation?
    /// "An open request was answered after one was refused for the limit" (R6): a card that could not be shown then
    /// (a scheduled task waiting for approval) is raised now. Coalescing; one listener (`ExtrasHub`).
    private var appRequestSlotSignal: AsyncStream<Void>.Continuation?
    private var appRequestRefusedSinceFree = false
    /// Risk notices not yet taken by the Auto service (bounded; overflow is counted and shown, never silent).
    private var riskNoticeOutbox: [RiskNoticeEvent] = []
    private var riskNoticesDropped = 0
    private let effectLimit = 512
    private var openThreads: [SessionID: Int] = [:]
    /// Optimistic sessions not yet acknowledged; a resync must not delete them.
    private var creatingSessions: Set<SessionID> = []
    /// Per-session chain of permission-policy transitions (agent, mode): one at a time, and sends wait for it (S2/Q1
    /// in docs/reviews/deep-review-1.md).
    private var policyChains: [SessionID: Task<Void, Never>] = [:]
    /// Sessions whose effective rules the server did not confirm: nothing is sent and no app wake starts a run until a
    /// mode change succeeds or a read shows current rules. Published to `EngineRoot.unconfirmedPolicies` (shown).
    private var policyUncertain: Set<SessionID> = [] {
        didSet { if policyUncertain != oldValue { policyStateSignal?.yield(policyUncertain) } }
    }
    private var policyStateSignal: AsyncStream<Set<SessionID>>.Continuation?
    /// Threads whose rules upgrade was written but could not be read back (FV06): not blocked (their rules are their
    /// mode's, old or new), checked again at the next rebuild. Bounded by the sessions the engine knows.
    private(set) var rulesUpgradeUnconfirmed: Set<SessionID> = []
    /// Threads known to have outdated rules whose upgrade did not establish current ones: the write failed and could not
    /// be read back (R12), or the upgrade's own read of the thread failed (B4). Their old rules may still be in force,
    /// so they are blocked (`policyUncertain`) until a read shows current rules (the next rebuild) or the person chooses
    /// the mode again. Bounded by the sessions the engine knows.
    private var rulesUpgradeRefused: Set<SessionID> = []
    /// Reads of an upgraded thread's rules before the result counts as unconfirmed, and the pause before each retry.
    var rulesConfirmAttempts = 3
    var rulesConfirmPause: Duration = .milliseconds(300)
    /// Prompts the server admitted (HTTP answer) while a resync was reading the inbox: its snapshot may predate them,
    /// so its reconcile must not remove them. Cleared when a snapshot fetch starts; bounded by the sends made during one.
    private var admittedDuringSync: Set<MessageID> = []
    /// Incremented by every resync; async work started under an older generation is discarded.
    private var syncGeneration = 0
    private var dynamicGeneration = 0
    private var lastDynamicURL: URL?
    private var started = false
    /// Server clock minus local clock, from the latest event timestamp. Optimistic IDs and times use the server's
    /// clock so they sort correctly against what it creates (zero for a local server; large for the mock's virtual
    /// clock).
    private var serverClockOffset: Double = 0
    /// The pid `/api/info` reported at the last resync, to tell a reconnect from a server restart.
    private var serverPID: Int?
    /// The last resync found a different server process: locally streamed text from the old one is discarded.
    private var serverRestarted = false
    /// Sends whose answers were lost, with the request to resend under the same ID (bounded by `unconfirmedLimit`).
    private var unconfirmed: [MessageID: (send: UnconfirmedSend, request: PromptRequest, order: Int)] = [:]
    private var unconfirmedOrder = 0
    let unconfirmedLimit = 32
    /// Sends recorded in the durable outbox (`app_outbox`) and not yet settled: in flight, unknown or not sent.
    private var outbox: [MessageID: OutboxEntry] = [:]
    let outboxLimit = 64
    /// Sessions whose metadata this app is updating, and updates waiting their turn (C9).
    private var metadataBusy: Set<SessionID> = []
    private var metadataWaiters: [SessionID: [CheckedContinuation<Void, Never>]] = [:]

    /// Counters for tests and diagnostics.
    struct Statistics: Sendable {
        var events = 0
        var resyncs = 0
        var writeBatches = 0
        var writeFailures = 0
        var cacheWritesDropped = 0
        /// Times the app request rows waiting to be written were compacted into a snapshot (A16).
        var appRequestWritesCompacted = 0
        /// New app requests refused because `openAppRequestLimit` were open (A16).
        var appRequestsRefused = 0
        var duplicatesDropped = 0
        /// Events fully reduced and committed (after `events`, which counts receipt).
        var eventsApplied = 0
        /// Threads whose stored permission rules were brought up to their mode's current rules.
        var rulesUpgraded = 0
    }

    private(set) var statistics = Statistics()

    init(configuration: EngineConfiguration, store: ProjectionStore) {
        self.configuration = configuration
        self.store = store
        storage = store.recovery == .none ? .ok : .recovered(store.recovery)
        pipeline = EventPipeline(
            state: ProjectionState(messageCapacity: configuration.messageCacheCapacity), cadence: configuration.streamCadence)
    }

    // MARK: - Lifecycle

    /// Loads the cache into memory. Called before connecting, so the UI shows cached content at once.
    func loadCache() async throws -> EngineSnapshot {
        let signpost = EngineSignposts.database.beginInterval("loadCache")
        defer { EngineSignposts.database.endInterval("loadCache", signpost) }
        async let projects = store.projects()
        async let registry = store.registry()
        async let sessions = store.allSessions()
        async let pending = store.pendingRequests()
        async let queue = store.queue()
        async let threadUI = store.threadUIStates()
        async let catalogs = store.catalogs()
        async let rules = store.preference(Self.organisationRulesKey, as: OrganisationRules.self)
        let (p, r, s, pe, q, t, c) = try await (projects, registry, sessions, pending, queue, threadUI, catalogs)
        if let stored = try? await rules { organisationRules = stored }
        restoreOutbox((try? await store.outbox()) ?? [])
        var state = pipeline.state
        state.projects = Dictionary(p.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        state.registry = Dictionary(r.map { ($0.directory, $0) }, uniquingKeysWith: { $1 })
        state.sessions = Dictionary(s.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        state.pending = Dictionary(pe.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        // An unacknowledged send from a previous run cannot be trusted; the next sync re-reads the inbox.
        state.queue = Dictionary(q.filter { $0.state == .queued }.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        state.threadUI = Dictionary(t.map { ($0.sessionID, $0) }, uniquingKeysWith: { $1 })
        pipeline.state = state
        for catalog in c where self.catalogs[catalog.directory] == nil { self.catalogs[catalog.directory] = catalog }
        recomputeAttention(publish: false)
        return snapshot()
    }

    func snapshot() -> EngineSnapshot {
        EngineSnapshot(
            projects: Array(pipeline.state.projects.values), registry: Array(pipeline.state.registry.values),
            sessions: Array(pipeline.state.sessions.values), statuses: statuses, attention: summary,
            catalogs: Array(catalogs.values), connection: connection, syncGaps: syncGaps,
            organisation: pipeline.state.threadUI.compactMapValues { $0.organisation == .none ? nil : $0.organisation },
            organisationRules: organisationRules)
    }

    /// Starts the server (if supervised) and the event stream.
    func start() async {
        guard !started else { return }
        started = true
        organise()
        if case .supervised(let supervisor) = configuration.server { await supervisor.start() }
        let connector = URLSessionEventStreamConnector { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.waitForClient()
        }
        let hub = EventHub(connector: connector, backoff: configuration.eventBackoff, defaultBufferLimit: configuration.eventBufferLimit)
        self.hub = hub
        let subscription = await hub.subscribe(.all)
        setConnection(.connecting)
        eventTask = Task { [weak self] in
            for await message in subscription {
                guard let self, !Task.isCancelled else { return }
                await self.receive(message)
            }
        }
        await hub.start()
    }

    /// Restarts a supervised server (Settings ▸ opencode) and waits until the new one is ready, so callers can read
    /// from it; the event stream reconnects and resyncs. False when the server is not ours or did not come back.
    func restartServer() async -> Bool {
        guard case .supervised(let supervisor) = configuration.server else { return false }
        await supervisor.restart()
        do {
            _ = try await supervisor.awaitReady()
            return true
        } catch {
            return false
        }
    }

    /// Stops the event stream, cancels every task this actor started, writes what is pending, and stops a supervised
    /// server.
    func stop() async {
        organiseTask?.cancel()
        organiseTask = nil
        let hub = self.hub
        self.hub = nil
        eventTask?.cancel()
        eventTask = nil
        await hub?.stop()
        deltaTask?.cancel()
        deltaTask = nil
        effectTask?.cancel()
        effectTask = nil
        cancelResyncRetry()
        for task in backgroundTasks.values { task.cancel() }
        backgroundTasks.removeAll()
        // Policy-transition gates end with the actor's work (rule 9): sends waiting behind one are released (N31).
        for chain in policyChains.values { chain.cancel() }
        policyChains.removeAll()
        commit(pipeline.flushDeltas(clock: time.now(), now: .now, force: true))
        pendingWrites.messages += pipeline.state.messages.dirtyMessages
        pipeline.state.messages.markPersisted(pipeline.state.messages.dirtyMessages.map(\.id))
        writeTask?.cancel()
        writeTask = nil
        await flushWrites()
        // A failing disk at quit: a few short retries, then give up (the storage status already says so).
        var attempt = 0
        while !pendingWrites.isEmpty, attempt < 3 {
            attempt += 1
            try? await time.sleep(for: .milliseconds(100 * attempt))
            await flushWrites()
        }
        writeTask?.cancel()
        writeTask = nil
        if !pendingWrites.isEmpty {
            EngineSignposts.log.error("projection writes lost at stop: \(self.pendingWrites.rowCount, privacy: .public) rows")
        }
        if case .supervised(let supervisor) = configuration.server { await supervisor.stop() }
        setConnection(.stopped)
        started = false
    }

    // MARK: - Browser bridge

    /// A subscription to the browser plugin's control events, and whether the stream is connected now (a new
    /// subscriber gets no `.resync` for a connection that is already open). Nil before `start()`.
    func subscribeBrowserControl() async -> (EventSubscription, Bool)? {
        guard let hub else { return nil }
        let subscription = await hub.subscribe(.types([BrowserContract.controlEventType]), bufferLimit: 1_024)
        if case .connected = await hub.connectionState { return (subscription, true) }
        return (subscription, false)
    }

    // MARK: - Server access

    /// The current server, or `.offline` without waiting.
    func currentClient() async throws -> OpenCodeClient {
        switch configuration.server {
        case .supervised(let supervisor):
            guard let endpoint = await supervisor.endpoint else { throw EngineError.offline }
            return OpenCodeClient(endpoint: endpoint)
        case .fixed(let connection):
            return OpenCodeClient(connection: connection)
        case .dynamic(let resolve):
            guard let connection = await resolve() else { throw EngineError.offline }
            return OpenCodeClient(connection: connection)
        }
    }

    /// The server, waiting while it starts or restarts (for the event stream).
    func waitForClient() async throws -> OpenCodeClient {
        switch configuration.server {
        case .supervised(let supervisor):
            return OpenCodeClient(endpoint: try await supervisor.awaitReady())
        case .fixed(let connection):
            return OpenCodeClient(connection: connection)
        case .dynamic(let resolve):
            while true {
                if let connection = await resolve() { return OpenCodeClient(connection: connection) }
                try await time.sleep(for: .milliseconds(50))
            }
        }
    }

    // MARK: - Event loop

    private func receive(_ message: EventHubMessage) async {
        // A new connection resyncs anyway, and after a disconnect a retry could only fail: drop any pending retry.
        if case .event = message {} else { cancelResyncRetry() }
        await lockLoop()
        defer { unlockLoop() }
        switch message {
        case .event(let envelope):
            await handle(envelope)
        case .resync(let reason):
            await resync(reason)
        case .disconnected(let reason):
            commit(pipeline.flushDeltas(clock: time.now(), now: .now, force: true))
            setConnection(.offline(reason: reason))
        }
    }

    // MARK: - Event-loop exclusion

    /// The event loop and out-of-band resyncs (retry, effect overflow) take turns: a resync started outside the loop
    /// must not interleave with event handling at its suspension points, or a snapshot read before an event could be
    /// applied after it. At most two waiters exist (the loop and one resync), so the queue is bounded.
    private var loopLocked = false
    private var loopWaiters: [CheckedContinuation<Void, Never>] = []

    private func lockLoop() async {
        if !loopLocked {
            loopLocked = true
            return
        }
        await withCheckedContinuation { loopWaiters.append($0) }
    }

    private func unlockLoop() {
        if loopWaiters.isEmpty {
            loopLocked = false
        } else {
            loopWaiters.removeFirst().resume()
        }
    }

    /// A resync outside the event loop, serialized with it.
    private func resyncOutsideLoop(_ reason: ResyncReason) async {
        await lockLoop()
        defer { unlockLoop() }
        guard !Task.isCancelled, started else { return }
        await resync(reason)
    }

    // MARK: - Resync retry

    private var resyncRetryTask: Task<Void, Never>?
    /// The retry whose resync is running (kept so `stop()` and a reconnect can cancel it).
    private var runningResyncRetry: Task<Void, Never>?
    private var resyncRetryAttempt = 0
    /// For tests: resyncs that failed every attempt and scheduled a retry.
    private(set) var resyncRetriesScheduled = 0

    /// After a resync failed every attempt while the event stream stays connected: retry with bounded backoff until
    /// one succeeds, the stream reconnects (which resyncs anyway) or the engine stops. The UI shows the cached state as
    /// out of date (`.offline`) meanwhile.
    private func scheduleResyncRetry() {
        guard started, resyncRetryTask == nil else { return }
        resyncRetryAttempt += 1
        resyncRetriesScheduled += 1
        let delay = configuration.resyncRetryBackoff.delay(forAttempt: resyncRetryAttempt, random: Double.random(in: 0..<1))
        resyncRetryTask = Task { [weak self, time] in
            do { try await time.sleep(for: delay) } catch { return }
            await self?.runResyncRetry()
        }
    }

    private func runResyncRetry() async {
        guard !Task.isCancelled else { return }
        runningResyncRetry = resyncRetryTask
        resyncRetryTask = nil
        await resyncOutsideLoop(.overflow)
        runningResyncRetry = nil
    }

    private func cancelResyncRetry() {
        resyncRetryTask?.cancel()
        resyncRetryTask = nil
        runningResyncRetry?.cancel()
        runningResyncRetry = nil
        gapRetryTask?.cancel()
        gapRetryTask = nil
    }

    // MARK: - Partial resync (deep review 1, C2)

    private var gapRetryTask: Task<Void, Never>?
    private var gapRetryAttempt = 0
    /// For tests: gap retries scheduled after a resync that could not read every list.
    private(set) var gapRetriesScheduled = 0

    private func setSyncGaps(_ gaps: SyncGaps) {
        guard gaps != syncGaps else { return }
        syncGaps = gaps
        bus.publish([.syncGaps(gaps)])
    }

    /// Some lists could not be read while the rest of the resync succeeded: retry just those, with bounded backoff,
    /// until they read, a full resync replaces them, or the engine stops. No disconnect is needed.
    private func scheduleGapRetry() {
        guard started, gapRetryTask == nil, !syncGaps.isEmpty else { return }
        gapRetryAttempt += 1
        gapRetriesScheduled += 1
        let delay = configuration.resyncRetryBackoff.delay(forAttempt: gapRetryAttempt, random: Double.random(in: 0..<1))
        gapRetryTask = Task { [weak self, time] in
            do { try await time.sleep(for: delay) } catch { return }
            await self?.retryGaps()
        }
    }

    private func retryGaps() async {
        await lockLoop()
        defer { unlockLoop() }
        gapRetryTask = nil
        guard !Task.isCancelled, started, connection.isLive, !syncGaps.isEmpty else { return }
        let generation = syncGeneration
        let gaps = syncGaps
        guard let client = try? await currentClient() else {
            scheduleGapRetry()
            return
        }
        admittedDuringSync.removeAll()
        let read = await readPartitions(
            client, permissionDirectories: gaps.permissionDirectories, questionDirectories: gaps.questionDirectories,
            inboxSessions: gaps.inboxSessions)
        // A full resync ran (or the stream reconnected) meanwhile: it decided these lists itself.
        guard generation == syncGeneration, !Task.isCancelled, connection.isLive else { return }
        var state = pipeline.state
        var reduction = Reduction()
        let now = Timestamp.now
        applyPending(
            permissions: read.permissions, forms: read.forms,
            readPermissionDirectories: gaps.permissionDirectories.subtracting(read.gaps.permissionDirectories),
            readQuestionDirectories: gaps.questionDirectories.subtracting(read.gaps.questionDirectories),
            otherGaps: read.gaps, onlyReadDirectories: true, state: &state, into: &reduction, now: now)
        applyInboxes(read.inbox, state: &state, into: &reduction)
        pipeline.state = state
        commit(reduction)
        setSyncGaps(read.gaps)
        if read.gaps.isEmpty { gapRetryAttempt = 0 } else { scheduleGapRetry() }
    }

    private struct PartitionRead: Sendable {
        var permissions: [OpenCodeKit.PermissionRequest] = []
        var forms: [FormInfo] = []
        var inbox: [SessionID: [InboxItem]] = [:]
        var gaps = SyncGaps()
    }

    /// Reads pending permissions and questions per directory, and inboxes per session, each on its own: one failed
    /// list marks only its own partition missing.
    private func readPartitions(
        _ client: OpenCodeClient, permissionDirectories: Set<String>, questionDirectories: Set<String>, inboxSessions: Set<SessionID>
    ) async -> PartitionRead {
        var result = PartitionRead()
        let directories = Array(permissionDirectories.union(questionDirectories)).sorted()
        let requests = (try? await boundedMap(directories) { directory -> (String, [OpenCodeKit.PermissionRequest]?, [FormInfo]?) in
            async let permissions: [OpenCodeKit.PermissionRequest]? =
                permissionDirectories.contains(directory) ? Self.notFoundAsEmpty { try await client.pendingPermissions(directory: directory) } : []
            async let forms: [FormInfo]? =
                questionDirectories.contains(directory) ? Self.notFoundAsEmpty { try await client.pendingForms(directory: directory) } : []
            return (directory, await permissions, await forms)
        }) ?? directories.map { ($0, nil, nil) }
        for (directory, permissions, forms) in requests {
            if let permissions { result.permissions += permissions } else { result.gaps.permissionDirectories.insert(directory) }
            if let forms { result.forms += forms } else { result.gaps.questionDirectories.insert(directory) }
        }
        let inboxes = (try? await boundedMap(inboxSessions.sorted()) { id in (id, try? await client.inbox(sessionID: id.rawValue)) })
            ?? inboxSessions.map { ($0, nil) }
        for (id, items) in inboxes {
            if let items { result.inbox[id] = items } else { result.gaps.inboxSessions.insert(id) }
        }
        return result
    }

    /// A list read: a 404 (no such directory on this server) is an empty list; any other failure is nil.
    private static func notFoundAsEmpty<T: Sendable>(_ read: () async throws -> [T]) async -> [T]? {
        do { return try await read() } catch let error as OpenCodeError where error.status == 404 { return [] } catch { return nil }
    }

    func handle(_ envelope: OpenCodeEventEnvelope) async {
        let signpost = EngineSignposts.events.beginInterval("receive")
        defer { EngineSignposts.events.endInterval("receive", signpost) }
        statistics.events += 1
        if let created = envelope.created { observeServerTime(created) }
        if let target = EventReducer.target(of: envelope.event), !pipeline.state.messages.contains(target.message) {
            if let stored = try? await store.messages(ids: [target.message]).first,
                !pipeline.state.messages.contains(target.message)
            {
                pipeline.state.messages.put(stored, persisted: true)
            }
        }
        let reduction = EngineSignposts.events.measure("reduce") {
            pipeline.ingest(envelope, clock: time.now(), now: .now)
        }
        statistics.duplicatesDropped = pipeline.duplicatesDropped
        commit(reduction)
        statistics.eventsApplied += 1
        scheduleDeltaFlush()
    }

    /// The queue as the core sees it, for test failure reports: items, unconfirmed edits and statistics. IDs and
    /// states only, never prompt text.
    func queueDiagnostics(_ sessionID: SessionID) -> String {
        let items = pipeline.state.queue.values.filter { $0.sessionID == sessionID }.sorted { $0.created < $1.created }
        let lines = items.map { "  \($0.id.rawValue) \($0.delivery) \($0.state) created=\($0.created.milliseconds)" }
        let edits = pipeline.state.queueEdits.map { "\($0.key.rawValue)=\($0.value)" }.sorted()
        return """
            core queue (\(items.count)):
            \(lines.joined(separator: "\n"))
            unconfirmed edits: \(edits)
            admitted during sync: \(admittedDuringSync.map(\.rawValue).sorted())
            session running: \(pipeline.state.sessions[sessionID]?.isRunning ?? false); syncGeneration \(syncGeneration)
            statistics: \(statistics)
            """
    }

    /// Publishes changes, queues writes, re-derives attention and queues effects.
    /// `commit` for extensions in other files.
    func commitExternal(_ reduction: Reduction) { commit(reduction) }

    private func commit(_ reduction: Reduction) {
        guard !reduction.isEmpty else { return }
        // The derived statuses and summary go out in the same publish as the changes they derive from: a subscriber
        // woken between two publishes would show, say, a pending approval while the thread's status still says running.
        var changes = reduction.changes
        let statusDirty = !reduction.statusDirty.isEmpty
        if statusDirty { changes += deriveAttention() }
        if !changes.isEmpty {
            EngineSignposts.publish.measure("publish") { bus.publish(changes) }
        }
        if !reduction.writes.isEmpty {
            pendingWrites.merge(reduction.writes)
            boundAppRequestWrites()
            scheduleWrite()
        }
        if statusDirty { organise() }
        if !reduction.effects.isEmpty { enqueue(reduction.effects) }
        if !reduction.riskNotices.isEmpty {
            riskNoticeOutbox += reduction.riskNotices
            if riskNoticeOutbox.count > 500 {
                riskNoticesDropped += riskNoticeOutbox.count - 500
                riskNoticeOutbox.removeFirst(riskNoticeOutbox.count - 500)
            }
        }
        if reduction.autoTriage || !reduction.riskNotices.isEmpty { autoTriageSignal?.yield() }
    }

    private func scheduleDeltaFlush() {
        guard deltaTask == nil, let due = pipeline.coalescer.dueAt else { return }
        let delay = max(.zero, due - time.now())
        deltaTask = Task { [weak self, time] in
            try? await time.sleep(for: delay)
            await self?.deltaTick()
        }
    }

    private func deltaTick() {
        deltaTask = nil
        guard !Task.isCancelled else { return }
        commit(pipeline.flushDeltas(clock: time.now(), now: .now))
        scheduleDeltaFlush()
    }

    // MARK: - Persistence

    /// Starts the write-behind timer. One timer and one write at a time: while a write is slow or failing, newer writes
    /// coalesce into `pendingWrites` (one entry per row) instead of queueing tasks or batches.
    private func scheduleWrite(after delay: Duration? = nil) {
        guard writeTask == nil else { return }
        let interval = delay ?? configuration.writeInterval
        writeTask = Task { [weak self, time] in
            do { try await time.sleep(for: interval) } catch { return }
            await self?.writeTick()
        }
    }

    private func writeTick() async {
        await flushWrites()
        writeTask = nil
        if !pendingWrites.isEmpty {
            scheduleWrite(after: consecutiveWriteFailures > 0 ? writeRetryDelay() : nil)
        }
    }

    private func writeRetryDelay() -> Duration {
        configuration.writeRetryBackoff.delay(forAttempt: consecutiveWriteFailures, random: Double.random(in: 0..<1))
    }

    /// Writes everything pending, after any write already in flight (at most one runs). A failed write is not lost:
    /// app-owned rows go back in front of newer writes and are retried until they succeed; opencode cache rows are
    /// retried `cacheWriteAttempts` times, then dropped and rebuilt by a resync. Storage status is published so the UI
    /// can say that changes are not being saved.
    func flushWrites() async {
        // Wait (without polling) for the write in flight; it resumes waiters when it ends.
        while writing { await withCheckedContinuation { writeWaiters.append($0) } }
        let batch = pendingWrites
        guard !batch.isEmpty else { return }
        pendingWrites = StoreBatch()
        writing = true
        let succeeded: Bool
        do {
            try await store.apply(batch, publish: false)
            succeeded = true
        } catch {
            EngineSignposts.log.error("projection write failed: \(String(describing: type(of: error)), privacy: .public)")
            succeeded = false
        }
        writing = false
        let waiters = writeWaiters
        writeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        statistics.writeBatches += 1
        if succeeded {
            consecutiveWriteFailures = 0
            failedCacheWrites = 0
            setStorage(.ok)
            return
        }
        statistics.writeFailures += 1
        consecutiveWriteFailures += 1
        failedCacheWrites += 1
        var retained = batch.appOwned
        if failedCacheWrites < cacheWriteAttempts {
            retained.merge(batch.cacheOnly)
        } else {
            // The cache part keeps failing (it may be what fails): drop it and rebuild it from the server instead.
            failedCacheWrites = 0
            statistics.cacheWritesDropped += 1
            if connection.isLive { spawn { await $0.resyncOutsideLoop(.overflow) } }
        }
        retained.merge(pendingWrites)
        pendingWrites = retained
        boundAppRequestWrites()
        setStorage(.writeFailing)
        scheduleWrite(after: writeRetryDelay())
    }

    /// App request rows the write batch may hold before they are compacted (A16, rule 5).
    static let appRequestWriteLimit = 256

    /// App-owned rows are never dropped while writes fail, and most are bounded by what they describe (one row per
    /// thread or project). App requests are not: each one answered leaves a deletion. Past the limit, those writes and
    /// deletions become one snapshot of the open app requests (the engine holds every one: loaded at launch, kept in
    /// memory), so the retry batch stays bounded and the next successful write leaves the table exactly as it should be.
    private func boundAppRequestWrites() {
        guard pendingWrites.appRequestRowCount > Self.appRequestWriteLimit else { return }
        pendingWrites.compactAppRequests(open: pipeline.state.pending.values.filter(\.isAppOwned))
        statistics.appRequestWritesCompacted += 1
        EngineSignposts.log.notice("app request writes compacted into a snapshot of the open requests")
    }

    private func setStorage(_ status: StorageStatus) {
        // A launch recovery notice stays until a write fails (then that is the more urgent message).
        if status == .ok, case .recovered = storage { return }
        guard status != storage else { return }
        storage = status
        bus.publish([.storage(status)])
    }

    /// For tests: drops a session's messages from the in-memory cache (as eviction does once they are written).
    func evictCachedMessagesForTesting(in sessionID: SessionID) {
        pipeline.state.messages.removeAll(in: sessionID)
    }

    /// For tests: queues writes as a reduction would.
    func enqueueWritesForTesting(_ batch: StoreBatch) {
        var reduction = Reduction()
        reduction.writes = batch
        commit(reduction)
    }

    /// For tests and diagnostics: rows waiting to be written.
    var pendingWriteRows: Int { pendingWrites.rowCount }

    /// Publishes buffered stream deltas and writes everything pending (tests, thread open, shutdown).
    func flush() async {
        commit(pipeline.flushDeltas(clock: time.now(), now: .now, force: true))
        await flushWrites()
    }

    // MARK: - Attention

    private func recomputeAttention(publish: Bool) {
        let changes = deriveAttention()
        if publish, !changes.isEmpty { bus.publish(changes) }
        if publish { organise() }
    }

    /// Re-derives statuses and the summary and returns what changed, unpublished.
    private func deriveAttention() -> [ProjectionChange] {
        let state = pipeline.state
        let (newStatuses, newSummary) = AttentionDeriver.derive(
            .init(
                sessions: state.sessions, pending: Array(state.pending.values), stopping: state.stopping,
                orphaned: state.orphaned, threadUI: state.threadUI, connected: connection.isLive || connection == .syncing, now: .now))
        var changes: [ProjectionChange] = []
        for (id, status) in newStatuses where statuses[id] != status { changes.append(.status(status)) }
        let summaryChanged = newSummary != summary
        statuses = newStatuses
        summary = newSummary
        if summaryChanged { changes.append(.attention(newSummary)) }
        return changes
    }

    private func setConnection(_ status: ConnectionStatus) {
        guard status != connection else { return }
        let wasLive = connection.isLive || connection == .syncing
        connection = status
        bus.publish([.connection(status)])
        if wasLive != (status.isLive || status == .syncing) { recomputeAttention(publish: true) }
    }

    // MARK: - Effects

    private func enqueue(_ effects: [SyncEffect]) {
        for effect in effects where !effectQueue.contains(effect) { effectQueue.append(effect) }
        if effectQueue.count > effectLimit {
            // Too far behind to follow individually: a resync re-reads everything.
            effectQueue.removeAll()
            spawn { await $0.resyncOutsideLoop(.overflow) }
            return
        }
        guard effectTask == nil else { return }
        effectTask = Task { [weak self] in await self?.drainEffects() }
    }

    private func drainEffects() async {
        while !Task.isCancelled, !effectQueue.isEmpty {
            let effect = effectQueue.removeFirst()
            await perform(effect)
        }
        effectTask = nil
    }

    private func perform(_ effect: SyncEffect) async {
        guard let client = try? await currentClient() else { return }
        let generation = syncGeneration
        switch effect {
        case .fetchMessage(let sessionID, let messageID):
            guard let dto = try? await client.message(sessionID: sessionID.rawValue, messageID: messageID.rawValue),
                generation == syncGeneration, !Task.isCancelled
            else { return }
            var reduction = Reduction()
            let merged = SnapshotMerge.message(local: pipeline.state.messages[messageID], server: Mapping.message(dto, sessionID: sessionID))
            pipeline.state.putMessage(merged, persist: true, into: &reduction)
            commit(reduction)
        case .fetchSession(let sessionID):
            guard let dto = try? await client.session(sessionID.rawValue), generation == syncGeneration, !Task.isCancelled else {
                return
            }
            var reduction = Reduction()
            pipeline.state.putSession(mergeSession(local: pipeline.state.sessions[sessionID], server: Mapping.session(dto)), into: &reduction)
            commit(reduction)
        case .refreshCatalog(let directory):
            await refreshCatalog(directory: directory ?? defaultCatalogDirectory())
        case .refreshAllCatalogs:
            await refreshAllCatalogs()
        case .resolveProject(let directory):
            await resolveProject(directory: directory, client: client)
        }
    }

    private func spawn(_ operation: @escaping @Sendable (EngineCore) async -> Void) {
        nextTaskID += 1
        let id = nextTaskID
        backgroundTasks[id] = Task { [weak self] in
            guard let self else { return }
            await operation(self)
            await self.finishTask(id)
        }
    }

    private func finishTask(_ id: Int) { backgroundTasks[id] = nil }

    // MARK: - Resync

    private struct ServerSnapshot: Sendable {
        var projects: [OpenCodeKit.Project] = []
        var sessions: [SessionInfo] = []
        var sessionsComplete = true
        var permissions: [OpenCodeKit.PermissionRequest] = []
        var forms: [FormInfo] = []
        /// Every directory whose pending lists were requested, and the lists that could not be read.
        var pendingDirectories: Set<String> = []
        var gaps = SyncGaps()
        var inbox: [SessionID: [InboxItem]] = [:]
        var windows: [SessionID: Page<SessionMessage>] = [:]
        /// Server time just before the windows were read (newer local admissions are kept by a whole-history reconcile).
        var windowsReadAt = Timestamp(milliseconds: 0)
        /// The message cache's clock just before the windows were read (messages changed after it are newer than them).
        var windowsReadMark: UInt64 = 0
        var serverPID: Int?
    }

    /// Rebuilds the projection from the list endpoints. Runs on the event loop, so events received meanwhile wait in
    /// the subscription and are applied afterwards (reducers are monotonic, so replaying them is harmless).
    func resync(_ reason: ResyncReason) async {
        let signpost = EngineSignposts.sync.beginInterval("resync")
        defer { EngineSignposts.sync.endInterval("resync", signpost) }
        statistics.resyncs += 1
        setConnection(.syncing)
        commit(pipeline.flushDeltas(clock: time.now(), now: .now, force: true))
        await flushWrites()
        syncGeneration += 1
        let generation = syncGeneration
        for attempt in 1...3 {
            do {
                let client = try await currentClient()
                admittedDuringSync.removeAll()
                let snapshot = try await fetchSnapshot(client)
                guard generation == syncGeneration, !Task.isCancelled else { return }
                try await reconcile(snapshot, generation: generation)
                guard generation == syncGeneration, !Task.isCancelled else { return }
                upgradeOutdatedRules(snapshot.sessions)
                resyncRetryAttempt = 0
                setSyncGaps(snapshot.gaps)
                setConnection(.live)
                gapRetryTask?.cancel()
                gapRetryTask = nil
                if snapshot.gaps.isEmpty { gapRetryAttempt = 0 } else { scheduleGapRetry() }
                if catalogs[defaultCatalogDirectory()] == nil { enqueue([.refreshCatalog(directory: nil)]) }
                if !unconfirmed.isEmpty { spawn { await $0.checkUnconfirmed() } }
                return
            } catch is CancellationError {
                return
            } catch {
                EngineSignposts.log.error("resync attempt \(attempt, privacy: .public) failed: \(EngineError.logSummary(error), privacy: .public)")
                if attempt == 3 {
                    // Still connected (events keep arriving) but the cached state may be missing what the gap lost:
                    // show it as out of date and keep retrying until a rebuild succeeds.
                    setConnection(.offline(reason: "Could not sync with opencode; retrying"))
                    scheduleResyncRetry()
                    return
                }
                try? await time.sleep(for: .milliseconds(200 * attempt))
            }
        }
    }

    private func fetchSnapshot(_ client: OpenCodeClient) async throws -> ServerSnapshot {
        var snapshot = ServerSnapshot()
        let info = try await client.info()
        snapshot.serverPID = info.pid
        snapshot.projects = try await client.projects()

        var seen = Set<String>()
        var cursor: String?
        var pages = 0
        repeat {
            let page = try await client.sessions(SessionListQuery(limit: configuration.sessionPageSize, cursor: cursor))
            for session in page.data where seen.insert(session.id).inserted { snapshot.sessions.append(session) }
            pages += 1
            cursor = page.data.count < configuration.sessionPageSize ? nil : page.cursor.next
            if cursor != nil, pages >= configuration.maxSessionPages {
                snapshot.sessionsComplete = false
                cursor = nil
            }
        } while cursor != nil

        let directories = Set(snapshot.projects.map(\.canonical)).union(snapshot.sessions.map(\.location.directory))
            .union(pipeline.state.registry.keys)
        snapshot.pendingDirectories = directories

        let running = snapshot.sessions.filter { info in
            guard let busy = info.time.busy else { return false }
            return info.time.idle.map { busy > $0 } ?? true
        }.map { SessionID($0.id) }
        let queued = pipeline.state.queue.values.map(\.sessionID)
        // Pending lists per directory and inboxes per session, each read on its own (one failure is one gap).
        let read = await readPartitions(
            client, permissionDirectories: directories, questionDirectories: directories, inboxSessions: Set(running + queued))
        try Task.checkCancellation()
        snapshot.permissions = read.permissions
        snapshot.forms = read.forms
        snapshot.inbox = read.inbox
        snapshot.gaps = read.gaps

        let known = Set(snapshot.sessions.map { SessionID($0.id) })
        let open = openThreads.keys.filter { known.contains($0) }.sorted()
        let windowSize = configuration.windowSize
        snapshot.windowsReadAt = serverNow()
        snapshot.windowsReadMark = pipeline.state.messages.now
        let windows = try await boundedMap(open) { id in
            (id, try await client.messages(sessionID: id.rawValue, MessageListQuery(limit: windowSize, order: .descending)))
        }
        for (id, page) in windows { snapshot.windows[id] = page }
        return snapshot
    }

    /// Runs `transform` over `items` with at most `syncConcurrency` in flight; results keep input order.
    private func boundedMap<T: Sendable, R: Sendable>(
        _ items: [T], _ transform: @escaping @Sendable (T) async throws -> R
    ) async throws -> [R] {
        let limit = max(1, configuration.syncConcurrency)
        return try await withThrowingTaskGroup(of: (Int, R).self) { group in
            var results: [R?] = Array(repeating: nil, count: items.count)
            var next = 0
            while next < min(limit, items.count) {
                let index = next
                let item = items[index]
                group.addTask { (index, try await transform(item)) }
                next += 1
            }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < items.count {
                    let index = next
                    let item = items[index]
                    group.addTask { (index, try await transform(item)) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
    }

    private func reconcile(_ snapshot: ServerSnapshot, generation: Int) async throws {
        // Disk reads first (they await); then one synchronous section that changes state.
        var windowInputs: [SessionID: WindowInput] = [:]
        for (id, page) in snapshot.windows {
            windowInputs[id] = try await windowInput(id, page: page, readAt: snapshot.windowsReadAt, readMark: snapshot.windowsReadMark)
        }
        guard generation == syncGeneration, !Task.isCancelled else { return }
        let now = Timestamp.now
        var reduction = Reduction()
        var state = pipeline.state
        if let pid = snapshot.serverPID {
            serverRestarted = serverPID != nil && serverPID != pid
            serverPID = pid
        }
        if serverRestarted {
            // Nothing the old process was streaming can continue or be confirmed.
            state.openMessage.removeAll()
            state.stopping.removeAll()
        }

        // Projects: the server list is complete.
        let projects = Dictionary(snapshot.projects.map { (ProjectID($0.id), Mapping.project($0)) }, uniquingKeysWith: { $1 })
        for id in state.projects.keys where projects[id] == nil {
            state.projects[id] = nil
            reduction.changes.append(.projectRemoved(id))
        }
        for project in projects.values.sorted(by: { $0.directory < $1.directory }) { state.putProject(project, into: &reduction) }
        reduction.writes.projects += Array(projects.values)
        reduction.writes.replaceAllProjects = true
        var nextOrder = (state.registry.values.map(\.sortOrder).max() ?? -1) + 1
        let registered = Set(state.registry.values.compactMap(\.projectID))
        for project in projects.values.sorted(by: { $0.created < $1.created })
        where state.registry[project.directory] == nil && !registered.contains(project.id) {
            state.putRegistry(ProjectEntry(directory: project.directory, projectID: project.id, sortOrder: nextOrder, added: now), into: &reduction)
            nextOrder += 1
        }
        // Added folders whose project is unknown or gone (a subfolder of a repository lists its threads under the
        // repository's project): resolve through the server.
        let projectDirectories = Set(projects.values.map(\.directory))
        for entry in state.registry.values where !entry.archived {
            let known = entry.projectID.map { projects[$0] != nil } ?? false
            if !known, !projectDirectories.contains(entry.directory) {
                reduction.effects.append(.resolveProject(directory: entry.directory))
            }
        }

        // Sessions.
        let sessions = snapshot.sessions.map(Mapping.session)
        let serverIDs = Set(sessions.map(\.id))
        for session in sessions {
            state.putSession(mergeSession(local: state.sessions[session.id], server: session), into: &reduction)
        }
        if snapshot.sessionsComplete {
            for id in state.sessions.keys where !serverIDs.contains(id) && !creatingSessions.contains(id) {
                state.removeSession(id, into: &reduction)
            }
        }
        for session in sessions where !session.isRunning {
            state.stopping.remove(session.id)
            state.orphaned.remove(session.id)
            state.openMessage[session.id] = nil
        }
        if serverRestarted {
            for session in sessions where session.isRunning { state.orphaned.insert(session.id) }
        }

        // Pending requests: a request missing from the server's lists is resolved only if every list that could hold
        // it was read; one that sits in a directory whose list failed keeps its last-known row.
        applyPending(
            permissions: snapshot.permissions, forms: snapshot.forms,
            readPermissionDirectories: snapshot.pendingDirectories.subtracting(snapshot.gaps.permissionDirectories),
            readQuestionDirectories: snapshot.pendingDirectories.subtracting(snapshot.gaps.questionDirectories),
            otherGaps: snapshot.gaps, onlyReadDirectories: false, state: &state, into: &reduction, now: now)

        // Queues: the inbox of running sessions and of sessions we had queued items for.
        applyInboxes(snapshot.inbox, state: &state, into: &reduction)
        for prompt in state.queue.values
        where prompt.state == .queued && snapshot.inbox[prompt.sessionID] == nil && !admittedDuringSync.contains(prompt.id)
            && !snapshot.gaps.inboxSessions.contains(prompt.sessionID)
        {
            // The session is idle and its inbox was not read: anything we thought queued has been delivered or
            // dropped. The transcript window shows which. (An inbox that failed to read keeps its items.)
            if !(state.sessions[prompt.sessionID]?.isRunning ?? false) { state.removeQueued(prompt.id, into: &reduction) }
        }

        // Message windows of open threads.
        for (sessionID, input) in windowInputs {
            applyWindow(sessionID, input: input, state: &state, into: &reduction, now: now)
        }
        for id in state.sessions.keys { reduction.statusDirty.insert(id) }
        pipeline.state = state
        commit(reduction)
    }

    /// Puts the server's pending requests and resolves local ones it no longer lists, partition by partition.
    /// `onlyReadDirectories`: a gap retry re-read only some directories, so only requests whose own session directory
    /// was re-read can be resolved by absence.
    private func applyPending(
        permissions: [OpenCodeKit.PermissionRequest], forms: [FormInfo], readPermissionDirectories: Set<String>,
        readQuestionDirectories: Set<String>, otherGaps: SyncGaps, onlyReadDirectories: Bool, state: inout ProjectionState,
        into reduction: inout Reduction, now: Timestamp
    ) {
        var serverPending: [PendingRequest] = []
        serverPending += permissions.map { .permission(Mapping.permission($0, received: state.pending[$0.id]?.received ?? now)) }
        serverPending += forms.map { .question(Mapping.question($0, received: state.pending[$0.id]?.received ?? now)) }
        let keep = Set(serverPending.map(\.id))
        if !onlyReadDirectories, otherGaps.permissionDirectories.isEmpty {
            for id in state.autoTriage.keys where !keep.contains(id) { state.dropTriage(id) }
        }
        for (id, request) in state.pending where !keep.contains(id) && !id.hasPrefix(AppRequest.idPrefix) {
            // App requests are BelloCode's own (never on the server): a resync keeps them.
            let read: Set<String>
            let failed: Set<String>
            switch request {
            case .permission:
                read = readPermissionDirectories
                failed = otherGaps.permissionDirectories
            case .question:
                read = readQuestionDirectories
                failed = otherGaps.questionDirectories
            case .app: continue
            }
            guard let session = state.sessions[request.sessionID] else {
                // Unknown session: only a full resync with every list read can drop it.
                if !onlyReadDirectories, failed.isEmpty { state.resolvePending(id, into: &reduction) }
                continue
            }
            let projectDirectory = state.projects[session.projectID]?.directory
            let relevant = [session.directory, projectDirectory].compactMap { $0 }
            if relevant.contains(where: failed.contains) { continue }
            if onlyReadDirectories, !read.contains(session.directory) { continue }
            state.resolvePending(id, into: &reduction)
        }
        for request in serverPending {
            if case .permission(let permission) = request { state.putPermission(permission, into: &reduction) }
            else { state.putPending(request, into: &reduction) }
        }
    }

    /// Applies inbox reads (only sessions whose inbox was read).
    private func applyInboxes(_ inbox: [SessionID: [InboxItem]], state: inout ProjectionState, into reduction: inout Reduction) {
        for (sessionID, items) in inbox {
            let server = items.compactMap(Mapping.queued)
            let keep = Set(server.map(\.id))
            for prompt in state.queue.values
            where prompt.sessionID == sessionID && prompt.state == .queued && !keep.contains(prompt.id)
                && !admittedDuringSync.contains(prompt.id)
            {
                state.removeQueued(prompt.id, into: &reduction)
            }
            for var prompt in server {
                // The inbox may have been read before a local edit reached the server; the edit's event settles it.
                switch state.queueEdits[prompt.id] {
                case .withdrawn: continue
                case .delivery(let delivery): prompt.delivery = delivery
                case nil: break
                }
                if let local = state.queue[prompt.id], prompt.text.isEmpty { prompt.text = local.text }
                if state.messages[prompt.id]?.delivery != nil { continue }
                state.putQueued(prompt, into: &reduction)
            }
        }
    }

    /// A fetched newest-first page plus what the cache knows about the same range.
    private struct WindowInput: Sendable {
        var server: [Message]
        var local: [MessageID: Message]
        var cachedInRange: [MessageID]
        var oldestCached: Bool
        var hasOlderCached: Bool
        var full: Bool
        var cursor: String?
        var syncState: SessionSyncState?
        /// Server time just before the page was requested.
        var readAt: Timestamp
        /// The message cache's clock just before the page was requested: a message put after it (an event, a send or a
        /// fetch that arrived while the page was in flight) is newer than the page, so its absence there proves nothing.
        var readMark: UInt64
        /// A short page (the whole history): every cached ID of the session up to `readAt`, in or out of the range.
        var cachedWhole: [MessageID] = []
    }

    private func windowInput(
        _ sessionID: SessionID, page: Page<SessionMessage>, readAt: Timestamp, readMark: UInt64
    ) async throws -> WindowInput {
        let server = page.data.map { Mapping.message($0, sessionID: sessionID) }.sorted { $0.sortKey < $1.sortKey }
        var local: [MessageID: Message] = [:]
        for message in try await store.messages(ids: server.map(\.id)) { local[message.id] = message }
        var cachedInRange: [MessageID] = []
        var hasOlderCached = false
        if let oldest = server.first, let newest = server.last {
            cachedInRange = try await store.messageIDs(sessionID: sessionID, from: oldest.sortKey, through: newest.sortKey)
            hasOlderCached = try await store.hasMessages(sessionID: sessionID, before: oldest.sortKey)
        }
        return WindowInput(
            server: server, local: local, cachedInRange: cachedInRange,
            oldestCached: server.first.map { local[$0.id] != nil } ?? false, hasOlderCached: hasOlderCached,
            full: page.data.count >= configuration.windowSize, cursor: page.cursor.next,
            syncState: try await store.syncState(sessionID), readAt: readAt, readMark: readMark,
            cachedWhole: page.data.count < configuration.windowSize
                ? try await store.messageIDs(sessionID: sessionID, createdThrough: readAt) : [])
    }

    /// Merges a fetched window into the projection: server copies merged onto local ones, local messages missing from
    /// the server's range removed, and a gap before the window (history not contiguous) truncated and announced.
    private func applyWindow(
        _ sessionID: SessionID, input: WindowInput, state: inout ProjectionState, into reduction: inout Reduction, now: Timestamp
    ) {
        let serverIDs = Set(input.server.map(\.id))
        // Changed after the page was requested: the page is older than these, so they are neither removed nor deleted
        // from the cache for being absent from it (the next read, or their own events, decide).
        let newerThanPage = Set(
            state.messages.messages(in: sessionID).map(\.id).filter { state.messages.putSince(input.readMark, $0) })
        for message in input.server {
            let local = state.messages[message.id] ?? input.local[message.id]
            let merged = SnapshotMerge.message(local: local, server: message, keepLocalProgress: !serverRestarted)
            state.putMessage(merged, persist: true, into: &reduction)
        }
        let newest = input.server.last?.sortKey
        var candidates = Set(input.cachedInRange)
        for message in state.messages.messages(in: sessionID) {
            if let newest, message.sortKey <= newest, let oldest = input.server.first?.sortKey, message.sortKey >= oldest {
                candidates.insert(message.id)
            }
        }
        if !input.full {
            // The server holds fewer messages than a window: this is the whole history. Every local message is a
            // candidate: in memory, and on disk outside the returned range (a deleted tail, or all of an empty one).
            for message in state.messages.messages(in: sessionID) where !serverIDs.contains(message.id) {
                candidates.insert(message.id)
            }
            candidates.formUnion(input.cachedWhole)
        }
        for id in candidates where !serverIDs.contains(id) && !newerThanPage.contains(id) {
            if let delivery = state.messages[id]?.delivery, delivery != .delivered { continue }
            state.removeMessage(id, sessionID: sessionID, into: &reduction)
        }
        if !input.full {
            // The whole history, proven: reconcile the cache by session (not just the returned range), in one
            // transaction with parts and search entries. Local sends not yet listed (still sending, or admitted after
            // the read) are kept.
            var keep = serverIDs.union(admittedDuringSync).union(newerThanPage)
            for message in state.messages.messages(in: sessionID) {
                if let delivery = message.delivery, delivery != .delivered { keep.insert(message.id) }
            }
            keep.formUnion(outbox.keys)
            reduction.writes.reconciledHistory[sessionID] = StoreBatch.HistoryReconcile(keep: keep, through: input.readAt)
        }
        reduction.changes.append(.threadHistory(sessionID, hasOlder: input.full))
        var sync = input.syncState ?? SessionSyncState(sessionID: sessionID)
        sync.synced = now
        if !input.full {
            if let oldest = input.server.first?.sortKey, input.hasOlderCached {
                reduction.writes.truncatedHistory[sessionID] = oldest
                reduction.changes.append(.threadReset(sessionID))
            } else if input.server.isEmpty {
                for message in state.messages.messages(in: sessionID)
                where (message.delivery == nil || message.delivery == .delivered) && !newerThanPage.contains(message.id) {
                    state.removeMessage(message.id, sessionID: sessionID, into: &reduction)
                }
            }
            sync.historyComplete = true
            sync.olderCursor = nil
        } else if !input.oldestCached && input.hasOlderCached, let oldest = input.server.first?.sortKey {
            // A gap: the cache's older messages are not known to connect to this window. Drop them; paging refetches.
            reduction.writes.truncatedHistory[sessionID] = oldest
            reduction.changes.append(.threadReset(sessionID))
            for message in state.messages.messages(in: sessionID) where message.sortKey < oldest {
                state.messages.remove(message.id)
            }
            sync.historyComplete = false
            sync.olderCursor = input.cursor
        } else if input.syncState == nil || !input.hasOlderCached {
            sync.historyComplete = false
            sync.olderCursor = input.cursor
        }
        reduction.writes.syncStates.append(sync)
    }

    private func mergeSession(local: Session?, server: Session) -> Session {
        var merged = server
        if let settled = pipeline.state.settledOrphans[server.id] {
            if let busy = server.busySince, busy > settled {
                pipeline.state.settledOrphans[server.id] = nil
            } else if server.isRunning {
                merged.idleAt = settled
                merged.outcome = .interrupted
            }
        }
        guard let local else { return merged }
        if server.outcome == .failed, server.idleAt == local.idleAt { merged.lastError = local.lastError }
        if merged.permissionMode == nil { merged.permissionMode = local.permissionMode }
        return merged
    }

    // MARK: - Threads

    /// Marks a thread open (its window is refreshed on every resync) and refreshes it now if connected.
    func openThread(_ sessionID: SessionID) {
        openThreads[sessionID, default: 0] += 1
        guard connection.isLive else { return }
        spawn { await $0.refreshWindow(sessionID) }
    }

    func closeThread(_ sessionID: SessionID) {
        guard let count = openThreads[sessionID] else { return }
        openThreads[sessionID] = count > 1 ? count - 1 : nil
    }

    func threadSnapshot(_ sessionID: SessionID) async throws -> ThreadSnapshot {
        commit(pipeline.flushDeltas(clock: time.now(), now: .now, force: true))
        await flushWrites()
        let window = try await store.latestMessages(sessionID: sessionID, limit: configuration.windowSize)
        let sync = try await store.syncState(sessionID)
        var byID = Dictionary(window.messages.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let oldest = window.messages.first?.sortKey
        for live in pipeline.state.messages.messages(in: sessionID) {
            if let stored = byID[live.id] {
                if live.revision >= stored.revision { byID[live.id] = live }
            } else if oldest == nil || live.sortKey >= oldest! || !window.hasOlderCached {
                byID[live.id] = live
            }
        }
        let messages = byID.values.sorted { $0.sortKey < $1.sortKey }
        let state = pipeline.state
        return ThreadSnapshot(
            session: state.sessions[sessionID], status: statuses[sessionID], messages: messages,
            hasOlder: window.hasOlderCached || (sync.map { !$0.historyComplete } ?? !window.messages.isEmpty),
            pending: state.pending.values.filter { state.isWithin($0.sessionID, of: sessionID) }
                .sorted { $0.received == $1.received ? $0.id < $1.id : $0.received < $1.received },
            queue: state.queue.values.filter { $0.sessionID == sessionID }.sorted { $0.created < $1.created },
            unconfirmed: unconfirmedSends(sessionID),
            ui: state.threadUI[sessionID] ?? ThreadUIState(sessionID: sessionID))
    }

    /// Re-reads the newest window of a thread from the server.
    func refreshWindow(_ sessionID: SessionID) async {
        guard let client = try? await currentClient() else { return }
        let generation = syncGeneration
        do {
            let readAt = serverNow()
            let readMark = pipeline.state.messages.now
            let page = try await client.messages(
                sessionID: sessionID.rawValue, MessageListQuery(limit: configuration.windowSize, order: .descending))
            let input = try await windowInput(sessionID, page: page, readAt: readAt, readMark: readMark)
            guard generation == syncGeneration, !Task.isCancelled, pipeline.state.sessions[sessionID] != nil else { return }
            var reduction = Reduction()
            var state = pipeline.state
            applyWindow(sessionID, input: input, state: &state, into: &reduction, now: .now)
            pipeline.state = state
            commit(reduction)
        } catch {
            EngineSignposts.log.info("window refresh failed: \(EngineError.logSummary(error), privacy: .public)")
        }
    }

    /// Older messages before `key`: from the cache, else the next server page (persisted, then read back).
    func loadOlder(_ sessionID: SessionID, before key: MessageSortKey) async throws -> OlderMessages {
        let limit = configuration.pageSize
        // Read after pending writes (sync state, the window) reach disk.
        await flushWrites()
        let cached = try await store.messages(sessionID: sessionID, before: key, limit: limit)
        if cached.messages.count >= limit { return OlderMessages(messages: cached.messages, hasOlder: true) }
        var sync = try await store.syncState(sessionID)
        if sync?.historyComplete == true { return OlderMessages(messages: cached.messages, hasOlder: cached.hasOlderCached) }
        guard let client = try? await currentClient() else { return OlderMessages(messages: cached.messages, hasOlder: true) }
        if sync?.olderCursor == nil {
            await refreshWindow(sessionID)
            await flushWrites()
            sync = try await store.syncState(sessionID)
            if sync?.historyComplete == true {
                let again = try await store.messages(sessionID: sessionID, before: key, limit: limit)
                return OlderMessages(messages: again.messages, hasOlder: again.hasOlderCached)
            }
        }
        guard let cursor = sync?.olderCursor else { return OlderMessages(messages: cached.messages, hasOlder: cached.hasOlderCached) }
        let generation = syncGeneration
        let page: Page<SessionMessage>
        do {
            page = try await client.messages(sessionID: sessionID.rawValue, MessageListQuery(limit: limit, cursor: cursor))
        } catch let error as OpenCodeError where error.tag == .invalidCursor {
            // The server no longer accepts the cursor: drop the older cache and start again from the newest window.
            var reset = Reduction()
            reset.writes.syncStates = [SessionSyncState(sessionID: sessionID)]
            commit(reset)
            await flushWrites()
            await refreshWindow(sessionID)
            return OlderMessages(messages: cached.messages, hasOlder: true)
        }
        guard generation == syncGeneration, !Task.isCancelled else { throw CancellationError() }
        var reduction = Reduction()
        for dto in page.data {
            let message = Mapping.message(dto, sessionID: sessionID)
            let local = pipeline.state.messages[message.id]
            // Older history goes to disk only; it is not published as live changes.
            reduction.writes.messages.append(SnapshotMerge.message(local: local, server: message))
        }
        let complete = page.data.count < limit
        reduction.writes.syncStates = [
            SessionSyncState(sessionID: sessionID, olderCursor: complete ? nil : page.cursor.next, historyComplete: complete, synced: .now)
        ]
        commit(reduction)
        await flushWrites()
        let again = try await store.messages(sessionID: sessionID, before: key, limit: limit)
        return OlderMessages(messages: again.messages, hasOlder: again.hasOlderCached || !complete)
    }

    // MARK: - Catalog

    private func defaultCatalogDirectory() -> String {
        if let directory = configuration.defaultDirectory { return directory }
        let first = pipeline.state.registry.values.filter { !$0.archived }.min { $0.sortOrder < $1.sortOrder }
        return first?.directory ?? pipeline.state.projects.values.first?.directory ?? "/"
    }

    func catalog(directory: String?) -> Catalog? { catalogs[directory ?? defaultCatalogDirectory()] }

    /// Every location with a cached catalog, plus the default one (at most 16, the most recently fetched first).
    func refreshAllCatalogs() async {
        var directories = [defaultCatalogDirectory()]
        for catalog in catalogs.values.sorted(by: { $0.fetched > $1.fetched }) where !directories.contains(catalog.directory) {
            directories.append(catalog.directory)
        }
        await withTaskGroup(of: Void.self) { group in
            for directory in directories.prefix(16) {
                group.addTask { await self.refreshCatalog(directory: directory) }
            }
        }
    }

    func refreshCatalog(directory: String) async {
        guard let client = try? await currentClient() else { return }
        do {
            async let providers = client.providers(directory: directory)
            async let models = client.models(directory: directory)
            async let agents = client.agents(directory: directory)
            async let defaultModel = client.defaultModel(directory: directory)
            let catalog = Mapping.catalog(
                directory: directory, providers: try await providers, models: try await models, agents: try await agents,
                defaultModel: try? await defaultModel, fetched: .now)
            guard !Task.isCancelled else { return }
            catalogs[directory] = catalog
            var reduction = Reduction()
            reduction.changes.append(.catalog(catalog))
            reduction.writes.catalogs.append(catalog)
            commit(reduction)
        } catch {
            EngineSignposts.log.info("catalog refresh failed: \(EngineError.logSummary(error), privacy: .public)")
        }
    }

    // MARK: - Commands

    /// Runs a server call, translating failures into `EngineError`.
    private func call<T: Sendable>(_ body: (OpenCodeClient) async throws -> T) async throws -> T {
        do {
            return try await body(try await currentClient())
        } catch {
            throw EngineError.from(error)
        }
    }

    private func observeServerTime(_ milliseconds: Double) {
        serverClockOffset = milliseconds - Timestamp.now.milliseconds
    }

    /// The current time on the server's clock (estimated).
    private func serverNow() -> Timestamp {
        Timestamp(milliseconds: (Timestamp.now.milliseconds + serverClockOffset).rounded())
    }

    func createSession(
        directory: String, title: String?, agent: String?, model: ModelSelection?, parentID: SessionID?, permissionMode: PermissionMode? = nil
    ) async throws -> Session {
        // The mode's rules go into the create request itself, so the session never exists without them (S2). The agent's
        // restrictions are read first: nothing is created if they cannot be.
        var rules: [PermissionRule]?
        if let permissionMode { rules = try await modeRules(permissionMode, agent: agent ?? "build", directory: directory) }
        let now = serverNow()
        let id = ids.sessionID(now: now)
        let projectID = pipeline.state.registry[directory]?.projectID
            ?? pipeline.state.projects.values.first { $0.directory == directory }?.id
        if let projectID {
            // Shown at once; replaced by the server's copy.
            var reduction = Reduction()
            let session = Session(
                id: id, projectID: projectID, parentID: parentID, title: title, directory: directory, agent: agent, model: model,
                created: now, updated: now)
            creatingSessions.insert(id)
            pipeline.state.sessions[id] = session
            reduction.changes.append(.session(session))
            reduction.statusDirty.insert(id)
            commit(reduction)
        }
        defer { creatingSessions.remove(id) }
        do {
            let request = SessionCreateRequest(
                directory: directory, id: id.rawValue, parentID: parentID?.rawValue, title: title, agent: agent,
                model: model.map(Mapping.modelRef), permissions: rules)
            var dto = try await call { try await $0.createSession(request) }
            observeServerTime(dto.time.created)
            if let rules, dto.permissions != rules {
                // Not echoed as sent: read it back once before deciding.
                dto = try await call { try await $0.session(id.rawValue) }
                if dto.permissions != rules { policyUncertain.insert(id) }
            }
            var reduction = Reduction()
            let session = mergeSession(local: pipeline.state.sessions[id], server: Mapping.session(dto))
            pipeline.state.sessions[id] = nil
            pipeline.state.putSession(session, into: &reduction)
            commit(reduction)
            if policyUncertain.contains(id) {
                throw EngineError.failed(
                    "The thread was created, but the server did not confirm its permission mode, so nothing was sent. Choose the mode again in the thread, then send.")
            }
            return session
        } catch let error as EngineError where policyUncertain.contains(id) {
            throw error
        } catch {
            if let session = pipeline.state.sessions.removeValue(forKey: id) {
                var reduction = Reduction()
                reduction.changes.append(.sessionRemoved(id, projectID: session.projectID))
                reduction.statusDirty.insert(id)
                commit(reduction)
            }
            throw EngineError.from(error)
        }
    }

    func renameSession(_ id: SessionID, title: String) async throws {
        guard let session = pipeline.state.sessions[id] else { throw EngineError.notFound("The thread was not found.") }
        let previous = session.title
        var reduction = Reduction()
        pipeline.state.updateSession(id, into: &reduction) { $0.title = title }
        commit(reduction)
        do {
            try await call { try await $0.updateSession(id.rawValue, SessionUpdateRequest(title: title)) }
        } catch {
            var rollback = Reduction()
            pipeline.state.updateSession(id, into: &rollback) { if $0.title == title { $0.title = previous } }
            commit(rollback)
            throw error
        }
    }

    /// Hides the session at once; the cache row is deleted only after the server confirms.
    func deleteSession(_ id: SessionID) async throws {
        guard let session = pipeline.state.sessions.removeValue(forKey: id) else { throw EngineError.notFound("The thread was not found.") }
        var hide = Reduction()
        hide.changes.append(.sessionRemoved(id, projectID: session.projectID))
        hide.statusDirty.insert(id)
        commit(hide)
        do {
            try await call { try await $0.deleteSession(id.rawValue) }
            var reduction = Reduction()
            pipeline.state.sessions[id] = session
            pipeline.state.removeSession(id, into: &reduction)
            commit(reduction)
        } catch let error as EngineError {
            if case .notFound = error {
                var reduction = Reduction()
                pipeline.state.sessions[id] = session
                pipeline.state.removeSession(id, into: &reduction)
                commit(reduction)
                return
            }
            var restore = Reduction()
            pipeline.state.putSession(session, into: &restore)
            restore.changes.append(.session(session))
            commit(restore)
            throw error
        }
    }

    func setArchived(_ id: SessionID, archived: Bool) async throws {
        guard let previous = pipeline.state.sessions[id] else { throw EngineError.notFound("The thread was not found.") }
        var reduction = Reduction()
        pipeline.state.updateSession(id, into: &reduction) { $0.archivedAt = archived ? .now : nil }
        commit(reduction)
        do {
            try await call { try await $0.updateSession(id.rawValue, SessionUpdateRequest(archived: archived)) }
        } catch {
            var rollback = Reduction()
            pipeline.state.updateSession(id, into: &rollback) { $0.archivedAt = previous.archivedAt }
            commit(rollback)
            throw error
        }
    }

    /// Sends a prompt. Idle: the user message appears at once as `.sending`. Busy: it is listed in the queue as
    /// `.sending` (queue by default, or steer). Either way it becomes `.accepted`/`.queued` only when the server answers
    /// (or a check finds it under its ID). On a definite failure the optimistic entry is removed and the error thrown
    /// (the caller restores the draft). If every answer was lost and the server cannot be asked, it throws
    /// `.deliveryUnknown` and keeps the entry plus an `UnconfirmedSend` for an explicit same-ID retry.
    /// Runs before a new turn's prompt is delivered (not for queued follow-ups): the engine captures a checkpoint.
    var turnWillStart: (@Sendable (SessionID, MessageID, String) async -> Void)?
    func setTurnWillStart(_ hook: (@Sendable (SessionID, MessageID, String) async -> Void)?) { turnWillStart = hook }
    /// Runs before a new turn (a prompt or command to an idle thread) is delivered, with the thread's location: the
    /// engine waits, bounded, until opencode has the app tools there, so a first step in a new location has them.
    var locationWillStart: (@Sendable (String) async -> Void)?
    func setLocationWillStart(_ hook: (@Sendable (String) async -> Void)?) { locationWillStart = hook }

    func sendPrompt(
        _ sessionID: SessionID, text: String, attachments: PromptAttachments = .none, delivery: PromptDelivery?
    ) async throws -> MessageID {
        try await awaitConfirmedPolicy(sessionID)
        guard let session = pipeline.state.sessions[sessionID] else { throw EngineError.notFound("The thread was not found.") }
        guard unconfirmed.count < unconfirmedLimit, outbox.count < outboxLimit else {
            throw EngineError.failed("Too many messages have unknown delivery. Retry them before sending more.")
        }
        let now = serverNow()
        let id = ids.messageID(now: now)
        let running = session.isRunning && !pipeline.state.orphaned.contains(sessionID)
        let busy = running || pipeline.state.queue.values.contains { $0.sessionID == sessionID }
        var reduction = Reduction()
        if busy {
            let prompt = QueuedPrompt(id: id, sessionID: sessionID, text: text, delivery: delivery ?? .queue, created: now, state: .sending)
            pipeline.state.queue[id] = prompt
            reduction.changes.append(.queued(prompt))
        } else {
            let latest = pipeline.state.messages.messages(in: sessionID).map(\.created).max()
            let created = max(now, Timestamp(milliseconds: (latest?.milliseconds ?? 0) + 1))
            // Attached files show at once (as the server lists them on a user message: file parts); mentions are text.
            let parts = attachments.files.filter { $0.mention == nil }.enumerated().map { index, file in
                Part(
                    id: Part.makeID(message: id, .file(index: index)), index: index,
                    content: .file(FileReference(uri: file.uri, mime: file.mime, name: file.name)))
            }
            let message = Message(
                id: id, sessionID: sessionID, kind: .user(UserContent(text: text, agents: attachments.agents.map(\.name))),
                created: created, parts: parts, delivery: .sending)
            pipeline.state.putMessage(message, persist: false, into: &reduction)
        }
        commit(reduction)

        let entry = OutboxEntry(
            id: id, sessionID: sessionID, text: text, attachments: attachments, delivery: delivery, isFollowUp: busy,
            state: .dispatching, created: now)
        let request = Self.promptRequest(entry)
        // Durable before the first dispatch: if every answer is lost and BelloCode quits, the next launch still has the
        // ID (to ask opencode) and the payload (for a same-ID retry). A failed write does not block the send; the
        // storage status already reports that local state is not being saved.
        outbox[id] = entry
        do { try await store.saveOutbox(entry) } catch {
            EngineSignposts.log.error("outbox write failed: \(String(describing: type(of: error)), privacy: .public)")
        }
        if !busy, let locationWillStart { await locationWillStart(session.directory) }
        // Git parity: a checkpoint of the working tree before the turn starts (rewind "Revert Files Too").
        if !busy, let turnWillStart { await turnWillStart(sessionID, id, session.directory) }
        switch await deliver(request, id: id, sessionID: sessionID) {
        case .admitted(let created):
            await settleOutbox(id)
            acknowledgeSend(id, sessionID: sessionID, serverCreated: created)
            return id
        case .rejected(let error):
            await settleOutbox(id)
            rollbackSend(id, sessionID: sessionID)
            throw EngineError.from(error)
        case .unknown:
            // Keep the optimistic entry and the request: a retry reuses the ID, so it is admitted at most once.
            unconfirmedOrder += 1
            let send = UnconfirmedSend(id: id, sessionID: sessionID, text: text, isFollowUp: busy, state: .unknown)
            unconfirmed[id] = (send, request, unconfirmedOrder)
            await recordOutbox(id, .unknown)
            bus.publish([.unconfirmed(send)])
            throw EngineError.deliveryUnknown
        }
    }

    /// The opencode request for an outbox entry (the same for the first dispatch and every same-ID retry).
    static func promptRequest(_ entry: OutboxEntry) -> PromptRequest {
        let attachments = entry.attachments
        return PromptRequest(
            text: entry.text, id: entry.id.rawValue, files: attachments.files.map(Mapping.promptFile),
            agents: attachments.agents.map { .init(name: $0.name, mention: $0.mention.map(Mapping.promptMention)) },
            skills: attachments.skills.map { .init(id: $0.id, mention: $0.mention.map(Mapping.promptMention)) },
            delivery: entry.isFollowUp ? InboxDelivery(rawValue: (entry.delivery ?? .queue).rawValue) : nil)
    }

    // MARK: - Durable outbox (deep review 1, C6)

    /// Restores unsettled sends from the previous run as delivery-unknown cards (never resent on their own: the first
    /// successful resync asks opencode for each original ID; Retry resends under that ID only if it is absent).
    private func restoreOutbox(_ entries: [OutboxEntry]) {
        for entry in entries.prefix(outboxLimit) where unconfirmed[entry.id] == nil {
            outbox[entry.id] = entry
            let state: UnconfirmedSend.State
            switch entry.state {
            case .dispatching, .unknown: state = .unknown
            case .notSent(let reason): state = .notSent(reason)
            }
            unconfirmedOrder += 1
            let send = UnconfirmedSend(id: entry.id, sessionID: entry.sessionID, text: entry.text, isFollowUp: entry.isFollowUp, state: state)
            unconfirmed[entry.id] = (send, Self.promptRequest(entry), unconfirmedOrder)
        }
    }

    /// Records an entry's admission state durably.
    private func recordOutbox(_ id: MessageID, _ state: OutboxEntry.State) async {
        guard var entry = outbox[id], entry.state != state else { return }
        entry.state = state
        outbox[id] = entry
        do { try await store.saveOutbox(entry) } catch {
            EngineSignposts.log.error("outbox write failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// The send is settled (admitted, refused at first dispatch, or discarded): forget it durably.
    private func settleOutbox(_ id: MessageID) async {
        guard outbox.removeValue(forKey: id) != nil else { return }
        do { try await store.deleteOutbox(id) } catch {
            EngineSignposts.log.error("outbox delete failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Attachment files that unsettled sends still reference (the attachment store keeps them).
    func outboxAttachmentFiles() -> Set<URL> { Set(outbox.values.flatMap(\.attachmentFiles)) }

    /// What became of a prompt request.
    enum DeliveryOutcome: Sendable {
        /// The server answered, or a check found it under its ID.
        case admitted(Timestamp)
        /// The server answered with a refusal and does not have it.
        case rejected(any Error)
        /// Every answer was lost and the server could not be asked.
        case unknown
    }

    /// Sends `request`, retrying a lost answer (transport failure) under the same ID: opencode 2.3.0 answers a repeated
    /// ID with the original item and keeps one message (verified against the real binary, `PromptRetryRealBinaryTests`).
    /// If any answer was lost, the outcome is decided by asking the server for the ID, never assumed.
    private func deliver(_ request: PromptRequest, id: MessageID, sessionID: SessionID, attempts: Int = 3) async -> DeliveryOutcome {
        var lastError: (any Error)?
        var answerLost = false
        for attempt in 0..<attempts {
            do {
                let item = try await currentClient().prompt(sessionID: sessionID.rawValue, request)
                observeServerTime(item.time.created)
                return .admitted(Timestamp(milliseconds: item.time.created))
            } catch {
                lastError = error
                guard case OpenCodeError.transport = error else { break }
                answerLost = true
                if attempt < attempts - 1 { try? await time.sleep(for: .milliseconds(150 * (attempt + 1))) }
            }
        }
        let failure = lastError ?? EngineError.failed("Send failed.")
        guard answerLost else { return .rejected(failure) }
        switch await lookUpPrompt(id, sessionID: sessionID) {
        case .found(let created):
            return .admitted(created)
        case .unreachable:
            return .unknown
        case .absent:
            // The server is reachable again and does not have it. If the last attempt's answer was lost, send once
            // more under the same ID to get a definite answer; a refusal after a lost answer is definite as it is.
            guard case OpenCodeError.transport = failure else { return .rejected(failure) }
            do {
                let item = try await currentClient().prompt(sessionID: sessionID.rawValue, request)
                observeServerTime(item.time.created)
                return .admitted(Timestamp(milliseconds: item.time.created))
            } catch {
                if case OpenCodeError.transport = error { return .unknown }
                return .rejected(error)
            }
        }
    }

    enum PromptLookup: Sendable {
        case found(Timestamp)
        case absent
        case unreachable
    }

    /// Whether the server has a prompt under `id`: delivered (a user message) or admitted and waiting (inbox).
    private func lookUpPrompt(_ id: MessageID, sessionID: SessionID) async -> PromptLookup {
        do {
            let client = try await currentClient()
            func message() async throws -> Timestamp? {
                do {
                    let dto = try await client.message(sessionID: sessionID.rawValue, messageID: id.rawValue)
                    if case .user(let user) = dto { return Timestamp(milliseconds: user.time.created) }
                    return serverNow()
                } catch let error as OpenCodeError where error.status == 404 {
                    return nil
                }
            }
            if let created = try await message() { return .found(created) }
            if let item = try await client.inbox(sessionID: sessionID.rawValue).first(where: { $0.id == id.rawValue }) {
                return .found(Timestamp(milliseconds: item.time.created))
            }
            // Delivered between the two reads: it left the inbox after the message lookup.
            if let created = try await message() { return .found(created) }
            return .absent
        } catch {
            return .unreachable
        }
    }

    private func rollbackSend(_ id: MessageID, sessionID: SessionID) {
        var rollback = Reduction()
        if pipeline.state.queue[id]?.state == .sending { pipeline.state.removeQueued(id, into: &rollback) }
        if pipeline.state.messages[id]?.delivery == .sending { pipeline.state.removeMessage(id, sessionID: sessionID, into: &rollback) }
        commit(rollback)
    }

    func unconfirmedSends(_ sessionID: SessionID) -> [UnconfirmedSend] {
        unconfirmed.values.filter { $0.send.sessionID == sessionID }.sorted { $0.order < $1.order }.map(\.send)
    }

    /// Checks an unconfirmed send and, if the server does not have it, resends it under the same ID. Admitted: it
    /// becomes an ordinary accepted send. Refused: it is marked `notSent` (the text stays until `takeUnconfirmed`).
    /// Unreachable: it stays `unknown`.
    func retryUnconfirmed(_ id: MessageID) async {
        guard let held = unconfirmed[id], held.send.state == .unknown else { return }
        setUnconfirmedState(id, .checking)
        let outcome = await deliver(held.request, id: id, sessionID: held.send.sessionID, attempts: 1)
        await resolveUnconfirmed(id, outcome)
    }

    /// Asks the server about every unknown send (after a resync); never resends on its own.
    func checkUnconfirmed() async {
        let ids = unconfirmed.values.filter { $0.send.state == .unknown }.sorted { $0.order < $1.order }.map(\.send.id)
        for id in ids {
            guard let held = unconfirmed[id], held.send.state == .unknown else { continue }
            setUnconfirmedState(id, .checking)
            switch await lookUpPrompt(id, sessionID: held.send.sessionID) {
            case .found(let created): await resolveUnconfirmed(id, .admitted(created))
            case .absent, .unreachable: setUnconfirmedState(id, .unknown)
            }
        }
    }

    /// Removes a not-sent entry and returns its text (to put back in the composer). Unknown entries stay: dropping
    /// one could invite sending the same instruction twice.
    func takeUnconfirmed(_ id: MessageID) async -> String? {
        guard let held = unconfirmed[id], case .notSent = held.send.state else { return nil }
        unconfirmed[id] = nil
        await settleOutbox(id)
        bus.publish([.unconfirmedRemoved(id, sessionID: held.send.sessionID)])
        return held.send.text
    }

    /// Discards a send opencode definitively does not have (explicit, from the card). Unknown sends cannot be
    /// discarded: dropping one could invite sending the same instruction twice.
    @discardableResult
    func discardUnconfirmed(_ id: MessageID) async -> Bool { await takeUnconfirmed(id) != nil }

    private func setUnconfirmedState(_ id: MessageID, _ state: UnconfirmedSend.State) {
        guard var held = unconfirmed[id], held.send.state != state else { return }
        held.send.state = state
        unconfirmed[id] = held
        bus.publish([.unconfirmed(held.send)])
    }

    private func resolveUnconfirmed(_ id: MessageID, _ outcome: DeliveryOutcome) async {
        guard let held = unconfirmed[id] else { return }
        let sessionID = held.send.sessionID
        switch outcome {
        case .admitted(let created):
            // Settled durably first: once the card goes, nothing stale remains to restore.
            await settleOutbox(id)
            guard unconfirmed[id] != nil else { return }
            unconfirmed[id] = nil
            bus.publish([.unconfirmedRemoved(id, sessionID: sessionID)])
            acknowledgeSend(id, sessionID: sessionID, serverCreated: created)
        case .rejected(let error):
            rollbackSend(id, sessionID: sessionID)
            let reason = EngineError.from(error).userMessage
            setUnconfirmedState(id, .notSent(reason))
            await recordOutbox(id, .notSent(reason))
        case .unknown:
            setUnconfirmedState(id, .unknown)
        }
    }

    /// A turn whose status is unknown after a server restart (still "busy" on the server, owned by no live process):
    /// asks the server to interrupt it, then records it as interrupted locally, whatever the server answers (its
    /// interrupt is a no-op for an execution it does not own). Nothing else is done to the session.
    func settleOrphan(_ sessionID: SessionID) async throws {
        guard pipeline.state.orphaned.contains(sessionID) else { return }
        _ = try? await call { try await $0.interrupt(sessionID: sessionID.rawValue) }
        let now = serverNow()
        pipeline.state.orphaned.remove(sessionID)
        pipeline.state.settledOrphans[sessionID] = now
        var reduction = Reduction()
        reduction.statusDirty.insert(sessionID)
        pipeline.state.openMessage[sessionID] = nil
        pipeline.state.updateSession(sessionID, into: &reduction) { session in
            if session.isRunning {
                session.idleAt = now
                session.outcome = .interrupted
            }
        }
        commit(reduction)
    }

    /// Whether the server restarted while this session ran (its live status cannot be known).
    func isOrphaned(_ sessionID: SessionID) -> Bool { pipeline.state.orphaned.contains(sessionID) }

    /// Runs a slash command (`session.command`). No optimistic message: the server's events add what it produces.
    func runCommand(
        _ sessionID: SessionID, name: String, arguments: String, attachments: PromptAttachments, delivery: PromptDelivery?
    ) async throws {
        guard let session = pipeline.state.sessions[sessionID] else { throw EngineError.notFound("The thread was not found.") }
        let busy = session.isRunning && !pipeline.state.orphaned.contains(sessionID)
        let body = CommandRequest(
            name: name, text: arguments, files: attachments.files.map(Mapping.promptFile),
            agents: attachments.agents.map { .init(name: $0.name, mention: $0.mention.map(Mapping.promptMention)) },
            skills: attachments.skills.map { .init(id: $0.id, mention: $0.mention.map(Mapping.promptMention)) },
            delivery: busy ? InboxDelivery(rawValue: (delivery ?? .queue).rawValue) : nil)
        if !busy, let locationWillStart { await locationWillStart(session.directory) }
        try await call { try await $0.runCommand(sessionID: sessionID.rawValue, body) }
    }

    private func acknowledgeSend(_ id: MessageID, sessionID: SessionID, serverCreated: Timestamp) {
        var reduction = Reduction()
        // The item's own time, also when its `inbox.enqueued` event got here first: queued items sort by server time.
        if var prompt = pipeline.state.queue[id] {
            prompt.state = .queued
            prompt.created = serverCreated
            pipeline.state.putQueued(prompt, into: &reduction)
            admittedDuringSync.insert(id)
        }
        if pipeline.state.messages[id]?.delivery == .sending {
            pipeline.state.updateMessage(id, persist: true, into: &reduction, create: { nil }) { message in
                message.delivery = .accepted
                message.created = serverCreated
            }
        }
        commit(reduction)
    }

    /// Moves a queued prompt to "steer" (deliver at the next step boundary).
    func steerQueued(_ id: MessageID) async throws {
        guard let prompt = pipeline.state.queue[id] else { throw EngineError.notFound("The queued message was already sent.") }
        var reduction = Reduction()
        var steered = prompt
        steered.delivery = .steer
        pipeline.state.putQueued(steered, into: &reduction)
        pipeline.state.recordQueueEdit(id, .delivery(.steer))
        commit(reduction)
        do {
            try await call { try await $0.updateInboxItem(sessionID: prompt.sessionID.rawValue, inboxID: id.rawValue, delivery: .steer) }
        } catch {
            // Only while unsettled: a delivery change or delivery the server reported meanwhile stands.
            if pipeline.state.queueEdits[id] == .delivery(.steer) {
                pipeline.state.confirmQueueEdit(id)
                if var current = pipeline.state.queue[id] {
                    current.delivery = prompt.delivery
                    var rollback = Reduction()
                    pipeline.state.putQueued(current, into: &rollback)
                    commit(rollback)
                }
            }
            throw error
        }
    }

    /// Withdraws a queued prompt before delivery.
    func cancelQueued(_ id: MessageID) async throws {
        guard let prompt = pipeline.state.queue[id] else { throw EngineError.notFound("The queued message was already sent.") }
        var reduction = Reduction()
        pipeline.state.removeQueued(id, into: &reduction)
        pipeline.state.recordQueueEdit(id, .withdrawn)
        commit(reduction)
        do {
            try await call { try await $0.cancelInboxItem(sessionID: prompt.sessionID.rawValue, inboxID: id.rawValue) }
        } catch {
            // Only while unsettled: if the server's events delivered or cancelled it meanwhile, it is not queued.
            if pipeline.state.queueEdits[id] == .withdrawn {
                pipeline.state.confirmQueueEdit(id)
                var rollback = Reduction()
                pipeline.state.putQueued(prompt, into: &rollback)
                commit(rollback)
            }
            throw error
        }
    }

    /// Asks the server to stop the running turn. The session shows "stopping" at once; events confirm the stop.
    func interrupt(_ sessionID: SessionID) async throws {
        pipeline.state.stopping.insert(sessionID)
        var reduction = Reduction()
        reduction.statusDirty.insert(sessionID)
        commit(reduction)
        do {
            let interrupted = try await call { try await $0.interrupt(sessionID: sessionID.rawValue) }
            if !interrupted {
                pipeline.state.stopping.remove(sessionID)
                var settled = Reduction()
                settled.statusDirty.insert(sessionID)
                commit(settled)
                enqueue([.fetchSession(sessionID)])
            }
        } catch {
            pipeline.state.stopping.remove(sessionID)
            var rollback = Reduction()
            rollback.statusDirty.insert(sessionID)
            commit(rollback)
            throw error
        }
    }

    /// Replies to a permission request. The request is removed when the server acknowledges the reply.
    func replyPermission(_ id: PermissionRequestID, reply: PermissionReply, message: String?) async throws {
        guard let request = pipeline.state.pending[id.rawValue] else { throw EngineError.conflict("The request is no longer pending.") }
        do {
            try await call {
                try await $0.replyPermission(
                    sessionID: request.sessionID.rawValue, requestID: id.rawValue,
                    decision: PermissionDecision(rawValue: reply.rawValue), message: message)
            }
        } catch EngineError.notFound(let detail) {
            resolve(id.rawValue)
            throw EngineError.conflict(detail)
        }
        resolve(id.rawValue)
    }

    func replyQuestion(_ id: QuestionID, answers: [String: QuestionAnswer]) async throws {
        guard let request = pipeline.state.pending[id.rawValue] else { throw EngineError.conflict("The question is no longer pending.") }
        do {
            try await call {
                try await $0.replyForm(
                    sessionID: request.sessionID.rawValue, formID: id.rawValue, answer: answers.mapValues(Mapping.formValue))
            }
        } catch let error as EngineError {
            if case .conflict = error { resolve(id.rawValue) }
            if case .notFound = error { resolve(id.rawValue) }
            throw error
        }
        resolve(id.rawValue)
    }

    func dismissQuestion(_ id: QuestionID) async throws {
        guard let request = pipeline.state.pending[id.rawValue] else { throw EngineError.conflict("The question is no longer pending.") }
        do {
            try await call { try await $0.cancelForm(sessionID: request.sessionID.rawValue, formID: id.rawValue) }
        } catch let error as EngineError {
            if case .conflict = error { resolve(id.rawValue) }
            throw error
        }
        resolve(id.rawValue)
    }

    private func resolve(_ id: String) {
        var reduction = Reduction()
        pipeline.state.resolvePending(id, into: &reduction)
        commit(reduction)
    }

    /// Records that the user looked at the thread: the local watermark moves at once, and opencode's `viewed` follows.
    func markViewed(_ sessionID: SessionID) async throws {
        var ui = pipeline.state.threadUI[sessionID] ?? ThreadUIState(sessionID: sessionID)
        ui.visitWatermark = .now
        ui.markedUnread = false
        var reduction = Reduction()
        pipeline.state.putThreadUI(ui, into: &reduction)
        commit(reduction)
        guard let session = pipeline.state.sessions[sessionID], let idle = session.idleAt,
            session.viewedAt == nil || idle > session.viewedAt!
        else { return }
        try await call { try await $0.viewSession(sessionID.rawValue, idle: idle.milliseconds) }
        var viewed = Reduction()
        pipeline.state.updateSession(sessionID, into: &viewed) { session in
            if session.viewedAt == nil || idle > session.viewedAt! { session.viewedAt = idle }
        }
        commit(viewed)
    }

    func setModel(_ sessionID: SessionID, model: ModelSelection) async throws {
        try await optimisticSession(sessionID, \.model, model) { client in
            try await client.switchModel(sessionID: sessionID.rawValue, model: Mapping.modelRef(model))
        }
    }

    /// Switches the agent. When the thread has a permission mode, its rules are rewritten for the new agent's
    /// restrictions (plan's `edit: deny` must follow the mode's rules; see `PermissionModeRules`). One transition at a
    /// time per thread (Q1): the new rules are computed before anything changes; if they cannot be applied the agent
    /// is switched back; the result is read back from the server, and a state it does not confirm blocks sending.
    func setAgent(_ sessionID: SessionID, agent: String) async throws {
        try await withPolicyTransition(sessionID) {
            guard let session = self.pipeline.state.sessions[sessionID] else { throw EngineError.notFound("The thread was not found.") }
            let previousAgent = session.agent
            let mode = session.permissionMode
            var rules: [PermissionRule]?
            if let mode { rules = try await self.modeRules(mode, agent: agent, directory: session.directory) }
            try await self.optimisticSession(sessionID, \.agent, agent) { client in
                try await client.switchAgent(sessionID: sessionID.rawValue, agent: agent)
            }
            if let rules {
                do {
                    try await self.call { try await $0.updateSession(sessionID.rawValue, SessionUpdateRequest(permissions: rules)) }
                } catch {
                    // Roll the agent back so the old agent keeps the rules computed for it.
                    if let previousAgent {
                        do {
                            try await self.call { try await $0.switchAgent(sessionID: sessionID.rawValue, agent: previousAgent) }
                            self.setSessionField(sessionID, \.agent, previousAgent)
                        } catch {
                            self.policyUncertain.insert(sessionID)
                        }
                    } else {
                        self.policyUncertain.insert(sessionID)
                    }
                    await self.reconcilePolicy(sessionID, expectedAgent: nil, expectedRules: nil)
                    throw EngineError.failed(
                        "The agent was not changed: the server did not accept the permission rules for \(agent). \(EngineError.from(error).userMessage)")
                }
            }
            try await self.confirmPolicy(sessionID, expectedAgent: agent, expectedRules: rules)
        }
    }

    func setPermissionMode(_ sessionID: SessionID, mode: PermissionMode) async throws {
        try await withPolicyTransition(sessionID) {
            guard let session = self.pipeline.state.sessions[sessionID] else { throw EngineError.notFound("The thread was not found.") }
            let rules = try await self.modeRules(mode, agent: session.agent ?? "build", directory: session.directory)
            try await self.optimisticSession(sessionID, \.permissionMode, mode) { client in
                try await client.updateSession(sessionID.rawValue, SessionUpdateRequest(permissions: rules))
            }
            try await self.confirmPolicy(sessionID, expectedAgent: nil, expectedRules: rules)
        }
    }

    /// One policy transition's place in its session's chain: sends and later transitions wait until it is left.
    private struct PolicyGate: Sendable {
        let sessionID: SessionID
        let previous: Task<Void, Never>?
        let marker: Task<Void, Never>
        let open: AsyncStream<Void>.Continuation
    }

    /// Takes the next place in the session's policy chain at once (before any suspension).
    private func enterPolicyTransition(_ sessionID: SessionID) -> PolicyGate {
        let previous = policyChains[sessionID]
        let (gate, open) = AsyncStream<Void>.makeStream()
        let marker = Task { for await _ in gate {} }
        policyChains[sessionID] = marker
        return PolicyGate(sessionID: sessionID, previous: previous, marker: marker, open: open)
    }

    private func leavePolicyTransition(_ gate: PolicyGate) {
        gate.open.finish()
        if policyChains[gate.sessionID] == gate.marker { policyChains[gate.sessionID] = nil }
    }

    /// Runs one policy transition for the session after any earlier one has finished. Sends wait for it too.
    private func withPolicyTransition<T: Sendable>(_ sessionID: SessionID, _ body: () async throws -> T) async throws -> T {
        let gate = enterPolicyTransition(sessionID)
        defer { leavePolicyTransition(gate) }
        await gate.previous?.value
        return try await body()
    }

    /// Threads whose stored rules an earlier BelloCode wrote get their mode's current rules after every rebuild (launch,
    /// reconnect, server restart; `PermissionModeRules.upgraded`). The chosen mode and the agent's restrictions are kept,
    /// and saved project grants ("always") are separate from session rules, so they still apply. Every such thread takes
    /// its place in the policy chain before this returns, so a send waits for its upgrade; one the server does not
    /// confirm blocks sending (S2) until a later rebuild upgrades it or the person chooses the mode again.
    private func upgradeOutdatedRules(_ sessions: [SessionInfo]) {
        // A thread whose earlier upgrade could not be confirmed is settled by what the server now shows (FV06).
        for session in sessions where rulesUpgradeUnconfirmed.contains(SessionID(session.id)) {
            guard session.permissions.map({ PermissionModeRules.upgraded($0) == nil }) ?? true else { continue }
            let id = SessionID(session.id)
            rulesUpgradeUnconfirmed.remove(id)
            // A refused write is settled only by this authoritative read (R12).
            if rulesUpgradeRefused.remove(id) != nil { policyUncertain.remove(id) }
        }
        let outdated = sessions.filter { $0.permissions.map { PermissionModeRules.upgraded($0) != nil } ?? false }
        guard !outdated.isEmpty else { return }
        let gates = outdated.map { enterPolicyTransition(SessionID($0.id)) }
        spawn { core in
            for gate in gates { await core.upgradeRules(gate) }
        }
    }

    /// Rewrites one thread's rules to its mode's current ones, reading them back first (the person may have changed the
    /// mode meanwhile) and confirming the result. The confirmation read is retried (bounded); only a read that shows
    /// other rules blocks sending (FV06). A write whose answer was lost is confirmed the same way. When no read succeeds
    /// after a successful write the thread is not blocked (its rules are its mode's, old or new) and is checked again
    /// at the next rebuild; after a failed write it is blocked until a read confirms its rules (R12): the old rules,
    /// which the upgrade exists to replace, may still be in force.
    private func upgradeRules(_ gate: PolicyGate) async {
        defer { leavePolicyTransition(gate) }
        await gate.previous?.value
        guard !Task.isCancelled else { return }
        let id = gate.sessionID
        // The rebuild's list showed outdated rules. Read them now (retried, bounded): the person may have chosen a mode
        // meanwhile. A thread that cannot be read stays blocked (B4): its old rules may be in force, so sends and app
        // wakes wait until a read shows current rules (the next rebuild) or the person chooses the mode again.
        var current: SessionInfo?
        for attempt in 0..<max(1, rulesConfirmAttempts) {
            guard !Task.isCancelled else { return }
            if attempt > 0 { try? await Task.sleep(for: rulesConfirmPause * attempt) }
            do {
                current = try await call { try await $0.session(id.rawValue) }
                break
            } catch EngineError.notFound {
                return
            } catch {
                continue
            }
        }
        guard let dto = current else {
            guard !Task.isCancelled else { return }
            rulesUpgradeUnconfirmed.insert(id)
            rulesUpgradeRefused.insert(id)
            policyUncertain.insert(id)
            EngineSignposts.log.error("permission rules upgrade could not read the thread: sending is blocked until the rules are read")
            return
        }
        guard let rules = dto.permissions, let upgraded = PermissionModeRules.upgraded(rules) else {
            rulesUpgradeUnconfirmed.remove(id)
            if rulesUpgradeRefused.remove(id) != nil { policyUncertain.remove(id) }
            return
        }
        var writeError: (any Error)?
        do {
            try await call { try await $0.updateSession(id.rawValue, SessionUpdateRequest(permissions: upgraded)) }
        } catch EngineError.notFound {
            return
        } catch {
            writeError = error
        }
        for attempt in 0..<max(1, rulesConfirmAttempts) {
            guard !Task.isCancelled else { return }
            if attempt > 0 { try? await Task.sleep(for: rulesConfirmPause * attempt) }
            guard let dto = try? await call({ try await $0.session(id.rawValue) }) else { continue }
            if let rules = dto.permissions { setSessionField(id, \.permissionMode, PermissionModeRules.mode(from: rules)) }
            rulesUpgradeUnconfirmed.remove(id)
            rulesUpgradeRefused.remove(id)
            if dto.permissions == upgraded {
                policyUncertain.remove(id)
                statistics.rulesUpgraded += 1
            } else {
                // The server shows the rules were not applied: nothing is sent until the mode is chosen again (or a later
                // rebuild upgrades them).
                policyUncertain.insert(id)
                EngineSignposts.log.error(
                    "permission rules upgrade not applied: \(writeError.map(EngineError.logSummary) ?? "other rules on the server", privacy: .public)")
            }
            return
        }
        rulesUpgradeUnconfirmed.insert(id)
        if writeError != nil {
            rulesUpgradeRefused.insert(id)
            policyUncertain.insert(id)
            EngineSignposts.log.error("permission rules upgrade failed and unconfirmed: sending is blocked until the rules are read")
            return
        }
        EngineSignposts.log.error("permission rules upgrade unconfirmed: the server could not be read; checked again at the next rebuild")
    }

    /// Whether this thread's rules upgrade awaits confirmation (sending is not blocked; FV06).
    func isRulesUpgradeUnconfirmed(_ id: SessionID) -> Bool { rulesUpgradeUnconfirmed.contains(id) }

    /// Whether this thread's rules are unconfirmed, so nothing may start work there (sends refused, wakes held).
    func isPolicyUnconfirmed(_ id: SessionID) -> Bool { policyUncertain.contains(id) }

    /// The threads whose rules are unconfirmed, each time the set changes (the newest only; one listener, the engine).
    func policyStates() -> AsyncStream<Set<SessionID>> {
        policyStateSignal?.finish()
        let (stream, continuation) = AsyncStream<Set<SessionID>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        policyStateSignal = continuation
        continuation.yield(policyUncertain)
        return stream
    }

    /// Waits until no policy transition (a mode or agent change, a rules upgrade) is running for the thread.
    private func awaitPolicyTransitions(_ sessionID: SessionID) async {
        while let chain = policyChains[sessionID] { await chain.value; if policyChains[sessionID] == chain { break } }
    }

    /// Policy-transition gates open now (tests).
    var policyChainCount: Int { policyChains.count }

    /// Waits for a running policy transition, then refuses if the thread's rules are not confirmed (S2): no prompt is
    /// sent under rules the person did not choose.
    func awaitConfirmedPolicy(_ sessionID: SessionID) async throws {
        await awaitPolicyTransitions(sessionID)
        if policyUncertain.contains(sessionID) {
            throw EngineError.failed(
                "The server did not confirm this thread's permission rules, so the message was not sent. Choose the permission mode again, then send.")
        }
    }

    /// Reads the session back and checks the agent and rules the server reports. A mismatch marks the policy
    /// uncertain (sending blocked), shows the server's actual values and throws.
    private func confirmPolicy(_ sessionID: SessionID, expectedAgent: String?, expectedRules: [PermissionRule]?) async throws {
        let confirmed = await reconcilePolicy(sessionID, expectedAgent: expectedAgent, expectedRules: expectedRules)
        guard confirmed else {
            policyUncertain.insert(sessionID)
            throw EngineError.failed(
                "The server reports different permission rules than were chosen for this thread, so nothing will be sent until the mode is chosen again.")
        }
        policyUncertain.remove(sessionID)
        rulesUpgradeRefused.remove(sessionID)
    }

    /// Applies the server's agent and rules to the local session. Returns whether they match what is expected (nil
    /// expectations always match); false also when the session could not be read.
    @discardableResult
    private func reconcilePolicy(_ sessionID: SessionID, expectedAgent: String?, expectedRules: [PermissionRule]?) async -> Bool {
        guard let dto = try? await call({ try await $0.session(sessionID.rawValue) }) else { return false }
        let server = Mapping.session(dto)
        setSessionField(sessionID, \.agent, server.agent ?? pipeline.state.sessions[sessionID]?.agent)
        if let rules = dto.permissions { setSessionField(sessionID, \.permissionMode, PermissionModeRules.mode(from: rules)) }
        if let expectedAgent, dto.agent != expectedAgent { return false }
        if let expectedRules, dto.permissions != expectedRules { return false }
        return true
    }

    private func setSessionField<V: Equatable>(_ id: SessionID, _ field: WritableKeyPath<Session, V>, _ value: V) {
        guard let session = pipeline.state.sessions[id], session[keyPath: field] != value else { return }
        var reduction = Reduction()
        pipeline.state.updateSession(id, into: &reduction) { $0[keyPath: field] = value }
        commit(reduction)
    }

    /// The session rules for `mode` under `agent`, with the agent's restrictions read from the server.
    ///
    /// A location that has not activated yet answers 404 for its agents (seen on 2.3.0), so a not-found is retried
    /// for up to about 3 s before failing; the mode is never applied without the agent's restrictions.
    private func modeRules(_ mode: PermissionMode, agent: String, directory: String) async throws -> [PermissionRule] {
        var attempt = 0
        while true {
            do {
                let agentRules = try await call { try await $0.agent(agent, directory: directory).permissions }
                return PermissionModeRules.rules(for: mode, agentRules: agentRules)
            } catch EngineError.notFound(let detail) {
                attempt += 1
                guard attempt < 10 else { throw EngineError.notFound(detail) }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// Shows `value` in `field` at once and sends `request`. On failure only that field is rolled back, and only if it
    /// still shows the optimistic value (an unrelated change, such as a rename from the event stream, is kept; Q1).
    private func optimisticSession<V: Equatable>(
        _ id: SessionID, _ field: WritableKeyPath<Session, V>, _ value: V, request: @Sendable (OpenCodeClient) async throws -> Void
    ) async throws {
        guard let previous = pipeline.state.sessions[id] else { throw EngineError.notFound("The thread was not found.") }
        let old = previous[keyPath: field]
        setSessionField(id, field, value)
        do {
            try await call(request)
        } catch {
            if pipeline.state.sessions[id]?[keyPath: field] == value { setSessionField(id, field, old) }
            throw error
        }
    }

    // MARK: - Thread organisation (docs/features/navigation.md)

    static let organisationRulesKey = "organisation-rules"
    private(set) var organisationRules = OrganisationRules.default
    private var isOrganising = false
    private var organiseTask: Task<Void, Never>?

    /// Section inputs for every top-level, unarchived thread.
    func organisationInputs() -> [ThreadSectionInput] {
        let state = pipeline.state
        return state.sessions.values.compactMap { session in
            guard !session.isArchived, session.parentID.map({ state.sessions[$0] == nil }) ?? true else { return nil }
            let ui = state.threadUI[session.id]
            let status = statuses[session.id]
            let seen = [session.viewedAt, ui?.visitWatermark].compactMap { $0 }.max()
            return ThreadSectionInput(
                sessionID: session.id, created: session.created, busySince: session.busySince, idleAt: session.idleAt,
                seenAt: seen, status: status?.status ?? (session.isRunning ? .running : .idle), statusSince: status?.since,
                organisation: ui?.organisation ?? .none)
        }
    }

    /// Applies the timed and activity rules (wakes, auto-settle) and re-arms the timer for the next deadline.
    func organise() {
        guard !isOrganising else { return }
        isOrganising = true
        defer { isOrganising = false }
        let now = Timestamp.now
        let inputs = organisationInputs()
        let changes = ThreadSections.pendingChanges(inputs, rules: organisationRules, now: now)
        if !changes.isEmpty { setOrganisation(changes) }
        scheduleOrganise(next: ThreadSections.nextDeadline(organisationInputs(), rules: organisationRules, now: now), now: now)
    }

    private func scheduleOrganise(next: Timestamp?, now: Timestamp) {
        organiseTask?.cancel()
        organiseTask = nil
        guard started else { return }
        // At least hourly, so a long sleep or a clock change is caught up.
        let wait = min(max((next?.milliseconds ?? .infinity) - now.milliseconds, 50), 3_600_000)
        organiseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(wait) + 20))
            guard !Task.isCancelled else { return }
            await self?.organise()
        }
    }

    /// Replaces the organisation of threads (user actions, undo, drops, wakes).
    func setOrganisation(_ values: [SessionID: ThreadOrganisation]) {
        var reduction = Reduction()
        for (id, organisation) in values {
            var ui = pipeline.state.threadUI[id] ?? ThreadUIState(sessionID: id)
            guard ui.organisation != organisation else { continue }
            ui.organisation = organisation
            pipeline.state.putThreadUI(ui, into: &reduction)
        }
        commit(reduction)
    }

    func organisation(of id: SessionID) -> ThreadOrganisation { pipeline.state.threadUI[id]?.organisation ?? .none }

    func setOrganisationRules(_ rules: OrganisationRules) async {
        guard rules != organisationRules else { return }
        organisationRules = rules
        try? await store.setPreference(Self.organisationRulesKey, rules)
        organise()
    }

    /// The pending requests of a thread and its descendants (for notification actions; the thread need not be open).
    func pendingRequests(for sessionID: SessionID) -> [PendingRequest] {
        let state = pipeline.state
        func isWithin(_ id: SessionID) -> Bool {
            var current: SessionID? = id
            var depth = 0
            while let candidate = current, depth < 32 {
                if candidate == sessionID { return true }
                current = state.sessions[candidate]?.parentID
                depth += 1
            }
            return false
        }
        return state.pending.values.filter { isWithin($0.sessionID) }.sorted { $0.received < $1.received }
    }

    // MARK: - App-owned state

    func updateThreadUI(_ sessionID: SessionID, _ body: @Sendable (inout ThreadUIState) -> Void) {
        var ui = pipeline.state.threadUI[sessionID] ?? ThreadUIState(sessionID: sessionID)
        body(&ui)
        var reduction = Reduction()
        pipeline.state.putThreadUI(ui, into: &reduction)
        commit(reduction)
    }

    /// Adds a folder to the sidebar. opencode learns about it on first use; this asks for its agents to activate it.
    func addProject(directory: String) async {
        var reduction = Reduction()
        if var existing = pipeline.state.registry[directory] {
            existing.archived = false
            pipeline.state.putRegistry(existing, into: &reduction)
        } else {
            let order = (pipeline.state.registry.values.map(\.sortOrder).max() ?? -1) + 1
            let projectID = pipeline.state.projects.values.first { $0.directory == directory }?.id
            pipeline.state.putRegistry(ProjectEntry(directory: directory, projectID: projectID, sortOrder: order, added: .now), into: &reduction)
        }
        commit(reduction)
        guard let client = try? await currentClient() else { return }
        _ = try? await client.agents(directory: directory)
        guard let projects = try? await client.projects() else { return }
        var update = Reduction()
        for project in projects { pipeline.state.putProject(Mapping.project(project), into: &update) }
        commit(update)
        await resolveProject(directory: directory, client: client)
    }

    /// Records the opencode project a folder belongs to (`GET /api/location`). A subfolder of a git repository
    /// resolves to the repository's project, so its threads (whose `projectID` is the repository's) are listed.
    func resolveProject(directory: String, client: OpenCodeClient) async {
        guard var entry = pipeline.state.registry[directory],
              let info = try? await client.location(directory: directory)
        else { return }
        let id = ProjectID(info.project.id)
        var reduction = Reduction()
        if pipeline.state.projects[id] == nil, let projects = try? await client.projects() {
            for project in projects { pipeline.state.putProject(Mapping.project(project), into: &reduction) }
        }
        entry = pipeline.state.registry[directory] ?? entry
        guard entry.projectID != id else {
            commit(reduction)
            return
        }
        entry.projectID = id
        pipeline.state.putRegistry(entry, into: &reduction)
        commit(reduction)
    }

    /// Hides a project from the sidebar (opencode data is untouched). Reversible with `addProject`.
    func removeProject(directory: String) {
        guard var entry = pipeline.state.registry[directory] else { return }
        entry.archived = true
        var reduction = Reduction()
        pipeline.state.putRegistry(entry, into: &reduction)
        commit(reduction)
    }

    func setProjectPinned(directory: String, pinned: Bool) {
        guard var entry = pipeline.state.registry[directory] else { return }
        entry.pinned = pinned
        var reduction = Reduction()
        pipeline.state.putRegistry(entry, into: &reduction)
        commit(reduction)
    }

    /// Moves a project to `index` in the sidebar order.
    func moveProject(directory: String, to index: Int) {
        var ordered = pipeline.state.registry.values.sorted { $0.sortOrder < $1.sortOrder }
        guard let from = ordered.firstIndex(where: { $0.directory == directory }) else { return }
        let entry = ordered.remove(at: from)
        ordered.insert(entry, at: max(0, min(index, ordered.count)))
        var reduction = Reduction()
        for (order, var item) in ordered.enumerated() where item.sortOrder != order {
            item.sortOrder = order
            pipeline.state.putRegistry(item, into: &reduction)
        }
        commit(reduction)
    }

    // MARK: - Reads for presentation

    func sessions(projectID: ProjectID) -> (sessions: [Session], statuses: [SessionID: SessionAttention]) {
        let sessions = pipeline.state.sessions.values.filter { $0.projectID == projectID }
        var result: [SessionID: SessionAttention] = [:]
        for session in sessions { result[session.id] = statuses[session.id] }
        return (sessions, result)
    }

    /// A thread's queued prompts (any thread, open or not), oldest first.
    func queuedPrompts(_ sessionID: SessionID) -> [QueuedPrompt] {
        pipeline.state.queue.values.filter { $0.sessionID == sessionID }.sorted { $0.id < $1.id }
    }

    /// Messages in the in-memory cache that pass `predicate` (a consumer's rescan after its change batch overflowed).
    func cachedMessages(where predicate: @Sendable (Message) -> Bool) -> [Message] {
        pipeline.state.messages.messages(where: predicate)
    }

    /// Messages passing `predicate` for a rescan after a dropped change batch (A14), oldest first: every one in the store
    /// whose JSON contains `text` (written first, so nothing pending is missed; read in pages of `limit`, R8) and every
    /// cached one. A message evicted from the cache before the rescan is still found, however many newer ones match.
    func rescanMessages(containing text: String, limit: Int, where predicate: @Sendable (Message) -> Bool) async -> [Message] {
        await flushWrites()
        var byID: [MessageID: Message] = [:]
        // Every stored match, newest first in pages of `limit` (R8): a cut at the newest page would hide an older
        // output behind newer messages that merely contain the text. Only the matches the predicate keeps are held.
        var cursor: MessageSortKey?
        do {
            repeat {
                let page = try await store.messages(containing: text, limit: limit, before: cursor)
                for message in page where predicate(message) { byID[message.id] = message }
                cursor = page.count < limit ? nil : page.first.map { MessageSortKey(created: $0.created, id: $0.id) }
            } while cursor != nil
        } catch {
            EngineSignposts.log.error("the rescan could not read stored messages; only cached ones are scanned")
        }
        for message in pipeline.state.messages.messages(where: predicate) { byID[message.id] = message }
        return byID.values.sorted { ($0.created.milliseconds, $0.id.rawValue) < ($1.created.milliseconds, $1.id.rawValue) }
    }

    /// Every session and status (the orchestration graph's seed and its reload after an overflow).
    func allSessions() -> (sessions: [Session], statuses: [SessionAttention]) {
        let sessions = Array(pipeline.state.sessions.values)
        return (sessions, sessions.compactMap { statuses[$0.id] })
    }

    func search(_ query: String, limit: Int, markers: (open: String, close: String) = ("[", "]")) async throws -> [SearchHit] {
        await flushWrites()
        return try await store.search(query, limit: limit, markers: markers)
    }

    func sessionsByID(_ ids: Set<SessionID>) -> [SessionID: Session] {
        var result: [SessionID: Session] = [:]
        for id in ids {
            guard var session = pipeline.state.sessions[id] else { continue }
            result[id] = session
            // Ancestors too: a sub-agent's hit is grouped under its top-level thread.
            var depth = 0
            while let parent = session.parentID, let next = pipeline.state.sessions[parent], depth < 32 {
                result[parent] = next
                session = next
                depth += 1
            }
        }
        return result
    }

    /// The in-memory projection, for tests.
    var projectionForTesting: ProjectionState { pipeline.state }
}

// MARK: - App requests (docs/features/orchestration-extras.md)

extension EngineCore {
    /// Open app requests at most (A16, rule 5). The open set is otherwise unbounded (agents raise cards, and a
    /// producer's own cap forgets a subject without closing its card), and a write failure copies every open card into
    /// the retry batch. Kept below `appRequestWriteLimit`, so a compacted batch is always below the compaction
    /// threshold again and compaction runs at most once per that many changes, never on each.
    static let openAppRequestLimit = 128

    /// Adds one of BelloCode's own requests (secret, app approval) to the pending set: pinned in the thread, counted in
    /// "Needs you", persisted like the others (no value is ever in it) and kept across resyncs. A new request past
    /// `openAppRequestLimit` is refused with a reason the caller passes on (the card is not raised, nothing is
    /// dropped); replacing an open request by its ID is always accepted.
    func putAppRequest(_ request: AppRequest) throws {
        if pipeline.state.pending[request.id] == nil,
           pipeline.state.pending.values.reduce(0, { $0 + ($1.isAppOwned ? 1 : 0) }) >= Self.openAppRequestLimit
        {
            statistics.appRequestsRefused += 1
            appRequestRefusedSinceFree = true
            throw ExtrasError("\(Self.openAppRequestLimit) requests are already waiting for the person, so this one was not shown. Nothing was done; end your turn and say what you need.")
        }
        var reduction = Reduction()
        pipeline.state.putPending(.app(request), into: &reduction)
        commitAppRequestChange(reduction)
    }

    func resolveAppRequest(_ id: String) {
        guard id.hasPrefix(AppRequest.idPrefix) else { return }
        let wasOpen = pipeline.state.pending[id] != nil
        var reduction = Reduction()
        pipeline.state.resolvePending(id, into: &reduction)
        commitAppRequestChange(reduction)
        if wasOpen, appRequestRefusedSinceFree {
            appRequestRefusedSinceFree = false
            appRequestSlotSignal?.yield()
        }
    }

    /// A coalescing signal: each element means "a slot freed after a card was refused for the limit" (R6).
    func appRequestSlotSignals() -> AsyncStream<Void> {
        appRequestSlotSignal?.finish()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        appRequestSlotSignal = continuation
        return stream
    }

    func appRequest(_ id: String) -> AppRequest? {
        if case .app(let request) = pipeline.state.pending[id] { return request }
        return nil
    }

    func appRequests() -> [AppRequest] {
        pipeline.state.pending.values.compactMap { if case .app(let request) = $0 { request } else { nil } }
    }

    /// BelloCode's own requests that a relaunch would restore: everything pending is written first, then the table is
    /// read. A request resolved in memory whose removal could not be written yet is still listed (W11). Nil when the
    /// table cannot be read.
    func durableAppRequests() async -> [AppRequest]? {
        await flushWrites()
        guard let rows = try? await store.pendingRequests() else { return nil }
        return rows.compactMap { if case .app(let request) = $0 { request } else { nil } }
    }

    /// Whether a session is known (scheduler destinations, wake targets).
    func knownSession(_ id: SessionID) -> Session? { pipeline.state.sessions[id] }

    /// What a session's rules let it do, read from the server (the projection keeps only the recognised mode, which
    /// cannot tell no rules from custom ones). Falls back to the known mode; nil when neither is available (FV02). For
    /// the calling agent only: a target a ceiling is checked against is read with `serverPermissionBreadth`, so a cached
    /// narrower mode never stands in for rules that cannot be read (R09).
    func permissionBreadth(_ id: SessionID) async -> PermissionBreadth? {
        if let breadth = await serverPermissionBreadth(id) { return breadth }
        return knownSession(id)?.permissionMode.map(PermissionBreadth.mode)
    }

    /// What a session's rules let it do, read from the server now; nil when they cannot be read (no cached fallback).
    func serverPermissionBreadth(_ id: SessionID) async -> PermissionBreadth? {
        guard let client = try? await currentClient(), let info = try? await client.session(id.rawValue) else { return nil }
        return PermissionBreadth(rules: info.permissions)
    }

    /// The directory a session runs in, read from the server now; nil when it cannot be read (a session can be moved).
    func serverSessionDirectory(_ id: SessionID) async -> String? {
        guard let client = try? await currentClient(), let info = try? await client.session(id.rawValue) else { return nil }
        return info.location.directory
    }

    /// Transient text from the session's model and context (`session.generate`); history unchanged.
    func generate(_ sessionID: SessionID, prompt: String) async throws -> String {
        try await call { try await $0.generate(sessionID: sessionID.rawValue, prompt: prompt) }
    }

    /// A synthetic message (not the person's): opencode admits it durably and starts a run unless `resume` is false.
    ///
    /// The one gate for the app's own wakes (F04): a thread under a `WakeHold` (another thread's interrupt, or a stopped
    /// last run) gets the message without a run, so no wake releases the queue opencode parked after the stop. Only the
    /// person's own Resume passes `honoursHold: false`. Returns the hold that kept the thread stopped, if any.
    ///
    /// A wake that would start a run first waits for the thread's policy transitions (a rules upgrade, B4). A thread
    /// whose rules are not confirmed gets the message without a run (`WakeHold.rulesUnconfirmed`); the person's own
    /// Resume is refused there, as a send is.
    @discardableResult
    func postSynthetic(
        _ sessionID: SessionID, text: String, metadata: JSONValue? = nil, resume: Bool = true, honoursHold: Bool = true
    ) async throws -> WakeHold? {
        var hold: WakeHold?
        if resume {
            if honoursHold {
                await awaitPolicyTransitions(sessionID)
                if policyUncertain.contains(sessionID) { hold = .rulesUnconfirmed }
            } else {
                try await awaitConfirmedPolicy(sessionID)
            }
        }
        if hold == nil, resume && honoursHold { hold = await wakeHold(sessionID) }
        // A held wake says so in the transcript (its note shows the description), never as if it had woken the thread.
        let description = hold.map { hold in
            "Held, not started (\(hold.reason)): " + String((text.split(separator: "\n").first.map(String.init) ?? text).prefix(140))
        }
        // The message itself says it was held (R14): a later check for it (after a lost answer or a relaunch) recovers
        // the disposition with it instead of taking it for a wake.
        var stored = metadata
        if let hold {
            var object: [String: JSONValue] = if case .object(let existing) = metadata { existing } else { [:] }
            object[Self.heldWakeMetadataKey] = .string(hold.reason)
            stored = .object(object)
        }
        try await call {
            try await $0.postSynthetic(
                sessionID: sessionID.rawValue, text: text, description: description, metadata: stored, resume: resume && hold == nil)
        }
        if hold != nil { EngineSignposts.log.info("a wake was posted without starting a run: the thread is held") }
        return hold
    }

    /// A synthetic message's metadata key that marks it as posted into a held thread (its value: the hold's reason).
    static let heldWakeMetadataKey = "bellocode_held"

    /// The hold a thread is under now, read from the server (the plugin writes the interrupt hold; the event may lag),
    /// else from the projection when the server cannot be asked.
    func wakeHold(_ sessionID: SessionID) async -> WakeHold? {
        let fresh = try? await call { try await $0.session(sessionID.rawValue) }
        guard let session = fresh.map(Mapping.session) ?? pipeline.state.sessions[sessionID] else { return nil }
        return WakeHold.of(session)
    }

    /// Merges top-level keys into a session's metadata (read from the server first, so other writers' keys survive).
    /// Updates of one session's metadata from this app run one at a time (deep review 1, C9): a second update reads
    /// what the first wrote, so concurrent link edits never drop each other.
    func mergeSessionMetadata(_ sessionID: SessionID, _ update: @Sendable (RawJSON?) -> [String: Any]) async throws {
        await lockMetadata(sessionID)
        defer { unlockMetadata(sessionID) }
        let dto = try await call { try await $0.session(sessionID.rawValue) }
        let current = Mapping.session(dto).metadata
        let object = update(current)
        let data = try JSONSerialization.data(withJSONObject: object)
        let value = try JSONValue.parse(data)
        try await call { try await $0.updateSession(sessionID.rawValue, SessionUpdateRequest(metadata: value)) }
        var reduction = Reduction()
        pipeline.state.updateSession(sessionID, into: &reduction) { $0.metadata = RawJSON(String(decoding: data, as: UTF8.self)) }
        commitAppRequestChange(reduction)
    }

    private func lockMetadata(_ sessionID: SessionID) async {
        while metadataBusy.contains(sessionID) {
            await withCheckedContinuation { metadataWaiters[sessionID, default: []].append($0) }
        }
        metadataBusy.insert(sessionID)
    }

    private func unlockMetadata(_ sessionID: SessionID) {
        metadataBusy.remove(sessionID)
        for waiter in metadataWaiters.removeValue(forKey: sessionID) ?? [] { waiter.resume() }
    }

    /// For tests: metadata updates of a session waiting for an earlier one.
    func metadataWaiterCount(_ sessionID: SessionID) -> Int { metadataWaiters[sessionID]?.count ?? 0 }

    private func commitAppRequestChange(_ reduction: Reduction) { commitExternal(reduction) }
}


// MARK: - Auto triage (docs/features/auto-mode.md)

/// What the Auto service needs to judge one request, read from the projection in one hop.
struct AutoRequestContext: Sendable {
    var request: BelloCore.PermissionRequest
    var session: Session
    /// The project root, its other session directories (worktrees) and the session's own directory.
    var roots: [String]
    var threadTitle: String?
    /// The tool call that asked, when it is in the message cache.
    var tool: BelloCore.ToolCall?
    /// Configured code roots (in scope).
    var codeRoots: [String] = []
}

extension EngineCore {
    /// A coalescing signal (newest only): each element means "triage has new entries"; call `takeAutoTriage()`.
    func autoTriageSignals() -> AsyncStream<Void> {
        autoTriageSignal?.finish()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        autoTriageSignal = continuation
        if !pipeline.state.autoTriage.isEmpty { continuation.yield() }
        return stream
    }

    /// Triage entries not handed out yet (each once), oldest first.
    func takeAutoTriage() -> [BelloCore.PermissionRequest] {
        let fresh = pipeline.state.autoTriage.values.filter { !pipeline.state.autoDispatched.contains($0.id.rawValue) }
        for request in fresh { pipeline.state.autoDispatched.insert(request.id.rawValue) }
        return fresh.sorted { ($0.received, $0.id.rawValue) < ($1.received, $1.id.rawValue) }
    }

    /// Risk notices since the last call, and how many were dropped because the outbox was full.
    func takeRiskNotices() -> (events: [RiskNoticeEvent], dropped: Int) {
        defer {
            riskNoticeOutbox.removeAll()
            riskNoticesDropped = 0
        }
        return (riskNoticeOutbox, riskNoticesDropped)
    }

    /// The project of a pending request's session.
    func pendingSessionProject(_ id: PermissionRequestID) -> ProjectID? {
        guard let request = pipeline.state.pending[id.rawValue] else { return nil }
        return pipeline.state.sessions[request.sessionID]?.projectID
    }

    func isInAutoTriage(_ id: PermissionRequestID) -> Bool { pipeline.state.autoTriage[id.rawValue] != nil }

    /// Requests in triage now (diagnostics and tests).
    var autoTriageCount: Int { pipeline.state.autoTriage.count }

    func autoContext(for id: PermissionRequestID) -> AutoRequestContext? {
        let state = pipeline.state
        guard let request = state.autoTriage[id.rawValue], let session = state.sessions[request.sessionID] else { return nil }
        var roots = [session.directory]
        if let project = state.projects[session.projectID]?.directory { roots.append(project) }
        for other in state.sessions.values where other.projectID == session.projectID && !roots.contains(other.directory) {
            roots.append(other.directory)
            if roots.count > 64 { break }
        }
        var tool: BelloCore.ToolCall?
        if let messageID = request.toolMessageID, let callID = request.toolCallID, let message = state.messages[messageID] {
            tool = message.parts.lazy.compactMap(\.content.toolCall).first { $0.callID == callID }
        }
        return AutoRequestContext(request: request, session: session, roots: roots, threadTitle: session.title, tool: tool, codeRoots: state.codeRoots)
    }

    /// Code roots in scope for the risk policy (Auto decisions and Full-access notices from now on).
    func setCodeRoots(_ roots: CodeRoots) { pipeline.state.codeRoots = roots.directories }

    /// Shows a triaged request to the person (Auto escalated it, or its session left Auto).
    func escalateAutoRequest(_ id: PermissionRequestID, _ escalation: AutoEscalation?) {
        var reduction = Reduction()
        pipeline.state.escalateTriage(id.rawValue, escalation, into: &reduction)
        commit(reduction)
    }

    /// Replies to a request still in triage (Auto's own `once` or `reject`). Removed when the server acknowledges.
    func replyAutoRequest(_ id: PermissionRequestID, reply: PermissionReply, message: String?) async throws {
        guard reply != .always else { throw EngineError.conflict("Auto never replies always.") }
        guard let request = pipeline.state.autoTriage[id.rawValue] else { throw EngineError.conflict("The request is no longer waiting for Auto.") }
        do {
            try await call {
                try await $0.replyPermission(
                    sessionID: request.sessionID.rawValue, requestID: id.rawValue,
                    decision: PermissionDecision(rawValue: reply.rawValue), message: message)
            }
        } catch EngineError.notFound(let detail) {
            resolve(id.rawValue)
            throw EngineError.conflict(detail)
        }
        resolve(id.rawValue)
    }

    /// Attaches risk notices or an Auto approval to a tool call (creating the part if its events have not arrived).
    func annotateTool(_ sessionID: SessionID, messageID: MessageID, callID: String, _ body: @Sendable (inout ToolRisk) -> Void) {
        var reduction = Reduction()
        pipeline.state.updateMessage(messageID, persist: true, into: &reduction, create: { nil }) { message in
            EventReducer.mutateTool(&message, callID: callID, name: nil, at: .now) { call in
                var risk = call.risk ?? ToolRisk()
                body(&risk)
                call.risk = risk.isEmpty ? nil : risk
            }
        }
        commit(reduction)
    }
}
