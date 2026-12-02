import BelloCore
import Foundation
import Observation
import OpenCodeKit

/// One node for the UI. Observed per node, so one child changing state re-renders one row.
@MainActor
@Observable
public final class TaskNodeModel: Identifiable {
    public let id: SessionID
    public private(set) var node: TaskNode

    init(_ node: TaskNode) {
        id = node.id
        self.node = node
    }

    func update(_ newer: TaskNode) {
        if newer != node { node = newer }
    }
}

/// A lineage tree (a top-level thread and everything below it), for the Agents panel and the header strip.
/// `rows` changes only when the shape changes; `aggregate` only when a count changes.
@MainActor
@Observable
public final class LineageModel: Identifiable {
    public let rootID: SessionID
    public nonisolated var id: SessionID { rootID }
    /// Depth-first, the root first (depth 0).
    public private(set) var rows: [LineageRow] = []
    public private(set) var aggregate = LineageAggregate()

    init(rootID: SessionID) {
        self.rootID = rootID
    }

    func update(rows newRows: [LineageRow], aggregate newAggregate: LineageAggregate) {
        if newRows != rows { rows = newRows }
        if newAggregate != aggregate { aggregate = newAggregate }
    }

    public var hasChildren: Bool { rows.count > 1 }
}

/// Whether the bundled plugin answers for a location (its tools exist only when it does).
public enum OrchestrationPluginStatus: Hashable, Sendable {
    case unknown
    case ready(tools: Int)
    /// Loaded but a different contract version or tools missing: the tools may misbehave.
    case incompatible(String)
    case unavailable(String)

    public var label: String {
        switch self {
        case .unknown: "Checking orchestration tools…"
        case .ready(let tools): "Orchestration tools ready (\(tools))"
        case .incompatible(let reason): "Orchestration tools incompatible: \(reason)"
        case .unavailable(let reason): "Orchestration tools unavailable: \(reason)"
        }
    }

    public var isReady: Bool { if case .ready = self { true } else { false } }
}

/// The orchestration model (docs/features/orchestration.md): the task graph over every session (parent/child from
/// opencode, kind and summary from `metadata.bellocode`), node states with "waiting on children", aggregates, cascade
/// stop, follow-ups, and the app-hosted client-MCP tools.
///
/// Threading and ownership: `@MainActor`, owned by `Engine` (`engine.orchestration`). It subscribes to the `.lineage`
/// topic only (session and status changes, never tokens) and updates the node and lineage models a change touches.
/// Persistence: none of its own. The graph is rebuilt from the cached sessions at launch and from the server on resync;
/// opencode keeps parent links and the plugin's metadata, so children survive app restarts.
@MainActor
@Observable
public final class OrchestrationService {
    /// Bumps when any parent/child link or fan-out group changes (the sidebar re-nests then, never on state changes).
    public private(set) var structureRevision = 0
    public private(set) var pluginStatus: OrchestrationPluginStatus = .unknown

    /// The UI's handler for the `open_thread` app tool; returns false when no window can show it.
    @ObservationIgnored public var revealThread: (@MainActor (SessionID) -> Bool)?

    @ObservationIgnored public private(set) var graph = TaskGraph()
    @ObservationIgnored private var nodeModels: [SessionID: TaskNodeModel] = [:]
    @ObservationIgnored private var lineages: [SessionID: LineageModel] = [:]
    @ObservationIgnored private let core: EngineCore
    @ObservationIgnored private let store: ProjectionStore
    @ObservationIgnored private weak var engine: Engine?
    @ObservationIgnored private let tasks = TaskBox()
    @ObservationIgnored private var hosts: [String: ClientMCPHost] = [:]
    /// The server every host in `hosts` dials.
    @ObservationIgnored private var hostsConnection: ServerConnection?
    /// How many times opencode listed the app tools (each live MCP session does once): diagnostics, and proof in tests
    /// that a host reached the server.
    @ObservationIgnored private(set) var appToolListings = 0
    @ObservationIgnored private var started = false

