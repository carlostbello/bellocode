import BelloCore
import Darwin
import Foundation
import MockOpenCode
import OpenCodeKit
import Testing

@testable import Engine

// F01 (1.0.2 review, blocker): opencode attaches a client-MCP server to one location, so the app's tools
// (`bellocode_app_*`, and the shared Chrome's) must be hosted for every folder a thread runs in: worktrees, and every
// project, not only the first eight.

@Suite("App tool locations")
struct AppToolLocationRankingTests {
    private func session(_ id: String, _ directory: String, updated: Double, archived: Bool = false) -> Session {
        Session(
            id: SessionID(id), projectID: ProjectID("p"), directory: directory, created: Timestamp(milliseconds: 1),
            updated: Timestamp(milliseconds: updated), archivedAt: archived ? Timestamp(milliseconds: updated) : nil)
    }

    @Test func worktreesAndEveryProjectAreLocations() {
        let projects = (1...9).map { "/p\($0)" }
        let sessions = [session("ses_wt", "/p1-wt", updated: 50), session("ses_9", "/p9", updated: 40)]
        let locations = OrchestrationService.toolLocations(projects: projects, sessions: sessions, active: [], limit: 32)
        #expect(Set(locations) == Set(projects + ["/p1-wt"]))
        // Most recent activity first, then the sidebar order.
        #expect(Array(locations.prefix(3)) == ["/p1-wt", "/p9", "/p1"])
    }

    @Test func runningLocationsComeFirstAndTheLeastRecentGoPastTheCap() {
        let sessions = (0..<40).map { session("ses_\($0)", "/wt\($0)", updated: Double(100 + $0)) } + [session("ses_old", "/old", updated: 1)]
        let locations = OrchestrationService.toolLocations(projects: [], sessions: sessions, active: [SessionID("ses_old")], limit: 32)
        #expect(locations.count == 32)
        #expect(locations.first == "/old", "a thread running in a location gets its tools back at once")
        #expect(!locations.contains("/wt0") && locations.contains("/wt39"))
    }

    @Test func archivedThreadsAndEmptyFoldersAreNotLocations() {
        let sessions = [session("ses_a", "/archived", updated: 9, archived: true), session("ses_b", "", updated: 9)]
        #expect(OrchestrationService.toolLocations(projects: ["/p"], sessions: sessions, active: [], limit: 32) == ["/p"])
    }
}

@Suite("App tool hosting", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct AppToolHostingTests {
    /// End to end through the engine and the mock server: a thread in a worktree folder, and a ninth project, each get a
    /// `bellocode_app` client-MCP socket for their own location without any explicit hosting call.
    @Test func aWorktreeThreadAndANinthProjectGetTheAppTools() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bellocode-hosting-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = (1...9).map { root.appending(path: "project\($0)", directoryHint: .isDirectory).path }
        let worktree = root.appending(path: "project1-wt", directoryHint: .isDirectory).path
        for directory in projects + [worktree] { try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true) }
        let harness = try await MockHarness.start(.empty(directory: projects[0]))
        let engine = try makeEngine(harness)
        await engine.start()
        defer { Task { await engine.stop(); await harness.stop() } }
        try await waitUntil("live") { engine.root.connection == .live }
        for directory in projects { await engine.addProject(directory: directory) }
        _ = try await engine.createThread(in: worktree, title: "in a worktree")
        func hosted(_ directory: String) async -> Bool {
            await harness.server.clientMCPConnections().contains { $0.name == OrchestrationService.appServerName && $0.directory == directory }
        }
        #expect(await waitUntilAsync(timeout: .seconds(20)) { await hosted(worktree) }, "the worktree location has the app tools")
        #expect(await waitUntilAsync(timeout: .seconds(20)) { await hosted(projects[8]) }, "the ninth project has the app tools")
        #expect(Set(engine.orchestration.hostedDirectories).isSuperset(of: Set(projects + [worktree])))
    }

    /// 1.0.3 W13 (Astra R13): a host that stopped (its location is no longer served) is released. Its state observer
    /// used to capture the host strongly and stay installed, so every replaced host leaked with its provider.
    @Test func aStoppedHostIsReleased() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bellocode-host-leak-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = root.appending(path: "scratch", directoryHint: .isDirectory).path
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        let harness = try await MockHarness.start(.empty(directory: root.path))
        let engine = try makeEngine(harness)
        await engine.start()
        defer { Task { await engine.stop(); await harness.stop() } }
        try await waitUntil("live") { engine.root.connection == .live }
        await engine.orchestration.hostAppTools(directories: [scratch])
        weak var host = engine.orchestration.hostForTesting(scratch)
        #expect(host != nil)
        #expect(await waitUntilAsync(timeout: .seconds(20)) {
            await harness.server.clientMCPConnections().contains { $0.name == OrchestrationService.appServerName && $0.directory == scratch }
        }, "the host connected")

        await engine.orchestration.hostAppTools(directories: [])
        #expect(engine.orchestration.hostForTesting(scratch) == nil)
        #expect(await waitUntilAsync(timeout: .seconds(10)) { host == nil }, "the stopped host is still retained")
    }
}

