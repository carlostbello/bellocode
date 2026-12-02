import BelloCore
import ContainerKit
import Foundation
import Synchronization
import OpenCodeKit
import Testing

@testable import Engine

/// Local MCP servers: the configuration scan's verdict per route, and the project setting.
@Suite("Project MCP servers")
struct ProjectMCPTests {
    let helper = "/App/Contents/Helpers/bellocode-exec"

    func server(_ command: [String], disabled: Bool = false) -> JSONValue {
        var object: [String: JSONValue] = ["type": .string("local"), "command": .array(command.map(JSONValue.string))]
        if disabled { object["disabled"] = .bool(true) }
        return .object(object)
    }

    func outcome(_ entries: [JSONValue]) -> IsolationReport.Outcome? {
        IsolationCheck.configurationChecks(entries, projects: [], helperPath: helper, guardInstalled: true)
            .first { $0.name == "Local MCP servers" }?.outcome
    }

    @Test func routedServersAreReportedAsRunningInTheContainer() {
        let routed = server(MCPRouting.routedCommand(helper: helper, project: "/p", argv: ["node", "m.js"]))
        let result = outcome([.object(["mcp": .object(["servers": .object(["echo": routed])])])])
        #expect(result == .container("routed into the project's container (bellocode-exec --stdio): echo"))
    }

    @Test func aLaterRefusalReplacesAFilesHostCommand() {
        // The file (lower priority) names npx; OPENCODE_CONFIG_CONTENT (higher) replaces the entry with the refusal.
        let file: JSONValue = .object(["info": .object(["mcp": .object(["servers": .object(["g": server(["npx", "g"])])])])])
        let content: JSONValue = .object(["info": .object(["mcp": .object(["servers": .object([
            "g": server(MCPRouting.refusedCommand(helper: helper, name: "g"))])])])])
        #expect(outcome([file, content])?.isProblem == false)
        #expect(outcome([file, content])?.detail.contains("refused (configured for all projects): g") == true)
        #expect(outcome([content, file])?.isProblem == true, "a host command with the higher priority is an escape")
        #expect(outcome([.object(["mcp": .object(["servers": .object(["x": server(["npx"], disabled: true)])])])]) == .off("none configured"))
    }

    @Test func serversAddedOutsideBelloCodeAreNotAccountedFor() {
        let listed = [MCPServerStatus(name: "echo", status: "connected"), MCPServerStatus(name: "stranger", status: "connected"),
                      MCPServerStatus(name: IsolationCheck.verifyMCPName, status: "failed")]
        let entries: [JSONValue] = [.object(["info": .object(["mcp": .object(["servers": .object(["remote": .object([:])])])])])]
        #expect(IsolationCheck.unaccountedMCP(listed: listed, entries: entries, registered: ["echo"]) == ["stranger"])
    }

