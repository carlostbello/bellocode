import BelloCore
import Foundation
import Observation

/// One message's view state.
///
/// Threading: `@MainActor`. Replaced only when the engine publishes a higher `revision`, so a streaming token
/// invalidates exactly this model (the tail message), never the thread's message list or other messages.
@MainActor
@Observable
public final class MessageModel: Identifiable {
    public let id: MessageID
    /// The message as shown: the server's copy with sub-agent cards decorated with their child's live state.
    public private(set) var message: Message
    /// The server's copy (revision order is decided on it).
    private var server: Message
    /// Increases each time the decoration changes, so `revision` changes with it and caches keyed by it refresh.
    private var overlayBump = 0
    private let childStatus: ((SessionID) -> ChildTaskStatus?)?

    init(_ message: Message, childStatus: ((SessionID) -> ChildTaskStatus?)? = nil) {
        id = message.id
        server = message
        self.message = message
        self.childStatus = childStatus
        if childStatus != nil { self.message = decorated() }
    }

    /// Cache parsed Markdown and layout by `(id, revision)` and the rendering parameters.
    public var revision: Int { message.revision }

    /// Applies a newer copy; returns whether anything changed.
    @discardableResult
    func update(_ newer: Message, force: Bool = false) -> Bool {
        guard force ? newer != server : newer.revision > server.revision else { return false }
        server = newer
        message = decorated()
        return true
    }

    /// The child IDs of this message's sub-agent cards.
    var childIDs: [SessionID] {
        server.parts.compactMap { if case .subagent(let reference) = $0.content { reference.childSessionID } else { nil } }
    }

    /// Re-reads the children's live state; returns whether the shown message changed.
    @discardableResult
    func refreshOverlay() -> Bool {
        let next = decorated()
        guard next.parts != message.parts else { return false }
        overlayBump += 1
        message = next
        message.revision = server.revision + overlayBump
        return true
    }

    private func decorated() -> Message {
        guard let childStatus, server.parts.contains(where: { if case .subagent = $0.content { true } else { false } }) else {
            var copy = server
            copy.revision = server.revision + overlayBump
            return copy
        }
        var copy = server
        copy.revision = server.revision + overlayBump
        for index in copy.parts.indices {
            guard case .subagent(var reference) = copy.parts[index].content, let child = reference.childSessionID else { continue }
            reference.liveStatus = childStatus(child)
            copy.parts[index].content = .subagent(reference)
        }
        return copy
    }
}

/// Everything one open thread shows: its messages (as stable IDs plus per-message models), pending approvals and
/// questions, the follow-up queue, and composer-relevant state.
///
/// Threading and ownership: `@MainActor`. Created by `Engine.openThread(_:)`, which returns the same instance while it
/// is open. Every `openThread` call takes one lease and every `close()` releases one; the subscription is torn down
/// only when the last lease is released (or at `Engine.stop()`), so one window closing or evicting a thread never
/// freezes another window showing it. It subscribes to its own `.thread` topic only, so other threads' traffic never
/// wakes it. View-local state (scroll position, focus, follow-tail) belongs to each window's views, not this model.
///
/// Invalidation: `messageIDs` changes only when a message is added, removed or reordered; streaming changes reach only
/// the affected `MessageModel` (`message(_:)`). Follow-tail and scroll position are the view's concern and live
/// outside this model.
///
/// Content appears from the cache first (`phase == .cached`), then reconciles with the server; it is never blank while
/// loading unless the cache has nothing.
@MainActor
@Observable
public final class ThreadModel: Identifiable {
    public enum Phase: Hashable, Sendable {
        /// Opened; the cached window is being read (milliseconds).
        case opening
        /// Showing the cached window.
        case ready
        /// The thread was deleted on the server.
        case deleted
    }

    public let sessionID: SessionID
    public nonisolated var id: SessionID { sessionID }

