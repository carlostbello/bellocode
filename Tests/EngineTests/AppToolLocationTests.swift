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