    @Test func settingSplitsCommandLinesAndValidatesNames() throws {
        #expect(MCPServerSetting.split(commandLine: #"node "my tool.js" --flag='a b' x\ y"#) == ["node", "my tool.js", "--flag=a b", "x y"])
        let setting = MCPServerSetting(name: "echo", command: ["node", "my tool.js"])
        #expect(MCPServerSetting.split(commandLine: setting.commandLine) == setting.command)
        #expect(setting.validationErrors().isEmpty)
        #expect(!MCPServerSetting(name: "bad name", command: ["x"]).validationErrors().isEmpty)
        #expect(!MCPServerSetting(name: "e", command: []).validationErrors().isEmpty)
        #expect(!MCPServerSetting(name: "e", command: ["x"], environment: ["BUN_BE_BUN": "1"]).validationErrors().isEmpty)
        var settings = ProjectEnvironmentSettings(mcpServers: [setting, setting])
        #expect(settings.validationErrors().contains { $0.contains("Two MCP servers") })
        settings.mcpServers = [setting]
        let decoded = try JSONDecoder().decode(ProjectEnvironmentSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
        let old = try JSONDecoder().decode(ProjectEnvironmentSettings.self, from: Data(#"{"image":"x"}"#.utf8))
        #expect(old.mcpServers.isEmpty, "rows saved before MCP servers existed still load")
    }
}

/// opencode's MCP endpoints, scripted: servers per location, and DELETEs that fail (server kept) while `failing` > 0.
final class FakeMCPTransport: HTTPTransport {
    struct State {
        /// location → name → status.
        var locations: [String: [String: String]] = [:]
        /// location → name → the registered config's working directory.
        var cwds: [String: [String: String]] = [:]
        var failing = 0
        var deletes = 0
        /// Every location's servers merged (name → status).
        var servers: [String: String] { locations.values.reduce(into: [:]) { $0.merge($1) { first, _ in first } } }
    }

    let state = Mutex(State())
    /// Yields after every answered request, so a test waits on the transport's progress instead of polling.
    let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    init() {
        (changes, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Wakes a waiter on `changes` without a request (an observed model change, the watchdog).
    func poke() { changed.yield() }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        defer { changed.yield() }
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        let location = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?
            .first { $0.name == "location[directory]" }?.value ?? ""
        var status = 200
        var body = "{}"
        state.withLock { state in
            if method == "GET", path == "/api/mcp" {
                let servers = state.locations[location] ?? [:]
                let data = servers.sorted { $0.key < $1.key }.map { #"{"name":"\#($0.key)","status":{"status":"\#($0.value)"}}"# }
                body = #"{"location":{"directory":"\#(location)"},"data":[\#(data.joined(separator: ","))]}"#
            } else if path.hasPrefix("/api/experimental/mcp/") {
                let name = String(path.dropFirst("/api/experimental/mcp/".count))
                if method == "PUT" {
                    state.locations[location, default: [:]][name] = "connected"
                    let config = request.httpBody.flatMap { try? JSONValue.parse($0) }?["config"]
                    state.cwds[location, default: [:]][name] = config?["cwd"]?.stringValue ?? ""
                } else if method == "DELETE" {
                    state.deletes += 1
                    if state.failing > 0 {
                        state.failing -= 1
                        status = 500
                        body = #"{"message":"busy"}"#
                    } else {
                        state.locations[location]?[name] = nil
                        state.cwds[location]?[name] = nil
                    }
                }
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

/// A project service with a fake runtime and the scripted MCP endpoints, and a barrier wait on the transport's progress.
@MainActor
struct MCPServiceFixture {
    let base: String
    let project: String
    let service: EnvironmentService
    let transport = FakeMCPTransport()
    let deadline: ContinuousClock.Instant
    private let watchdog: Task<Void, Never>

    init() async throws {
        deadline = ContinuousClock.now + .seconds(45)
        base = NSTemporaryDirectory() + "bc-mcp-\(UUID().uuidString.prefix(8))"
        project = base + "/project"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let runtime = FakeWorkspaceRuntime()
        runtime.state.withLock { $0.images = ["own:1"] }
        let configuration = ContainerConfiguration(
            helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
            execConfigURL: URL(filePath: base + "/exec.json"), opencodeDataDirectory: nil, runtime: runtime, registryVault: InMemorySecretVault())
        service = EnvironmentService(configuration: configuration, store: try ProjectionStore(location: .inMemory))
        let base = self.base
        service.worktreeParent = { directory in base + "/worktrees/" + (directory as NSString).lastPathComponent }
        let connection = ServerConnection(baseURL: URL(string: "http://127.0.0.1:4096")!, credentials: ServerCredentials(password: "p"))
        let transport = self.transport
        service.isolationContext = IsolationCheck.Context(client: { OpenCodeClient(connection: connection, transport: transport) },
                                                          helperPath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec", terminalEnvironment: [:])
        service.mcpRemovalRetryDelay = { _ in .milliseconds(50) }
        // A watchdog well inside the suite's limit turns a hang into a failure.
        let deadline = self.deadline
        watchdog = Task { [transport] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            transport.poke()
        }
        await service.start()
    }

    func stop() {
        watchdog.cancel()
        service.stop()
        try? FileManager.default.removeItem(atPath: base)
    }

    /// Barrier wait (no wall-clock polling): the condition is re-checked whenever the transport answers a request or a
    /// model property it read changes.
    func waitFor(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        var wakeups = transport.changes.makeAsyncIterator()
        while true {
            if withObservationTracking({ condition() }, onChange: { [transport] in transport.poke() }) { return true }
            if ContinuousClock.now >= deadline { return false }
            _ = await wakeups.next(isolation: #isolation)
        }
    }

    /// Saves one enabled project server and waits until it is connected at the project folder.
    func startServer(named name: String = "tools") async throws -> ProjectEnvironmentSettings {
        var settings = ProjectEnvironmentSettings(image: "own:1", executionMode: .projectContainer)
        settings.mcpServers = [MCPServerSetting(name: name, command: ["node", "mcp.js"])]
        await service.update(project, settings: settings)
        // activate() is a no-op until the runtime is known to be ready (detected in the background after start).
        #expect(await waitFor { service.runtime?.isReady == true }, "\(String(describing: service.runtime))")
        service.activate(project)
        let project = self.project
        #expect(await waitFor { transport.state.withLock { $0.locations[project]?[name] } == "connected" })
        return settings
    }
}

/// W6 (F01's second half): opencode attaches a runtime MCP server to one location, so a project's servers are
/// registered at the worktree locations its threads run in too (the app tools' ranking and limit), run there in the
/// project's container, and removed from a location the app stops serving.
@MainActor
@Suite("Project MCP servers in worktrees", .timeLimit(.minutes(1)))
struct ProjectMCPWorktreeTests {
    @Test func projectServersFollowTheProjectsThreadLocations() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let transport = fixture.transport
        _ = try await fixture.startServer()
        let worktree = fixture.base + "/worktrees/project/feature"
        let elsewhere = fixture.base + "/unrelated"
        await service.setThreadLocations([worktree, fixture.project, elsewhere])
        #expect(await fixture.waitFor { transport.state.withLock { $0.locations[worktree]?["tools"] } == "connected" },
                "the worktree location has the project's server")
        let cwd = transport.state.withLock { $0.cwds[worktree]?["tools"] }
        #expect(cwd == worktree, "it runs in the worktree folder")
        #expect(transport.state.withLock { $0.locations[elsewhere] } == nil, "a folder of no project gets nothing")
        #expect(service.registeredMCPNames(worktree) == ["tools"])

        // The location is no longer served (the thread was archived, or more active locations took its place).
        await service.setThreadLocations([fixture.project])
        #expect(await fixture.waitFor { transport.state.withLock { $0.locations[worktree]?["tools"] } == nil }, "removed there")
        #expect(transport.state.withLock { $0.locations[fixture.project]?["tools"] } == "connected", "kept at the project folder")
        #expect(service.environment(for: fixture.project).mcpPendingRemoval.isEmpty)
    }
}

/// V09: two projects with the same custom worktree parent. Each worktree location gets the servers of the project whose
/// repository it is a checkout of, whatever the folder names or path lengths.
@MainActor
@Suite("Project MCP servers with a shared worktree parent", .timeLimit(.minutes(1)))
struct ProjectMCPSharedParentTests {
    @Test func aSharedWorktreeParentRoutesEachWorktreeToItsOwnRepository() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let transport = fixture.transport
        let shared = fixture.base + "/shared"
        service.worktreeParent = { _ in shared }
        // The fixture's project (longer folder name) and a second project, both real repositories.
        let other = fixture.base + "/web"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        func git(_ arguments: String..., in directory: String) async throws {
            _ = try await TempRepo.testRunner.run(arguments, in: directory)
        }
        for repository in [fixture.project, other] {
            try Data("x\n".utf8).write(to: URL(filePath: repository + "/README.md"))
            try await git("init", "-q", "-b", "main", in: repository)
            try await git("add", "-A", in: repository)
            try await git("commit", "-q", "-m", "initial", in: repository)
        }
        let projectWorktree = shared + "/feature-a", otherWorktree = shared + "/feature-b"
        try await git("worktree", "add", "-q", "-b", "a", projectWorktree, in: fixture.project)
        try await git("worktree", "add", "-q", "-b", "b", otherWorktree, in: other)
        _ = service.environment(for: other)
        _ = try await fixture.startServer()

        await service.setThreadLocations([fixture.project, other, projectWorktree, otherWorktree + "/src"])
        #expect(service.threadLocationOwners[projectWorktree] == fixture.project)
        #expect(service.threadLocationOwners[otherWorktree + "/src"] == other,
                "the other project's worktree is not given to the project with the longer folder")
        #expect(await fixture.waitFor { transport.state.withLock { $0.locations[projectWorktree]?["tools"] } == "connected" })
        #expect(transport.state.withLock { $0.locations[otherWorktree + "/src"]?["tools"] } == nil,
                "the project's servers are not registered in the other project's worktree")
        #expect(service.mcpLocations(service.environment(for: other)) == [other, otherWorktree + "/src"])
    }
}

/// R30: turning a server off keeps it "removing" until opencode confirms it is gone; failed removals are retried.
@MainActor
@Suite("Project MCP server removal", .timeLimit(.minutes(1)))
struct ProjectMCPRemovalTests {
    @Test func aRefusedRemovalStaysPendingAndIsRetriedUntilOpencodeConfirms() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let transport = fixture.transport
        let project = fixture.project
        var settings = try await fixture.startServer()
        let model = service.environment(for: project)

        // opencode refuses the first two removals: the server stays listed, BelloCode keeps it pending and retries.
        transport.state.withLock { $0.failing = 2 }
        settings.mcpServers[0].enabled = false
        await service.update(project, settings: settings)
        #expect(await fixture.waitFor { model.mcpPendingRemoval.contains("tools") }, "shown as removing while opencode still lists it")
        #expect(await fixture.waitFor { transport.state.withLock { $0.servers["tools"] } == nil }, "retried until removed")
        #expect(await fixture.waitFor { model.mcpPendingRemoval.isEmpty }, "cleared only once opencode confirms")
        #expect(transport.state.withLock { $0.deletes } >= 3)
        #expect(!service.registeredMCPNames(project).contains("tools"))
    }
}