    public private(set) var phase: Phase = .opening
    public private(set) var session: Session?
    public private(set) var status: SessionAttention?
    /// Loaded messages, oldest first. Identity is the server's message ID.
    public private(set) var messageIDs: [MessageID] = []
    /// Older messages exist (in the cache or on the server); call `loadOlder()`.
    public private(set) var hasOlder = false
    public private(set) var isLoadingOlder = false
    /// Approvals and questions blocking this thread, oldest first, including those of its child sessions (sub-agents):
    /// a request whose `sessionID` differs from `sessionID` came from that child. Shown pinned above the composer.
    public private(set) var pendingRequests: [PendingRequest] = []
    /// Requests whose reply is in flight (show them disabled, not gone).
    public private(set) var submittingRequestIDs: Set<String> = []
    /// Follow-ups admitted (or being admitted) but not yet delivered, oldest first.
    public private(set) var queue: [QueuedPrompt] = []
    /// Queued follow-ups whose Steer Now the server has not answered yet: shown "Requesting steer…" in every window,
    /// across thread switches and in a model reopened after the last one closed (NV4-04, V12; UX rule 5). Held by the
    /// engine (`SteerRequests`), not by this model.
    public var steerRequestIDs: Set<MessageID> { steerRequests.ids(sessionID) }
    /// Sends whose delivery is unknown (every answer was lost), or that a retry found were not sent, oldest first. Pin
    /// them above the composer with `retryUnconfirmed(_:)` (same prompt ID, so at most once on the server) and, for a
    /// not-sent entry, `takeUnconfirmed(_:)` to edit it again. Never offer to send their text as a new prompt.
    public private(set) var unconfirmedSends: [UnconfirmedSend] = []
    /// The last command failure, for an inline error; cleared by the next successful command.
    public private(set) var lastError: EngineError?
    /// App-owned per-thread state (pin, snooze, settle, scroll anchor). The draft is `draft`.
    public private(set) var uiState: ThreadUIState

    /// The unsent composer text. Persisted (debounced) and restored on relaunch.
    ///
    /// Empty until `isDraftLoaded`: the stored draft is read with the thread's cached window. An edit made before then
    /// is not persisted on its own; it is merged with the stored draft (`mergeDrafts`) when that arrives, or when the
    /// thread closes first, so neither text is lost.
    public var draft: String {
        didSet {
            guard draft != oldValue else { return }
            guard isDraftLoaded else {
                draftEditedBeforeLoad = true
                return
            }
            scheduleDraftSave()
        }
    }
    /// The stored draft has been read into `draft`. Editors should show `draft` only after this (or reconcile then).
    public private(set) var isDraftLoaded = false
    /// Reading the thread (and so its stored draft) failed before the draft loaded. Editors write nothing meanwhile and
    /// offer `retryDraftLoad()`.
    public private(set) var isDraftLoadFailed = false

    @ObservationIgnored private var draftEditedBeforeLoad = false
    @ObservationIgnored private var models: [MessageID: MessageModel] = [:]
    @ObservationIgnored private var keys: [MessageID: MessageSortKey] = [:]
    @ObservationIgnored let core: EngineCore
    @ObservationIgnored private let tasks = TaskBox()
    @ObservationIgnored private var loadGeneration = 0
    /// Older pages were loaded; the server's newest-window flag no longer describes this window.
    @ObservationIgnored private var didPage = false
    @ObservationIgnored private var subscription: ChangeSubscription?
    @ObservationIgnored weak var engine: Engine?
    @ObservationIgnored private let steerRequests: SteerRequests
    /// Outstanding `Engine.openThread` leases (one per holder, typically one per window).
    @ObservationIgnored private(set) var leaseCount = 0
    /// Torn down: the subscription is cancelled and the engine no longer returns this instance.
    @ObservationIgnored public private(set) var isClosed = false