    /// The locations the engine last chose to host (`toolLocations`, before dropping folders that do not exist), for
    /// noticing a thread in a location without tools.
    @ObservationIgnored var wantedLocations: Set<String> = []
    /// Asks the engine for a hosting pass (a thread appeared in, moved to or started in a location without app tools).
    @ObservationIgnored var locationsNeeded: (@MainActor () -> Void)?
    /// Locations whose app-tool host opencode has listed the tools of since the host started: a step there has them.
    @ObservationIgnored private var listedLocations: Set<String> = []
    @ObservationIgnored private var toolWaiters: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]
    /// Locations whose plugin view is being polled for the tools now, with the poll's token (R03).
    @ObservationIgnored private var confirming: [String: UUID] = [:]
    /// Locations a first prompt is waiting on (their tools are not listed yet), with the number of prompts waiting.
    /// Hosted first, as if a thread ran there; the composer shows the wait.
    public private(set) var awaitingTools: [String: Int] = [:]
    /// How long a first prompt waits for the tools in its location before it is sent without them.
    @ObservationIgnored var appToolsWait: Duration = .seconds(10)
    /// How long the plugin's view of a location is polled for the tools after opencode asked for them.
    @ObservationIgnored var appToolsConfirmLimit: Duration = .seconds(5)

    /// The client-MCP server name: tools appear to the agent as `bellocode_app_<tool>`.
    public nonisolated static let appServerName = "bellocode_app"
    /// Locations served at once (each holds one WebSocket per client-MCP server). Above it the least recently active
    /// locations go first; a thread that starts running in one gets it back at once (F01).
    public static let maxHostedLocations = 32

    init(core: EngineCore, store: ProjectionStore, engine: Engine) {
        self.core = core
        self.store = store
        self.engine = engine
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        let subscription = store.observe(.lineage)
        tasks.set(
            "lineage",
            Task { [weak self] in
                for await change in subscription {
                    guard let self else { return }
                    self.apply(change)
                }
            })
        reload()
    }

    func shutdown() async {
        tasks.cancelAll()
        let all = Array(hosts.values)
        hosts.removeAll()
        hostsConnection = nil
        listedLocations.removeAll()
        // Prompts waiting for the tools go on (the engine is stopping; they are not held for the whole wait).
        for waiters in toolWaiters.values { for waiter in waiters.values { waiter.finish() } }
        for host in all { await host.stop() }
        started = false
    }

    private func reload() {
        let core = self.core
        tasks.set(
            "reload",
            Task { [weak self] in
                let (sessions, statuses) = await core.allSessions()
                guard let self, !Task.isCancelled else { return }
                var graph = TaskGraph()
                graph.apply(sessions: sessions, statuses: statuses)
                self.replace(graph)
            })
    }

    private func replace(_ newGraph: TaskGraph) {
        let oldChildren = graph.children
        graph = newGraph
        for (id, node) in graph.nodes { nodeModels[id]?.update(node) }
        for id in nodeModels.keys where graph.nodes[id] == nil { nodeModels[id] = nil }
        for root in lineages.keys { refreshLineage(root) }
        if oldChildren != graph.children { structureRevision += 1 }
        refreshOpenThreads(Set(graph.nodes.keys))
        noticeLocations(Set(graph.nodes.keys))
    }

    func apply(_ change: ChangeSet) {
        if change.overflowed {
            reload()
            return
        }
        let before = graph.children
        let beforeGroups = Set(change.sessions.keys.compactMap { graph.nodes[$0]?.group })
        let result = graph.apply(
            sessions: Array(change.sessions.values), removed: Array(change.removedSessions), statuses: Array(change.statuses.values))
        for id in result.nodes {
            if let node = graph.nodes[id] { nodeModels[id]?.update(node) } else { nodeModels[id] = nil }
        }
        for root in result.roots where lineages[root] != nil { refreshLineage(root) }
        // A session that moved under a new root (rare) leaves its old lineage stale: refresh all then.
        let afterGroups = Set(change.sessions.keys.compactMap { graph.nodes[$0]?.group })
        if before != graph.children || beforeGroups != afterGroups {
            structureRevision += 1
            for root in lineages.keys { refreshLineage(root) }
        }
        refreshOpenThreads(result.nodes)
        noticeLocations(Set(change.sessions.keys).union(change.statuses.keys))
    }

    /// A thread created in, moved to or running in a location the engine is not hosting asks for a hosting pass.
    private func noticeLocations(_ ids: Set<SessionID>) {
        guard let locationsNeeded else { return }
        let missing = ids.contains { id in
            guard let session = graph.sessions[id], session.archivedAt == nil, !session.directory.isEmpty else { return false }
            return !wantedLocations.contains(session.directory)
        }
        if missing { locationsNeeded() }
    }

    /// Every location a thread of the app can run in (F01): the project folders and the folders of unarchived threads,
    /// worktrees included, as opencode attaches client-MCP tools to one location only. Running threads' locations first,
    /// then by the latest thread activity there; at most `maxHostedLocations`.
    func toolLocations(projects: [String]) -> [String] {
        Self.toolLocations(
            projects: projects, sessions: Array(graph.sessions.values),
            active: Set(graph.nodes.values.filter { $0.ownStatus.isActive }.map(\.id)), starting: Set(awaitingTools.keys),
            limit: Self.maxHostedLocations)
    }

    /// `starting`: locations a first prompt waits on, ranked with the running ones (their thread is about to run).
    nonisolated static func toolLocations(
        projects: [String], sessions: [Session], active: Set<SessionID>, starting: Set<String> = [], limit: Int
    ) -> [String] {
        struct Candidate {
            var active = false
            var latest = -Double.infinity
            var order = Int.max
        }
        var candidates: [String: Candidate] = [:]
        for (index, directory) in projects.enumerated() where !directory.isEmpty {
            candidates[directory, default: Candidate()].order = min(candidates[directory]?.order ?? .max, index)
        }
        for session in sessions where session.archivedAt == nil && !session.directory.isEmpty {
            var candidate = candidates[session.directory] ?? Candidate()
            candidate.latest = max(candidate.latest, session.updated.milliseconds)
            if active.contains(session.id) || session.isRunning { candidate.active = true }
            candidates[session.directory] = candidate
        }
        for directory in starting where !directory.isEmpty { candidates[directory, default: Candidate()].active = true }
        let ranked = candidates.sorted { lhs, rhs in
            if lhs.value.active != rhs.value.active { return lhs.value.active }
            if lhs.value.latest != rhs.value.latest { return lhs.value.latest > rhs.value.latest }
            if lhs.value.order != rhs.value.order { return lhs.value.order < rhs.value.order }
            return lhs.key < rhs.key
        }
        return ranked.prefix(max(0, limit)).map(\.key)
    }

    private func refreshLineage(_ root: SessionID) {
        lineages[root]?.update(rows: graph.rows(under: root), aggregate: graph.aggregate(under: root))
    }

    /// Re-decorates sub-agent cards in open parent threads whose child changed state.
    private func refreshOpenThreads(_ changed: Set<SessionID>) {
        guard let engine else { return }
        var byParent: [SessionID: Set<SessionID>] = [:]
        for id in changed { if let parent = graph.nodes[id]?.parentID { byParent[parent, default: []].insert(id) } }
        for (parent, children) in byParent { engine.loadedThread(parent)?.refreshChildStatus(children) }
    }

    // MARK: - Reads

    public func node(_ id: SessionID) -> TaskNodeModel? {
        if let model = nodeModels[id] { return model }
        guard let node = graph.nodes[id] else { return nil }
        let model = TaskNodeModel(node)
        nodeModels[id] = model
        return model
    }

    /// The lineage tree containing `id` (rooted at its top-level thread).
    public func lineage(containing id: SessionID) -> LineageModel {
        let root = graph.root(of: id)
        if let model = lineages[root] { return model }
        let model = LineageModel(rootID: root)
        model.update(rows: graph.rows(under: root), aggregate: graph.aggregate(under: root))
        lineages[root] = model
        if lineages.count > 64, let evict = lineages.keys.first(where: { $0 != root }) { lineages[evict] = nil }
        return model
    }

    public func children(of id: SessionID) -> [SessionID] { graph.children[id] ?? [] }
    public func rootID(of id: SessionID) -> SessionID { graph.root(of: id) }
    public func ancestors(of id: SessionID) -> [SessionID] { graph.ancestors(of: id) }
    public func status(of id: SessionID) -> ChildTaskStatus? { graph.nodes[id]?.status }

    /// The thread's own run ended while children still work (the thread status line says so).
    public func isWaitingOnChildren(_ id: SessionID) -> Bool { graph.nodes[id]?.status == .waitingOnChildren }

    /// Descendant counts, words ready ("2 running · 1 needs you"); empty without children.
    public func aggregate(under id: SessionID) -> LineageAggregate { graph.aggregate(under: id) }

    /// Top-level threads this thread created with `create_threads` (its fan-out), oldest first. Observable through
    /// `structureRevision`.
    public func createdThreads(by id: SessionID) -> [SessionID] {
        _ = structureRevision
        return graph.nodes.values.filter { $0.createdBy == id && $0.parentID == nil && $0.kind == .created }
            .sorted { $0.created == $1.created ? $0.id < $1.id : $0.created < $1.created }.map(\.id)
    }

    /// Top-level threads created by one `create_threads` call, oldest first.
    public func groupMembers(_ group: String) -> [SessionID] {
        graph.nodes.values.filter { $0.group == group && $0.parentID == nil }.sorted { $0.created < $1.created }.map(\.id)
    }

    // MARK: - Commands

    /// Stops a thread and every running descendant, deepest first (the plugin does the same for stops from any client;
    /// both are idempotent). A child's cancelled report would wake its parent: the plugin cuts that restart.
    public func stopTree(_ id: SessionID) async throws {
        let order = graph.descendants(of: id).reversed().filter { graph.nodes[$0]?.ownStatus.isActive == true }
        for child in order { try? await core.interrupt(child) }
        try await core.interrupt(id)
    }

    /// A follow-up to a child (or any thread): queued when it is running, else delivered now.
    @discardableResult
    public func sendFollowUp(_ text: String, to id: SessionID) async throws -> MessageID {
        let delivery: PromptDelivery? = graph.nodes[id]?.ownStatus.isActive == true ? .queue : nil
        return try await core.sendPrompt(id, text: text, attachments: .none, delivery: delivery)
    }

    /// Asks the plugin for its contract and tools in `directory` (call once the connection is live).
    public func checkPlugin(directory: String) async {
        do {
            let client = try await core.currentClient()
            let info = try await client.orchestrationInfo(directory: directory)
            if !info.isCompatible {
                pluginStatus = .incompatible("contract \(info.contract), expected \(OrchestrationContract.version)")
            } else if !info.missingTools.isEmpty {
                pluginStatus = .incompatible("missing \(info.missingTools.joined(separator: ", "))")
            } else {
                pluginStatus = .ready(tools: info.tools.count)
            }
        } catch let error as BrowserRPCError {
            if case .rpc(let type, _) = error, type.hasSuffix("unavailable") {
                pluginStatus = .unavailable("the bellocode plugin is not loaded")
            } else {
                pluginStatus = .unavailable(error.description)
            }
        } catch {
            pluginStatus = .unavailable("not connected")
        }
    }

    // MARK: - App-hosted tools (client MCP)

    /// Serves the app tools for these locations (at most `maxHostedLocations`, in the order given; hosts for others
    /// stop). Tools exist only while the app is connected; they vanish when it quits.
    public func hostAppTools(directories: [String]) async {
        let wanted = Array(directories.prefix(Self.maxHostedLocations))
        for (directory, host) in hosts where !wanted.contains(directory) {
            hosts[directory] = nil
            listedLocations.remove(directory)
            confirming[directory] = nil
            tasks.cancel("confirm-tools:\(directory)")
            await host.stop()
        }
        guard let client = try? await core.currentClient() else { return }
        // A host keeps dialling the server it was made for; after a restart (new port and password) replace them all.
        if hostsConnection != client.connection {
            let stale = hosts
            hosts = [:]
            listedLocations.subtract(stale.keys)
            for directory in stale.keys {
                confirming[directory] = nil
                tasks.cancel("confirm-tools:\(directory)")
            }
            hostsConnection = client.connection
            for host in stale.values { await host.stop() }
        }
        for directory in wanted where hosts[directory] == nil {
            let host = ClientMCPHost(
                name: Self.appServerName, directory: directory, dialer: WebSocketClientMCPDialer(connection: client.connection),
                provider: AppToolProvider(service: self))
            hosts[directory] = host
            // The host keeps this observer: it holds the host weakly, so a stopped host is released (R13).
            await host.observeState { [weak self, weak host] state in
                // Only a dropped socket (it then waits to redial) or a stop; never the start's own idle/connecting.
                switch state {
                case .waiting, .stopped:
                    guard let host else { return }
                    Task { @MainActor [weak self] in self?.hostDisconnected(directory, host: host) }
                case .idle, .connecting, .connected: break
                }
            }
            await host.start()
        }
    }

    public var hostedDirectories: [String] { Array(hosts.keys).sorted() }

    /// The host serving `directory` (tests: its lifetime after it stops).
    func hostForTesting(_ directory: String) -> ClientMCPHost? { hosts[directory] }

    /// opencode asked for the app tools at `directory`. That is not yet the moment a step there has them: opencode
    /// registers them after our answer (about 0.1 s later on 2.3.2, FV04). The location counts as having the tools once
    /// the plugin's view of it (`bellocode.info` → `appTools`, the registry a step's tools are taken from) lists them.
    func appToolsListed(directory: String) {
        appToolListings += 1
        guard let host = hosts[directory] else { return }
        confirmTools(in: directory, host: host, limit: appToolsConfirmLimit)
    }

    /// Polls the plugin's view of `directory` for the app tools (at most `limit`, replacing a poll in flight) and marks
    /// the location as having them on the first answer that lists them.
    private func confirmTools(in directory: String, host: ClientMCPHost, limit: Duration) {
        let core = self.core
        let token = UUID()
        confirming[directory] = token
        tasks.set(
            "confirm-tools:\(directory)",
            Task { [weak self] in
                let confirmed = await Self.confirmAppTools(in: directory, limit: limit) { try await core.currentClient() }
                guard let self else { return }
                if self.confirming[directory] == token { self.confirming[directory] = nil }
                guard !Task.isCancelled, confirmed, self.hosts[directory] === host else { return }
                self.listedLocations.insert(directory)
                for waiter in (self.toolWaiters[directory] ?? [:]).values { waiter.yield() }
            })
    }

    /// Whether the plugin's view of `directory` is being polled for the app tools now.
    func isConfirmingTools(in directory: String) -> Bool { confirming[directory] != nil }

    /// Polls the plugin at `directory` until it lists an app tool (true), or `limit` passes (false). A plugin that does
    /// not report `appTools`, or answers the RPC with a refusal of its own, cannot confirm: opencode's request for the
    /// list is then the best signal there is (true). No answer at all (no server, a transport error, a rejected request)
    /// is unknown, never ready (R11): it is asked again until `limit`, then false. Each probe is bounded by the same
    /// deadline and by cancellation, so a stalled plugin cannot hold the confirmation past it.
    nonisolated static func confirmAppTools(
        in directory: String, limit: Duration, client: @escaping @Sendable () async throws -> OpenCodeClient
    ) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !Task.isCancelled {
            switch await probeAppTools(in: directory, until: deadline, client: client) {
            case .listed, .cannotConfirm: return true
            case .unknown: break
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    enum ToolProbe: Sendable {
        case listed
        /// The plugin answered without a view of the tools (an older plugin, or one that refuses the request).
        case cannotConfirm
        /// Not listed yet, still activating, or no answer.
        case unknown
    }

    /// One `bellocode.info` probe, given up at `deadline` or when the caller is cancelled (R11).
    nonisolated static func probeAppTools(
        in directory: String, until deadline: ContinuousClock.Instant, client: @escaping @Sendable () async throws -> OpenCodeClient
    ) async -> ToolProbe {
        await withTaskGroup(of: ToolProbe?.self) { group in
            group.addTask {
                do {
                    let info = try await client().orchestrationInfo(directory: directory, attempts: 1)
                    guard let tools = info.appTools else { return .cannotConfirm }
                    return tools.contains(where: { $0.id.hasPrefix(appServerName + "_") }) ? .listed : .unknown
                } catch let error as BrowserRPCError {
                    // The plugin's own refusal: there is no view to ask. Still activating (`rpc.unavailable`), no answer
                    // (transport), a rejected request or a cancellation: unknown.
                    if case .rpc(let type, _) = error, !type.hasSuffix("unavailable") { return .cannotConfirm }
                    return .unknown
                } catch {
                    return .unknown
                }
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .unknown
        }
    }

    /// The host at `directory` lost its socket: opencode dropped the tools there until it lists them again.
    private func hostDisconnected(_ directory: String, host: ClientMCPHost) {
        guard hosts[directory] === host else { return }
        listedLocations.remove(directory)
        confirming[directory] = nil
        tasks.cancel("confirm-tools:\(directory)")
    }

    /// Whether opencode has the app tools at `directory` (the plugin listed them since its host connected).
    public func hasAppTools(in directory: String) -> Bool { listedLocations.contains(directory) }

    /// Whether a first prompt in `directory` is waiting for the app tools there (the composer says so).
    public func isAwaitingTools(in directory: String) -> Bool { awaitingTools[directory] != nil }

    /// Waits until opencode has listed the app tools at `directory`, at most `appToolsWait`, so a thread's first step in
    /// a location the app has not hosted yet (a new worktree) does not run without them (W6). The location is hosted
    /// first meanwhile (`toolLocations` ranks it with the running ones) and a hosting pass is requested. True when the
    /// tools are there; false after the wait (the prompt is then sent anyway: a missing tool set is a degraded step, a
    /// prompt that never goes is worse).
    public func waitForAppTools(in directory: String) async -> Bool {
        if directory.isEmpty || listedLocations.contains(directory) { return true }
        let (listed, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        toolWaiters[directory, default: [:]][key] = signal
        awaitingTools[directory, default: 0] += 1
        defer {
            toolWaiters[directory]?[key] = nil
            if toolWaiters[directory]?.isEmpty == true { toolWaiters[directory] = nil }
            if let count = awaitingTools[directory] { awaitingTools[directory] = count > 1 ? count - 1 : nil }
        }
        locationsNeeded?()
        // R03: a hosted location whose confirmation ran out (opencode listed the tools while the plugin there was slow to
        // answer) is never confirmed by a later listing; this wait asks the plugin again, for as long as it lasts.
        if let host = hosts[directory], confirming[directory] == nil { confirmTools(in: directory, host: host, limit: appToolsWait) }
        let wait = appToolsWait
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in listed { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: wait)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Runs one app tool call. Calls must be attributed to a session; targets must be in the caller's project.
    public func handleAppTool(_ call: ClientMCPCall) async -> ClientMCPResult {
        guard let caller = call.sessionID.map({ SessionID($0) }), let callerNode = graph.nodes[caller] else {
            return .error("BelloCode could not tell which thread made this call.")
        }
        let raw = call.arguments["threadID"]?.stringValue
        let id = raw.map { SessionID($0) } ?? caller
        guard let node = graph.nodes[id] else { return .error("No thread \(raw ?? id.rawValue).") }
        guard node.projectID == callerNode.projectID else {
            return .error("That thread is in another project; app tools act only within this project.")
        }
        if ContainerTools.all.contains(call.tool), let engine {
            let project = engine.root.projects.first { $0.projectID == callerNode.projectID }?.directory ?? callerNode.directory
            return await engine.handleContainerTool(call, caller: caller, projectDirectory: project)
        }
        if ExtrasTools.all.contains(call.tool), let engine {
            let project = engine.root.projects.first { $0.projectID == callerNode.projectID }?.directory ?? callerNode.directory
            let mode = await core.knownSession(caller)?.permissionMode
            let extrasCaller = ExtrasCaller(
                sessionID: caller, projectID: callerNode.projectID, directory: callerNode.directory, projectDirectory: project,
                permissionMode: mode)
            return await engine.extras.handle(call, caller: extrasCaller)
        }
        switch call.tool {
        case AppTools.openThread:
            guard raw != nil else { return .error("Give threadID.") }
            guard let reveal = revealThread, reveal(node.id) else { return .error("No BelloCode window is open.") }
            return ClientMCPResult(text: "Showing \"\(node.title)\" in BelloCode.")
        case AppTools.queue:
            return await queueTool(
                node, caller: caller, action: call.arguments["action"]?.stringValue ?? "list", item: call.arguments["messageID"]?.stringValue)
        default:
            return .error("Unknown tool \(call.tool).")
        }
    }

    private func queueTool(_ node: TaskNode, caller: SessionID, action: String, item: String?) async -> ClientMCPResult {
        // Steering pushes a queued prompt into another thread's current run: not for a thread whose permission mode is
        // broader than the caller's (F05, the plugin's thread_send ceiling).
        if action == "steer", node.id != caller {
            let own = await core.permissionBreadth(caller)
            // The target is read from the server, never a cached mode: unreadable counts as broadest (R09).
            let target = await core.serverPermissionBreadth(node.id)
            if PermissionCeiling.isBroader(target, than: own) {
                return .error(
                    "\"\(node.title)\" runs with broader permissions (\(target?.label ?? "unknown")) than this thread (\(own?.label ?? "unknown")), so only the user can steer its queue.")
            }
        }
        let queued = await core.queuedPrompts(node.id)
        switch action {
        case "list":
            guard !queued.isEmpty else { return ClientMCPResult(text: "No queued messages for \"\(node.title)\".") }
            return ClientMCPResult(
                text: queued.map { "- \($0.id.rawValue) [\($0.delivery == .steer ? "steer" : "queue")] \(String($0.text.prefix(200)))" }
                    .joined(separator: "\n"))
        case "cancel", "steer":
            guard let item, queued.contains(where: { $0.id.rawValue == item }) else {
                return .error("No queued message \(item ?? "(missing messageID)") in that thread.")
            }
            do {
                if action == "cancel" { try await core.cancelQueued(MessageID(item)) } else { try await core.steerQueued(MessageID(item)) }
                return ClientMCPResult(text: action == "cancel" ? "Cancelled \(item)." : "\(item) will be delivered at the next step.")
            } catch {
                return .error(EngineError.from(error).userMessage)
            }
        default:
            return .error("Unknown action \(action): use list, cancel or steer.")
        }
    }
}

/// The app's client-MCP tools (`bellocode_app_*`). Later packages add HTML preview, secret requests and pull-request
/// tools here: a definition in `definitions` and a case in `OrchestrationService.handleAppTool`.
public enum AppTools {
    public static let openThread = "open_thread"
    public static let queue = "queue"

    public static let definitions: [ClientMCPTool] = [
        ClientMCPTool(
            name: openThread,
            description: "Show a thread of this project in the BelloCode window (for example a thread you created or delegated). Only while the app is open.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["threadID": .object(["type": .string("string"), "description": .string("Thread to show.")])]),
                "required": .array([.string("threadID")]),
            ])),
        ClientMCPTool(
            name: queue,
            description: "List, cancel or steer the queued messages of this thread or another thread of this project.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "threadID": .object(["type": .string("string"), "description": .string("Default: this thread.")]),
                    "action": .object(["type": .string("string"), "enum": .array([.string("list"), .string("cancel"), .string("steer")])]),
                    "messageID": .object(["type": .string("string"), "description": .string("For cancel and steer.")]),
                ]),
            ])),
    ]
}

/// Forwards client-MCP calls to the main-actor service.
struct AppToolProvider: ClientMCPToolProvider {
    let service: OrchestrationService

    func tools(directory: String) async -> [ClientMCPTool] {
        await service.appToolsListed(directory: directory)
        return AppTools.definitions + ExtrasTools.definitions + ContainerTools.definitions
    }
    func call(_ call: ClientMCPCall) async -> ClientMCPResult { await service.handleAppTool(call) }
}