/// W6: a thread's first step in a location the app has not hosted yet (a new worktree) could start before opencode had
/// the app tools there, as hosting follows the thread's creation asynchronously. The first prompt now waits, bounded and
/// shown on the thread, until opencode has listed the tools in its location.
@Suite("First prompt and app tools", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct FirstPromptAppToolsTests {
    struct Fixture {
        let root: URL
        let project: String
        let worktree: String
        let harness: MockHarness
        let engine: Engine

        func stop() async {
            await harness.server.clearHTTPFaults()
            await engine.stop()
            await harness.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    func start() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "bellocode-first-\(UUID().uuidString)", directoryHint: .isDirectory)
        let project = root.appending(path: "project", directoryHint: .isDirectory).path
        let worktree = root.appending(path: "project-wt", directoryHint: .isDirectory).path
        for directory in [project, worktree] { try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true) }
        let harness = try await MockHarness.start(.empty(directory: project))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        await engine.addProject(directory: project)
        try await waitUntil("project hosted") { engine.orchestration.hasAppTools(in: project) }
        // From here opencode's client-MCP sockets are held at the door: the new location cannot get its tools yet.
        await harness.server.injectHTTPFault(
            HTTPFault(pathPrefix: "/api/experimental/client-mcp", action: .holdRequest(gate: "client-mcp"), count: nil))
        return Fixture(root: root, project: project, worktree: worktree, harness: harness, engine: engine)
    }

    @Test func theFirstPromptInANewLocationWaitsForTheAppTools() async throws {
        let fixture = try await start()
        let engine = fixture.engine
        let session = try await engine.createThread(in: fixture.worktree, title: "new worktree")
        let thread = engine.openThread(session.id)
        try await waitUntil("known") { thread.session != nil }
        let send = Task { await thread.send("hello") }
        try await waitUntil("waiting for the tools") { thread.isWaitingForAppTools }
        #expect(await fixture.harness.server.promptBodies().isEmpty, "nothing is delivered before the tools are there")
        await fixture.harness.server.clearHTTPFaults()
        await fixture.harness.server.releaseResponses(gate: "client-mcp")
        let id = await send.value
        #expect(id != nil, "\(String(describing: thread.lastError))")
        #expect(engine.orchestration.hasAppTools(in: fixture.worktree), "the tools were listed before the prompt went")
        #expect(!thread.isWaitingForAppTools)
        #expect(await fixture.harness.server.promptBodies().count == 1)
        thread.close()
        await fixture.stop()
    }

    /// FV04: opencode asking for the tool list is not the moment a step has the tools (it registers them after the
    /// answer). The wait ends only once the plugin's view of the location (`bellocode.info` → `appTools`) lists them.
    @Test func theWaitEndsOnlyWhenThePluginListsTheTools() async throws {
        let fixture = try await start()
        let engine = fixture.engine
        let session = try await engine.createThread(in: fixture.worktree, title: "new worktree")
        let thread = engine.openThread(session.id)
        try await waitUntil("known") { thread.session != nil }
        // The plugin's answers are held from here. The send reaches its wait first (R08: under load the listing could
        // otherwise come before it); then the socket is let through and opencode lists the tools.
        await fixture.harness.server.clearHTTPFaults()
        await fixture.harness.server.injectHTTPFault(
            HTTPFault(pathPrefix: "/api/rpc/bellocode/info", action: .holdRequest(gate: "info"), count: nil))
        let send = Task { await thread.send("hello") }
        try await waitUntil("waiting for the tools") { thread.isWaitingForAppTools }
        await fixture.harness.server.releaseResponses(gate: "client-mcp")
        let listed = await waitUntilAsync(timeout: .seconds(20)) {
            await fixture.harness.server.clientMCPConnections().contains { $0.directory == fixture.worktree && !$0.tools.isEmpty }
        }
        #expect(listed, "opencode has asked for and received the tool list")
        #expect(thread.isWaitingForAppTools, "still waiting: the plugin has not confirmed the tools")
        #expect(!engine.orchestration.hasAppTools(in: fixture.worktree))
        #expect(await fixture.harness.server.promptBodies().isEmpty, "nothing is delivered before the plugin sees the tools")
        await fixture.harness.server.clearHTTPFaults()
        await fixture.harness.server.releaseResponses(gate: "info")
        let id = await send.value
        #expect(id != nil, "\(String(describing: thread.lastError))")
        #expect(engine.orchestration.hasAppTools(in: fixture.worktree))
        #expect(await fixture.harness.server.promptBodies().count == 1)
        thread.close()
        await fixture.stop()
    }

    /// R03: opencode listed the tools while the location's plugin was still activating, and the confirmation ran out.
    /// No later listing comes, so the next prompt's wait asks the plugin again and ends as soon as it lists them, instead
    /// of waiting out its limit and sending without them.
    @Test func aConfirmationThatRanOutIsAskedAgainByTheNextWait() async throws {
        let fixture = try await start()
        let engine = fixture.engine
        engine.orchestration.appToolsConfirmLimit = .milliseconds(200)
        engine.orchestration.appToolsWait = .seconds(20)
        let session = try await engine.createThread(in: fixture.worktree, title: "new worktree")
        let thread = engine.openThread(session.id)
        try await waitUntil("known") { thread.session != nil }
        let listings = engine.orchestration.appToolListings
        await fixture.harness.server.setOrchestrationPlugin(false)
        await fixture.harness.server.clearHTTPFaults()
        await fixture.harness.server.releaseResponses(gate: "client-mcp")
        try await waitUntil("opencode listed the tools and the confirmation ran out", timeout: .seconds(20)) {
            engine.orchestration.appToolListings > listings && !engine.orchestration.isConfirmingTools(in: fixture.worktree)
        }
        #expect(!engine.orchestration.hasAppTools(in: fixture.worktree))
        await fixture.harness.server.setOrchestrationPlugin(true)
        let id = await thread.send("hello")
        #expect(id != nil, "\(String(describing: thread.lastError))")
        #expect(engine.orchestration.hasAppTools(in: fixture.worktree), "the wait confirmed the tools before the prompt went")
        #expect(await fixture.harness.server.promptBodies().count == 1)
        thread.close()
        await fixture.stop()
    }

    @Test func aPromptIsSentAfterTheBoundedWait() async throws {
        let fixture = try await start()
        let engine = fixture.engine
        engine.orchestration.appToolsWait = .milliseconds(200)
        let session = try await engine.createThread(in: fixture.worktree, title: "tools never come")
        let thread = engine.openThread(session.id)
        try await waitUntil("known") { thread.session != nil }
        let id = await thread.send("hello")
        #expect(id != nil, "\(String(describing: thread.lastError))")
        #expect(!thread.isWaitingForAppTools)
        #expect(await fixture.harness.server.promptBodies().count == 1, "the prompt goes without the tools after the wait")
        // A later prompt in the project folder, whose tools are there, does not wait.
        let other = try await engine.createThread(in: fixture.project, title: "project")
        #expect(engine.orchestration.hasAppTools(in: fixture.project))
        #expect(try await engine.send("again", to: other.id) != MessageID(""))
        thread.close()
        await fixture.stop()
    }
}