    init(sessionID: SessionID, core: EngineCore, store: ProjectionStore, engine: Engine) {
        self.sessionID = sessionID
        self.core = core
        self.engine = engine
        steerRequests = engine.steerRequests
        uiState = ThreadUIState(sessionID: sessionID)
        draft = ""
        let subscription = store.observe(.thread(sessionID))
        self.subscription = subscription
        tasks.set(
            "changes",
            Task { [weak self] in
                for await change in subscription {
                    guard let self else { return }
                    self.apply(change)
                }
            })
        reload()
    }

    // MARK: - Derived state

    /// The model for one message.
    public func message(_ id: MessageID) -> MessageModel? { models[id] }

    /// A turn is running (or stopping).
    public var isRunning: Bool {
        switch status?.status {
        case .running, .stopping: return true
        case .awaitingApproval, .awaitingAnswer:
            // BelloCode's own requests (a secret card, an app approval) do not hold a run open: the agent ended its
            // turn and will be woken. The thread needs the person but is not running.
            if !pendingRequests.isEmpty, pendingRequests.allSatisfy(\.isApp) { return session?.isRunning ?? false }
            return true
        case .unknown, .failed, .finishedUnread, .idle: return false
        case nil: return session?.isRunning ?? false
        }
    }

    /// The server restarted while a turn ran: it still lists the session as busy, but no process runs it. The UI
    /// offers `settleUnknownStatus()` (Stop) and `resumeAfterRestart()` (Resume) instead of acting on its own.
    public var isStatusUnknown: Bool { status?.status == .unknown }

    /// Stop for a turn whose status is unknown: asks the server to interrupt, then shows it as interrupted.
    public func settleUnknownStatus() async { await run { try await $0.settleOrphan(self.sessionID) } }

    /// Resume for a turn whose status is unknown: marks it interrupted, then sends `prompt` so the agent continues.
    @discardableResult
    public func resumeAfterRestart(
        prompt: String = "Continue where you left off. Your previous run was interrupted when opencode restarted."
    ) async -> MessageID? {
        await settleUnknownStatus()
        guard lastError == nil else { return nil }
        return await send(prompt)
    }

    /// The user asked to stop and the server has not confirmed yet.
    public var isStopping: Bool { status?.status == .stopping }

    /// A first prompt here waits until opencode has BelloCode's tools in this thread's folder (a new worktree).
    public var isWaitingForAppTools: Bool {
        guard let directory = session?.directory, let engine else { return false }
        return engine.orchestration.isAwaitingTools(in: directory)
    }

    /// The server has not confirmed this thread's permission rules (B4): sending is refused until the mode is chosen
    /// again or a read shows current rules, and the app's wakes post here without starting a run.
    public var isPolicyUnconfirmed: Bool {
        guard let id = session?.id, let engine else { return false }
        return engine.root.unconfirmedPolicies.contains(id)
    }

    /// What Return does in the composer: send now when idle, queue (or steer) while running.
    public var sendMode: PromptDelivery? { isRunning ? .queue : nil }

    // MARK: - Commands

    /// Sends `text`, or the draft when `text` is nil. Idle: appears at once as `.sending`. Running: queued (or
    /// steered). `lastError` is set on failure. Returns the message ID once the server admitted it.
    ///
    /// Only a send of the draft (`text` nil) clears the draft, and only its failure puts the text back. Explicit text
    /// never touches the draft, even when the draft holds the same words: the composer clears its own submission
    /// before preparing attachments, and by dispatch the draft can be a newer one another window saved with the same
    /// text but different mentions (R4-01). Text equality is never taken as proof that the draft is the one sent.
    @discardableResult
    public func send(
        _ text: String? = nil, attachments: PromptAttachments = .none, delivery: PromptDelivery? = nil
    ) async -> MessageID? {
        let fromDraft = text == nil
        let text = text ?? draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return nil }
        if fromDraft { draft = "" }
        do {
            let id = try await core.sendPrompt(sessionID, text: text, attachments: attachments, delivery: delivery)
            lastError = nil
            return id
        } catch {
            let failure = EngineError.from(error)
            lastError = failure
            // Delivery unknown: the text stays in `unconfirmedSends` under its ID; back in the draft it would invite a
            // second send under a new ID.
            if failure != .deliveryUnknown, fromDraft, draft.isEmpty { draft = text }
            // Show the held send together with the error (the change bus may deliver it a moment later).
            if failure == .deliveryUnknown { await refreshUnconfirmed() }
            return nil
        }
    }

    /// Checks an unconfirmed send with opencode and, if it does not have it, resends it under the same ID.
    public func retryUnconfirmed(_ id: MessageID) async {
        await core.retryUnconfirmed(id)
        await refreshUnconfirmed()
    }

    /// Discards a send that opencode definitively does not have (it is not put back in the composer).
    public func discardUnconfirmed(_ id: MessageID) async {
        await core.discardUnconfirmed(id)
        await refreshUnconfirmed()
    }

    /// Removes a send that a retry found was not sent and returns its text, to edit and send again.
    public func takeUnconfirmed(_ id: MessageID) async -> String? {
        let text = await core.takeUnconfirmed(id)
        await refreshUnconfirmed()
        return text
    }

    private func refreshUnconfirmed() async {
        let current = await core.unconfirmedSends(sessionID)
        if current != unconfirmedSends { unconfirmedSends = current }
    }

    /// Runs a server slash command (`/name arguments`). Returns whether the server accepted it; `lastError` otherwise.
    @discardableResult
    public func runCommand(
        _ name: String, arguments: String, attachments: PromptAttachments = .none, delivery: PromptDelivery? = nil
    ) async -> Bool {
        do {
            try await core.runCommand(sessionID, name: name, arguments: arguments, attachments: attachments, delivery: delivery)
            lastError = nil
            return true
        } catch {
            lastError = EngineError.from(error)
            return false
        }
    }

    /// Stops the running turn. Shows "Stopping" at once; the server's events confirm.
    public func stop() async { await run { try await $0.interrupt(self.sessionID) } }

    public func steer(_ id: MessageID) async {
        let added = steerRequests.insert(id, in: sessionID)
        defer { if added { steerRequests.remove(id, in: sessionID) } }
        await run { try await $0.steerQueued(id) }
    }

    /// Steer Now from the UI: the request belongs to the engine, not to the view or model that asked, so leaving the
    /// thread, closing the window or releasing the model neither cancels it nor loses its "Requesting steer…" state
    /// (V12). A second request for the same prompt while one is in flight does nothing.
    public func requestSteer(_ id: MessageID) {
        guard steerRequests.insert(id, in: sessionID) else { return }
        let task = Task { [weak self, core, steerRequests, sessionID] in
            defer { steerRequests.remove(id, in: sessionID) }
            do {
                try await core.steerQueued(id)
                self?.lastError = nil
            } catch {
                self?.lastError = EngineError.from(error)
            }
        }
        if let engine { engine.track(task) }
    }

    public func cancelQueued(_ id: MessageID) async { await run { try await $0.cancelQueued(id) } }

    /// Replies to a permission request: once, always (for its listed scopes) or reject.
    public func reply(to id: PermissionRequestID, _ reply: PermissionReply, message: String? = nil) async {
        submittingRequestIDs.insert(id.rawValue)
        defer { submittingRequestIDs.remove(id.rawValue) }
        await run { try await $0.replyPermission(id, reply: reply, message: message) }
    }

    public func answer(_ id: QuestionID, _ answers: [String: QuestionAnswer]) async {
        submittingRequestIDs.insert(id.rawValue)
        defer { submittingRequestIDs.remove(id.rawValue) }
        await run { try await $0.replyQuestion(id, answers: answers) }
    }

    public func dismiss(_ id: QuestionID) async {
        submittingRequestIDs.insert(id.rawValue)
        defer { submittingRequestIDs.remove(id.rawValue) }
        await run { try await $0.dismissQuestion(id) }
    }

    /// Answers one of BelloCode's own requests (a secret card, an app approval; docs/features/orchestration-extras.md).
    /// The card stays until the answer is applied; a failure shows on it.
    public func respond(to request: AppRequest, _ response: AppRequestResponse) async {
        guard let extras = engine?.extras else { return }
        submittingRequestIDs.insert(request.id)
        defer { submittingRequestIDs.remove(request.id) }
        do {
            try await extras.respond(to: request.id, response)
            lastError = nil
        } catch {
            lastError = .failed(ExtrasError.message(error))
        }
    }

    /// Whether a secret is saved under `label` (the card's "Use Saved Value").
    public func savedSecretExists(label: String) -> Bool { engine?.extras.secrets.hasSaved(label: label) ?? false }

    /// Placeholder secrets need the egress proxy (secret manager).
    public var placeholderSecretsAvailable: Bool { engine?.secretManager?.placeholdersAvailable ?? false }

    public func setModel(_ model: ModelSelection) async { await run { try await $0.setModel(self.sessionID, model: model) } }
    public func setAgent(_ agent: String) async { await run { try await $0.setAgent(self.sessionID, agent: agent) } }
    public func setPermissionMode(_ mode: PermissionMode) async {
        await run { try await $0.setPermissionMode(self.sessionID, mode: mode) }
    }

    /// Marks the thread seen (clears "finished, unread"; approvals and questions stay until answered).
    public func markViewed() async { await run { try await $0.markViewed(self.sessionID) } }

    /// Updates app-owned thread state (pin, snooze, settle, scroll anchor).
    public func updateUIState(_ body: @escaping @Sendable (inout ThreadUIState) -> Void) {
        body(&uiState)
        let id = sessionID
        let core = self.core
        engine?.track(Task { await core.updateThreadUI(id, body) })
    }

    public func clearError() { lastError = nil }

    private func run(_ body: @escaping (EngineCore) async throws -> Void) async {
        do {
            try await body(core)
            lastError = nil
        } catch {
            lastError = EngineError.from(error)
        }
    }

    // MARK: - Paging

    /// Loads the previous page (from the cache, else the server) and prepends it.
    public func loadOlder() async {
        guard hasOlder, !isLoadingOlder, let first = messageIDs.first, let key = keys[first] else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        let generation = loadGeneration
        do {
            let page = try await core.loadOlder(sessionID, before: key)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            var older: [MessageID] = []
            for message in page.messages where models[message.id] == nil && message.sortKey < key {
                models[message.id] = makeModel(message)
                keys[message.id] = message.sortKey
                older.append(message.id)
            }
            if !older.isEmpty { messageIDs = older + messageIDs }
            didPage = true
            hasOlder = page.hasOlder
        } catch {
            if !(error is CancellationError) { lastError = EngineError.from(error) }
        }
    }

    func acquireLease() { leaseCount += 1 }

    /// Releases one lease (taken by `Engine.openThread`). The draft is saved each time; the last release unsubscribes
    /// and tells the engine the thread is no longer shown. Extra releases are ignored.
    public func close() {
        guard !isClosed else { return }
        leaseCount = max(0, leaseCount - 1)
        guard leaseCount == 0 else {
            saveDraftNow()
            return
        }
        tearDown()  // saves the draft once
    }

    /// Ends the model regardless of outstanding leases (engine stop).
    func tearDown() {
        guard !isClosed else { return }
        isClosed = true
        leaseCount = 0
        saveDraftNow()
        subscription?.cancel()
        subscription = nil
        tasks.cancelAll()
        engine?.threadClosed(self)
    }

    // MARK: - Applying changes

    private func reload() {
        loadGeneration += 1
        let generation = loadGeneration
        let core = self.core
        let id = sessionID
        tasks.set(
            "reload",
            Task { [weak self] in
                let snapshot = try? await core.threadSnapshot(id)
                guard let self, generation == self.loadGeneration, !Task.isCancelled else { return }
                guard let snapshot else {
                    if !self.isDraftLoaded { self.isDraftLoadFailed = true }
                    return
                }
                self.applySnapshot(snapshot)
            })
    }

    private func applySnapshot(_ snapshot: ThreadSnapshot) {
        let signpost = EngineSignposts.publish.beginInterval("threadSnapshot")
        defer { EngineSignposts.publish.endInterval("threadSnapshot", signpost) }
        session = snapshot.session
        status = snapshot.status
        var newModels: [MessageID: MessageModel] = [:]
        var newKeys: [MessageID: MessageSortKey] = [:]
        for message in snapshot.messages {
            if let existing = models[message.id] {
                existing.update(message, force: true)
                newModels[message.id] = existing
            } else {
                newModels[message.id] = makeModel(message)
            }
            newKeys[message.id] = message.sortKey
        }
        models = newModels
        keys = newKeys
        let ids = snapshot.messages.map(\.id)
        if ids != messageIDs { messageIDs = ids }
        hasOlder = snapshot.hasOlder
        pendingRequests = snapshot.pending
        queue = snapshot.queue
        if snapshot.unconfirmed != unconfirmedSends { unconfirmedSends = snapshot.unconfirmed }
        uiState = snapshot.ui
        if !isDraftLoaded { hydrateDraft(stored: snapshot.ui.draft) }
        if phase != .deleted { phase = .ready }
    }

    /// Reads the thread again when its stored draft has not loaded (after a failure, or a slow read).
    public func retryDraftLoad() {
        guard !isDraftLoaded, !isClosed else { return }
        isDraftLoadFailed = false
        reload()
    }

    /// Internal (not private) so tests can drive an exact change sequence.
    func apply(_ change: ChangeSet) {
        let signpost = EngineSignposts.publish.beginInterval("threadApply")
        defer { EngineSignposts.publish.endInterval("threadApply", signpost) }
        if change.overflowed || change.resetThreads.contains(sessionID) {
            reload()
            return
        }
        if change.removedSessions.contains(sessionID) {
            session = nil
            phase = .deleted
        }
        if let updated = change.sessions[sessionID], updated != session { session = updated }
        if let updated = change.statuses[sessionID], updated != status { status = updated }
        if !change.removedMessages.isEmpty {
            let removed = change.removedMessages.filter { models[$0] != nil }
            if !removed.isEmpty {
                for id in removed {
                    models[id] = nil
                    keys[id] = nil
                }
                messageIDs.removeAll { removed.contains($0) }
            }
        }
        if !change.messages.isEmpty { upsert(change.messages.values.sorted { $0.sortKey < $1.sortKey }) }
        if !change.pending.isEmpty || !change.resolvedRequests.isEmpty {
            var byID = Dictionary(pendingRequests.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            for id in change.resolvedRequests { byID[id] = nil }
            for (id, request) in change.pending { byID[id] = request }
            let updated = byID.values.sorted { $0.received == $1.received ? $0.id < $1.id : $0.received < $1.received }
            if updated != pendingRequests { pendingRequests = updated }
        }
        if !change.queue.isEmpty || !change.removedQueue.isEmpty {
            var byID = Dictionary(queue.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            for id in change.removedQueue { byID[id] = nil }
            for (id, prompt) in change.queue { byID[id] = prompt }
            let updated = byID.values.sorted { $0.created == $1.created ? $0.id < $1.id : $0.created < $1.created }
            if updated != queue { queue = updated }
        }
        if !change.unconfirmed.isEmpty || !change.removedUnconfirmed.isEmpty {
            var updated = unconfirmedSends.filter { !change.removedUnconfirmed.contains($0.id) }
            for send in change.unconfirmed.values.sorted(by: { $0.id < $1.id }) {
                if let index = updated.firstIndex(where: { $0.id == send.id }) { updated[index] = send } else { updated.append(send) }
            }
            if updated != unconfirmedSends { unconfirmedSends = updated }
        }
        if let serverHasOlder = change.historyHasOlder[sessionID], !didPage, serverHasOlder != hasOlder {
            hasOlder = serverHasOlder
        }
        if let ui = change.threadUI[sessionID] {
            // The draft is owned here while open; other fields follow the store.
            var merged = ui
            merged.draft = uiState.draft
            if merged != uiState { uiState = merged }
        }
    }

    private func upsert(_ messages: [Message]) {
        var ids = messageIDs
        var listChanged = false
        for message in messages {
            if let model = models[message.id] {
                // The model decides on the server revision: its shown `revision` runs ahead of the server's by the
                // sub-agent decoration bumps, so comparing against that would drop the next server updates.
                guard model.update(message) else { continue }
                if keys[message.id] != message.sortKey {
                    keys[message.id] = message.sortKey
                    ids.removeAll { $0 == message.id }
                    insert(message.id, key: message.sortKey, into: &ids)
                    listChanged = true
                }
            } else {
                // Only messages inside the loaded window; older ones arrive through `loadOlder()`.
                if hasOlder, let first = ids.first, let firstKey = keys[first], message.sortKey < firstKey { continue }
                models[message.id] = makeModel(message)
                keys[message.id] = message.sortKey
                insert(message.id, key: message.sortKey, into: &ids)
                listChanged = true
            }
        }
        if listChanged { messageIDs = ids }
    }

    private func makeModel(_ message: Message) -> MessageModel {
        guard let engine else { return MessageModel(message) }
        return MessageModel(message, childStatus: { [weak engine] id in engine?.orchestration.status(of: id) })
    }

    /// Children whose state changed: re-decorates the sub-agent cards that show them (narrow: only those messages).
    func refreshChildStatus(_ children: Set<SessionID>) {
        for model in models.values where model.childIDs.contains(where: children.contains) { model.refreshOverlay() }
    }

    private func insert(_ id: MessageID, key: MessageSortKey, into ids: inout [MessageID]) {
        if let last = ids.last, let lastKey = keys[last], lastKey < key {
            ids.append(id)
            return
        }
        var low = 0
        var high = ids.count
        while low < high {
            let mid = (low + high) / 2
            if let midKey = keys[ids[mid]], midKey < key { low = mid + 1 } else { high = mid }
        }
        ids.insert(id, at: low)
    }

    // MARK: - Draft

    private func scheduleDraftSave() {
        let text = draft
        let id = sessionID
        let core = self.core
        tasks.set(
            "draft",
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await core.updateThreadUI(id) { $0.draft = text }
            })
    }

    private func saveDraftNow() {
        tasks.remove("draft")
        let text = draft
        let id = sessionID
        let core = self.core
        if isDraftLoaded {
            engine?.track(Task { await core.updateThreadUI(id) { $0.draft = text } })
        } else if draftEditedBeforeLoad {
            // Closed before the stored draft was read: merge with it where it lives instead of replacing it.
            engine?.track(Task { await core.updateThreadUI(id) { $0.draft = ThreadModel.mergeDrafts(stored: $0.draft, local: text) } })
        }
        // Otherwise nothing was read or typed: writing the empty placeholder would erase the stored draft.
    }

    /// Installs the stored draft, merged with anything set before it arrived.
    private func hydrateDraft(stored: String) {
        let local = draft
        let merged = draftEditedBeforeLoad ? Self.mergeDrafts(stored: stored, local: local) : stored
        draftEditedBeforeLoad = false
        isDraftLoaded = true
        isDraftLoadFailed = false
        if merged != draft { draft = merged }
        if merged == stored { tasks.remove("draft") } else { scheduleDraftSave() }
    }

    /// Joins a stored draft with text entered before it was read: the stored text first, then a blank line and the
    /// newer text. Identical or extending text is not duplicated.
    nonisolated static func mergeDrafts(stored: String, local: String) -> String {
        if stored.isEmpty { return local }
        if local.isEmpty || local == stored { return stored }
        if local.hasPrefix(stored) { return local }
        return stored + "\n\n" + local
    }

    /// For tests and diagnostics: the number of message models held.
    var loadedMessageCount: Int { models.count }
}