/// F01 on the pinned opencode with the bundled plugin, no model prompt: a git worktree thread and the ninth project see
/// the app's tools in their own location (`bellocode.info` → `appTools`), as the project root does. HOME and XDG live in
/// a temporary directory; the server is stopped before the test returns.
@Suite("App tool hosting real binary", .serialized, .enabled(if: EngineRepo.vendoredOpencode != nil, "run Scripts/fetch-opencode.sh"),
       .timeLimit(.minutes(10)))
@MainActor
struct AppToolHostingRealBinaryTests {
    @Test func aWorktreeThreadAndANinthProjectHaveTheAppTools() async throws {
        let executable = try #require(EngineRepo.vendoredOpencode)
        let main = try await TempRepo.make("project1")
        defer { main.remove() }
        let worktree = main.base.appending(path: "project1-wt", directoryHint: .isDirectory).path
        try await main.git("worktree", "add", "-q", "-b", "wt", worktree)
        var others: [TempRepo] = []
        defer { for repo in others { repo.remove() } }
        for index in 2...9 { others.append(try await TempRepo.make("project\(index)")) }
        let supervisor = ServerSupervisor(
            configuration: ServerConfiguration(
                executableURL: executable, dataRoot: main.base.appending(path: "server", directoryHint: .isDirectory),
                expectedVersion: EngineRepo.pinnedVersion, pluginDirectory: OrchestrationRealBinaryTests.pluginDirectory))
        var configuration = EngineConfiguration(server: .supervised(supervisor), store: .inMemory)
        configuration.defaultDirectory = main.path
        let engine = try Engine(configuration: configuration)
        await engine.start()
        for directory in [main.path] + others.map(\.path) { await engine.addProject(directory: directory) }
        try await waitUntil("live", timeout: .seconds(30)) { engine.root.connection == .live }
        let thread = try await engine.createThread(in: worktree, title: "worktree thread")
        let client = try await engine.core.currentClient()
        let session = try await client.session(thread.id.rawValue)
        #expect(session.location.directory == worktree, "the thread runs in the worktree location")

        func appTools(_ directory: String) async -> [String] {
            guard let output = try? await client.pluginRPC(OrchestrationContract.rpcID, "info", input: .object([:]), directory: directory),
                  case .array(let items) = output["appTools"] ?? .null
            else { return [] }
            return items.compactMap { $0["id"]?.stringValue }
        }
        let expected = Set(ExtrasTools.all.map { OrchestrationService.appServerName + "_" + $0 })
        var counts: [String: Int] = [:]
        for directory in [main.path, worktree, others[7].path] {
            let ready = await waitUntilAsync(timeout: .seconds(60)) { Set(await appTools(directory)).isSuperset(of: expected) }
            counts[directory] = await appTools(directory).count
            #expect(ready, "app tools in \(directory): \(counts[directory] ?? 0)")
        }
        print("F01 real: hosted \(engine.orchestration.hostedDirectories.count) locations; app tools per location \(counts.values.sorted())")

        let pid = await supervisor.childPID
        await engine.stop()
        if let pid { #expect(kill(pid, 0) != 0, "server child \(pid) still running") }
    }

    /// FV01 on the pinned binary, no prompt: a thread created in the project and then moved into a worktree (what
    /// delegate_task does for a worktree child) gets the app's tools in the worktree from the `session.moved` event alone,
    /// without a reconnect or a rebuild; the engine's view of the thread follows the move.
    @Test func aThreadMovedIntoAWorktreeGetsTheAppTools() async throws {
        let executable = try #require(EngineRepo.vendoredOpencode)
        let main = try await TempRepo.make("project", files: ["f.txt": "a\n"])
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
        let projectID = try await client.location(directory: main.path).project.id
        let worktree = try await client.createWorktree(WorktreeCreateRequest(projectID: projectID, name: "child")).directory
        let session = try await client.createSession(SessionCreateRequest(directory: main.path, title: "child"))
        let id = SessionID(session.id)
        try await waitUntil("known", timeout: .seconds(20)) { engine.orchestration.node(id) != nil }
        let resyncs = await engine.core.statistics.resyncs

        try await Self.move(session.id, to: worktree, endpoint: client)
        #expect(
            await waitUntilAsync(timeout: .seconds(20)) { await engine.core.knownSession(id)?.directory == worktree },
            "the engine's view of the thread follows the move")
        #expect(
            await waitUntilAsync(timeout: .seconds(60)) { engine.orchestration.hasAppTools(in: worktree) },
            "the engine hosted the worktree and opencode has the tools there")
        let expected = Set((AppTools.definitions + ExtrasTools.definitions + ContainerTools.definitions).map { OrchestrationService.appServerName + "_" + $0.name })
        func appTools() async -> Set<String> {
            guard let output = try? await client.pluginRPC(OrchestrationContract.rpcID, "info", input: .object([:]), directory: worktree),
                  case .array(let items) = output["appTools"] ?? .null
            else { return [] }
            return Set(items.compactMap { $0["id"]?.stringValue })
        }
        let listed = await appTools()
        #expect(listed.isSuperset(of: expected), "app tools in the worktree: \(listed.count) of \(expected.count)")
        #expect(await engine.core.statistics.resyncs == resyncs, "no reconnect or rebuild was needed")
        print("FV01 real: moved thread's worktree has \(listed.count) app tools")

        let pid = await supervisor.childPID
        await engine.stop()
        if let pid { #expect(kill(pid, 0) != 0, "server child \(pid) still running") }
    }

    /// R01 and R02 on the pinned binary, no prompt. opencode loads the plugin once per location. The project's instance
    /// runs the wait `delegate_task` and `create_threads` run before a first prompt in a worktree, and sees the worktree's
    /// app tools as soon as that location has them (it used to answer "none" for any other location and wait out its
    /// limit). Both instances use one process-wide state (the metadata lock, event de-duplication, cascades): the same
    /// registry, and a session event every instance receives is handled by only one of them.
    @Test func anotherLocationsInstanceSeesTheAppToolsAndSharesItsState() async throws {
        let executable = try #require(EngineRepo.vendoredOpencode)
        let main = try await TempRepo.make("project", files: ["f.txt": "a\n"])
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
        let projectID = try await client.location(directory: main.path).project.id
        let worktree = try await client.createWorktree(WorktreeCreateRequest(projectID: projectID, name: "child")).directory
        _ = try await engine.createThread(in: worktree, title: "worktree thread")
        #expect(await waitUntilAsync(timeout: .seconds(60)) {
            engine.orchestration.hasAppTools(in: main.path) && engine.orchestration.hasAppTools(in: worktree)
        }, "both locations have the app tools")

        func shared(_ directory: String, _ input: [String: OpenCodeKit.JSONValue] = [:]) async -> OpenCodeKit.JSONValue? {
            try? await client.pluginRPC(OrchestrationContract.rpcID, "shared", input: .object(input), directory: directory)
        }
        let waited = await shared(main.path, ["appToolsIn": .string(worktree), "waitMs": .number(8_000)])
        let appTools: OpenCodeKit.JSONValue? = waited?["appTools"]
        let result = appTools?["result"]?.stringValue
        #expect(result == "ready", "the project's instance sees the worktree's app tools: \(String(describing: appTools))")
        let projectState = await shared(main.path)
        let worktreeState = await shared(worktree)
        let projectRegistry = projectState?["id"]?.stringValue
        let worktreeRegistry = worktreeState?["id"]?.stringValue
        #expect(projectRegistry != nil)
        #expect(projectRegistry == worktreeRegistry, "one registry for both locations")
        let registered: [OpenCodeKit.JSONValue] = projectState?["locations"]?.arrayValue ?? []
        let locations = Set(registered.compactMap { $0.stringValue })
        #expect(locations.isSuperset(of: [main.path, worktree]), "registered locations: \(locations)")

        // Two marker sessions, one after the other. Each instance receives events in order, so once both instances have
        // received the second, both have received (and decided on) the first.
        let first = try await client.createSession(SessionCreateRequest(directory: main.path, title: "marker 1")).id
        let second = try await client.createSession(SessionCreateRequest(directory: main.path, title: "marker 2")).id
        func events(_ sessionID: String, _ directory: String) async -> [OpenCodeKit.JSONValue] {
            let output = await shared(directory, ["sessionID": .string(sessionID)])
            let entries: [OpenCodeKit.JSONValue] = output?["events"]?.arrayValue ?? []
            return entries.filter { $0["type"]?.stringValue == "session.created" }
        }
        #expect(await waitUntilAsync(timeout: .seconds(30)) {
            for directory in [main.path, worktree] {
                if await events(second, directory).isEmpty { return false }
            }
            return true
        }, "both instances received the second marker's creation")
        var received = 0
        var handled = 0
        for directory in [main.path, worktree] {
            let entries = await events(first, directory)
            received += entries.count
            handled += entries.filter { $0["handled"]?.boolValue == true }.count
        }
        #expect(received == 2, "each instance received the first marker's creation once")
        #expect(handled == 1, "one instance handled it")
        print("R01 real: wait from the project for the worktree: \(result ?? "nil") after \(appTools?["elapsedMs"]?.numberValue ?? -1) ms; R02: received \(received), handled \(handled)")

        let pid = await supervisor.childPID
        await engine.stop()
        if let pid { #expect(kill(pid, 0) != 0, "server child \(pid) still running") }
    }

    /// `POST /api/session/{id}/move` (session.move), as the plugin's `ctx.session.move` does.
    static func move(_ sessionID: String, to directory: String, endpoint client: OpenCodeClient) async throws {
        let connection = client.connection
        var request = URLRequest(url: connection.baseURL.appending(path: "api/session/\(sessionID)/move"))
        request.httpMethod = "POST"
        let password = connection.credentials.clientEnvironment["OPENCODE_PASSWORD"] ?? ""
        request.setValue(
            "Basic " + Data("\(ServerCredentials.username):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["directory": directory])
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 204)
    }

    /// F05 and F11 on the pinned binary, no prompt: the approval an agent needs before driving a broader thread asks in
    /// every mode below Full access, and a saved "always" for it changes nothing (the plugin's evaluate hook); the
    /// cross-project approval asks in Ask and Auto-edit (the mode rules name it).
    @Test func theBroaderThreadApprovalAlwaysAsks() async throws {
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
        _ = try await client.orchestrationInfo(directory: main.path)
        for mode in [PermissionMode.ask, .autoEdit, .auto] {
            let thread = try await engine.createThread(in: main.path, title: "caller \(mode.rawValue)", permissionMode: mode)
            let request = PermissionCreateRequest(action: "bellocode_broader_thread", resources: ["ses_target"], save: ["ses_target"])
            let first = try await client.evaluatePermission(sessionID: thread.id.rawValue, request)
            #expect(first.effect == .ask, "\(mode.rawValue): \(first.effect)")
            try await client.replyPermission(sessionID: thread.id.rawValue, requestID: first.id, decision: .always)
            let again = try await client.evaluatePermission(sessionID: thread.id.rawValue, request)
            #expect(again.effect == .ask, "\(mode.rawValue) after a saved grant: \(again.effect)")
        }
        // Another project's threads: Ask and Auto-edit threads ask (opencode allows an action no rule names), and the
        // person's "always" for that project is kept.
        for mode in [PermissionMode.ask, .autoEdit] {
            let thread = try await engine.createThread(in: main.path, title: "cross \(mode.rawValue)", permissionMode: mode)
            let directory = "/elsewhere/\(mode.rawValue)"
            let request = PermissionCreateRequest(action: "bellocode_other_project", resources: [directory], save: [directory])
            let first = try await client.evaluatePermission(sessionID: thread.id.rawValue, request)
            #expect(first.effect == .ask, "\(mode.rawValue): \(first.effect)")
            try await client.replyPermission(sessionID: thread.id.rawValue, requestID: first.id, decision: .always)
            let again = try await client.evaluatePermission(sessionID: thread.id.rawValue, request)
            #expect(again.effect == .allow, "\(mode.rawValue): the saved grant for that project applies")
        }
        let pid = await supervisor.childPID
        await engine.stop()
        if let pid { #expect(kill(pid, 0) != 0, "server child \(pid) still running") }
    }
}

/// R11 (1.0.3 Astra re-verification): confirming the app tools fails to "unknown" when the plugin cannot be asked, and a
/// stalled probe cannot hold the confirmation past its limit or past cancellation.
@Suite("App tool confirmation is bounded", .timeLimit(.minutes(3)))
struct AppToolConfirmationTests {
    /// No server answers: every request fails as a refused connection.
    struct Refusing: HTTPTransport {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.cannotConnectToHost) }
    }

    /// The plugin never answers: every request waits until it is cancelled.
    struct Stalling: HTTPTransport {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await Task.sleep(for: .seconds(3_600))
            throw URLError(.timedOut)
        }
    }

    static func client(_ transport: any HTTPTransport) -> @Sendable () async throws -> OpenCodeClient {
        let client = OpenCodeClient(
            connection: ServerConnection(baseURL: URL(string: "http://127.0.0.1:9")!, credentials: ServerCredentials(password: "x")), transport: transport)
        return { client }
    }

    @Test func noAnsweringServerIsNotReady() async {
        let confirmed = await OrchestrationService.confirmAppTools(in: "/repo", limit: .milliseconds(200), client: Self.client(Refusing()))
        #expect(!confirmed, "a transport error is unknown, never ready")
    }

    /// Runs the confirmation in a task and reports whether it finished (and with what) within `within`.
    func finishes(within: Duration, cancelAfter: Duration? = nil, _ limit: Duration) async -> Bool? {
        let (results, report) = AsyncStream<Bool?>.makeStream()
        let confirm = Task {
            report.yield(await OrchestrationService.confirmAppTools(in: "/repo", limit: limit, client: Self.client(Stalling())))
        }
        let timer = Task {
            if let cancelAfter {
                try? await Task.sleep(for: cancelAfter)
                confirm.cancel()
            }
            try? await Task.sleep(for: within)
            report.yield(nil)
        }
        defer {
            confirm.cancel()
            timer.cancel()
        }
        for await result in results { return result }
        return nil
    }

    @Test func aStalledProbeEndsAtTheLimit() async {
        let result = await finishes(within: .seconds(5), .milliseconds(200))
        #expect(result == false, "finished unconfirmed at the limit: \(String(describing: result))")
    }

    @Test func aStalledProbeEndsWhenCancelled() async {
        let result = await finishes(within: .seconds(5), cancelAfter: .milliseconds(100), .seconds(3_600))
        #expect(result == false, "finished unconfirmed once cancelled: \(String(describing: result))")
    }
}
