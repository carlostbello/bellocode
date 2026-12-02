import BelloCore
import ContainerKit
import Foundation
import OpenCodeKit
import Synchronization
import Testing

@testable import Engine

/// A runtime without Rancher Desktop: records what EnvironmentService asks of it.
final class FakeWorkspaceRuntime: WorkspaceRuntime {
    struct Exec: Sendable {
        var argv: [String]
        var workingDir: String?
        var environment: [String: String]
    }

    struct State: Sendable {
        var runtime: RuntimeState = .ready(.init(socketPath: "/tmp/fake.sock", engineVersion: "27.0", apiVersion: "1.47", arch: "aarch64"))
        var images: Set<String> = []
        var running: [String: String] = [:]  // container name -> config hash
        var ensureCount = 0
        var execs: [Exec] = []
        var output = Data("ok\n".utf8)
        var removed: [String] = []
        /// Volumes per project key (created with the container) and every volume deleted (U1: only the explicit purge).
        var volumes: [String: [String]] = [:]
        var purgedVolumes: [String] = []
        /// Every spec a container was ensured from (what Docker would be asked to create).
        var specs: [WorkspaceSpec] = []
        /// Every image pulled.
        var pulled: [String] = []
        /// What `runningExecs` answers (nil: unknown) and how often it was asked; whether a stop fails; stops asked.
        var runningExecs: Int? = 0
        var execChecks = 0
        var stopFails = false
        var stopAttempts = 0
    }

    let state = Mutex(State())
    var socketPath: String { "/tmp/fake.sock" }

    func detect() async -> RuntimeState { state.withLock { $0.runtime } }
    func image(_ reference: String) async throws -> ImageSummary? {
        guard state.withLock({ $0.images.contains(reference) }) else { return nil }
        return try JSONDecoder().decode(ImageSummary.self, from: Data(#"{"Id":"sha256:abc"}"#.utf8))
    }
    func pull(_ reference: String, auth: RegistryAuth?, progress: @escaping @Sendable (ProgressMessage) -> Void) async throws {
        state.withLock { s in
            s.images.insert(reference)
            s.pulled.append(reference)
        }
    }
    func status(_ spec: WorkspaceSpec) async throws -> WorkspaceStatus {
        state.withLock { s in
            guard let hash = s.running[spec.containerName] else { return WorkspaceStatus(phase: .absent) }
            return hash == spec.configHash(imageID: "sha256:abc")
                ? WorkspaceStatus(phase: .running, containerID: spec.containerName, imageID: "sha256:abc")
                : WorkspaceStatus(phase: .outdated, containerID: spec.containerName, outdatedReason: "settings changed")
        }
    }
    func ensureRunning(_ spec: WorkspaceSpec) async throws -> String {
        state.withLock { s in
            s.ensureCount += 1
            s.specs.append(spec)
            s.running[spec.containerName] = spec.configHash(imageID: "sha256:abc")
            if s.volumes[spec.projectKey] == nil { s.volumes[spec.projectKey] = [spec.volumeName("home")] }
        }
        return spec.containerName
    }
    func stop(container: String) async throws {
        let fails = state.withLock { s in
            s.stopAttempts += 1
            return s.stopFails
        }
        if fails { throw ContainerError.http(status: 500, message: "daemon busy") }
        _ = state.withLock { $0.running.removeValue(forKey: container) }
    }
    func start(container: String) async throws {}
    func restart(container: String) async throws {}
    func remove(projectKey: String) async throws {
        state.withLock { s in
            s.removed.append(projectKey)
            s.running = s.running.filter { !$0.key.hasSuffix(projectKey) }
        }
    }
    func storage(projectKey: String) async throws -> WorkspaceStorage {
        state.withLock { s in
            WorkspaceStorage(projectKey: projectKey, containers: s.running.keys.filter { $0.hasSuffix(projectKey) }.sorted(),
                             volumes: s.volumes[projectKey] ?? [])
        }
    }
    func purge(_ storage: WorkspaceStorage) async throws {
        try await remove(projectKey: storage.projectKey)
        state.withLock { s in
            let current = s.volumes[storage.projectKey] ?? []
            let deleted = storage.volumes.filter(current.contains)
            s.purgedVolumes += deleted
            s.volumes[storage.projectKey] = current.filter { !deleted.contains($0) }
        }
    }
    func removeContainer(_ id: String) async throws {}
    func managedContainers() async throws -> [ContainerSummary] { [] }
    func runningExecs(container: String) async -> Int? {
        state.withLock { s in
            s.execChecks += 1
            return s.runningExecs
        }
    }
    func listeningPorts(container: String) async throws -> [ListeningPort] { [] }
    func reap(container: String) async throws -> Int { 0 }
    func inventory(container: String) async throws -> ContainerProbes.ToolInventory {
        .init(os: "Debian", arch: "aarch64", tools: ["bash", "git"])
    }
    func touch(container: String, paths: [String]) async throws {}
    func run(container: String, argv: [String], workingDir: String?, environment: [String: String],
             timeout: Duration) async throws -> ExecResult {
        state.withLock { s in
            s.execs.append(Exec(argv: argv, workingDir: workingDir, environment: environment))
            return ExecResult(exitCode: 0, stdout: s.output, stderr: Data())
        }
    }
    struct SecretCall: Sendable {
        var command: String
        var name: String
        var secret: Data
        var policy: SecretCommandPolicy
    }
    let secretCalls = Mutex<[SecretCall]>([])
    func runSecretCommand(
        _ spec: WorkspaceSpec, shell: String, command: String, workingDir: String, name: String, secret: Data, policy: SecretCommandPolicy,
        timeout: Duration
    ) async throws -> WorkspaceManager.SecretCommandResult {
        secretCalls.withLock { $0.append(SecretCall(command: command, name: name, secret: secret, policy: policy)) }
        var output = BoundedOutput(limit: 1 << 20)
        output.append(state.withLock { $0.output }, toStderr: false)
        return WorkspaceManager.SecretCommandResult(exitCode: 0, output: output)
    }
    func logs(container: String, tail: Int) async throws -> Data { Data() }
    func events() -> AsyncStream<EngineMonitorEvent> { AsyncStream { _ in } }
    func makeForwarder(container: String, port: ListeningPort, hostPort: Int) throws -> PortForwarder {
        throw ContainerError.notFound("no forwarding in the fake")
    }

    // Compose-stack MCP servers (GlobalMCPTests): `docker compose` is scripted (`config` answers `composeConfig`, `ps`
    // reports nothing running, the rest succeeds); the forwarder listens for real on loopback, and its relay fails (no
    // daemon), which closes the connection after `prepare` ran.
    let composeCalls = Mutex<[(command: [String], files: [URL])]>([])
    let composeConfig = Mutex(Data("{}".utf8))
    func compose(executable: URL, configDirectory: URL, project: String, files: [URL], workingDirectory: URL?, command: [String],
                 timeout: Duration) async throws -> ComposeCLI.Result {
        composeCalls.withLock { $0.append((command, files)) }
        if command.first == "config" { return ComposeCLI.Result(status: 0, stdout: composeConfig.withLock { $0 }, stderr: Data()) }
        return ComposeCLI.Result(status: 0, stdout: Data(), stderr: Data())
    }
    var composeCommands: [String] { composeCalls.withLock { $0.map { $0.command.first ?? "" } } }
    /// Containers the fake daemon lists for a compose project (R07).
    let projectContainers = Mutex<[ContainerSummary]>([])
    func composeProjectContainers(_ project: String) async throws -> [ContainerSummary] { projectContainers.withLock { $0 } }
    func makeStackForwarder(container: String, port: Int, hostPort: Int, prepare: @escaping @Sendable () async -> Bool) throws -> PortForwarder {
        try PortForwarder(client: EngineClient(socketPath: "/nonexistent-bellocode-test.sock"), container: container, containerPort: port,
                          hostPort: hostPort, workspace: false, prepare: prepare)
    }
}

@MainActor
@Suite("Container environments", .timeLimit(.minutes(1)))
struct ContainerEnvironmentTests {
    let root: URL
    let project: String
    let runtime = FakeWorkspaceRuntime()

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "bellocode-env-\(UUID().uuidString)", directoryHint: .isDirectory)
        project = root.appending(path: "project").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    }

    func makeService(enabled: Bool = true) async throws -> EnvironmentService {
        let configuration = enabled
            ? ContainerConfiguration(
                helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
                execConfigURL: root.appending(path: "exec.json"), opencodeDataDirectory: nil, runtime: runtime,
                registryVault: InMemorySecretVault()).projectContainerDefault()
            : nil
        let service = EnvironmentService(configuration: configuration, store: try ProjectionStore(location: .inMemory))
        service.worktreeParent = { [root] directory in root.appending(path: "worktrees/\((directory as NSString).lastPathComponent)").path }
        await service.start()
        return service
    }

    func config() throws -> ExecHelperConfig {
        try JSONDecoder().decode(ExecHelperConfig.self, from: Data(contentsOf: root.appending(path: "exec.json")))
    }

    func waitFor(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func offWithoutConfigurationAndNeverTouchesARuntime() async throws {
        let service = try await makeService(enabled: false)
        #expect(!service.isEnabled)
        await service.writeConfigNow()
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "exec.json").path))
        await #expect(throws: (any Error).self) { _ = try await service.readyContainer(project) }
        service.stop()
    }

    @Test func noImageIsBlockedWithChooseAnImageAndNoPublicDefault() async throws {
        let service = try await makeService()
        defer { service.stop() }
        let model = service.environment(for: project)
        #expect(await waitFor { model.phase == .noImage })
        await service.writeConfigNow()
        let workspace = try #require(try config().workspace(for: project))
        #expect(workspace.blocked?.fix == EnvironmentFix.chooseImage.title)
        #expect(model.notice?.fix == .chooseImage)
        #expect(runtime.state.withLock { $0.ensureCount } == 0)
    }

    @Test func runtimeDownBlocksEveryCommandWithStartRancher() async throws {
        runtime.state.withLock { $0.runtime = .notRunning(socketPath: "/tmp/fake.sock") }
        let service = try await makeService()
        defer { service.stop() }
        #expect(await waitFor { service.runtime != nil })
        await service.writeConfigNow()
        let blocked = try #require(try config().runtimeBlocked)
        #expect(blocked.fix == EnvironmentFix.startRancher.title)
        await #expect(throws: (any Error).self) { _ = try await service.readyContainer(project) }
    }

    /// N21: with pull policy "always", starting an idle (stopped) container again pulls its image first, so a moved
    /// tag is followed; the phase is read before activation changes it.
    @Test func pullPolicyAlwaysPullsWhenAnIdleContainerStartsAgain() async throws {
        runtime.state.withLock { $0.images = ["img:1"] }
        var configuration = ContainerConfiguration(
            helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
            execConfigURL: root.appending(path: "exec.json"), opencodeDataDirectory: nil, runtime: runtime,
            registryVault: InMemorySecretVault()).projectContainerDefault()
        configuration.managedPolicy = { .init(policy: ImagePolicy(pullPolicy: .always), source: "test") }
        let service = EnvironmentService(configuration: configuration, store: try ProjectionStore(location: .inMemory))
        service.worktreeParent = { [root] directory in root.appending(path: "worktrees/\((directory as NSString).lastPathComponent)").path }
        await service.start()
        defer { service.stop() }
        #expect(await waitFor { service.runtime?.isReady == true })
        var settings = ProjectEnvironmentSettings()
        settings.image = "img:1"
        await service.update(project, settings: settings)
        let model = service.environment(for: project)
        #expect(await waitFor { model.phase == .idle })
        service.activate(project)
        #expect(await waitFor { model.phase == .ready && model.record.containerID != nil })
        // Stopped when idle; the next activation starts the same container again.
        runtime.state.withLock { $0.pulled.removeAll() }
        model.phase = .idle
        service.activate(project)
        #expect(await waitFor { model.phase == .ready })
        #expect(runtime.state.withLock { $0.pulled }.contains("img:1"), "the moved tag is pulled before starting again")
    }

    /// A12: an idle container is stopped only when nothing is known to run in it and the stop succeeded. An unknown
    /// exec count, or a failed stop, keeps it running and ready.
    @Test func unknownActivityOrAFailedStopNeverIdlesTheContainer() async throws {
        runtime.state.withLock { s in
            s.images = ["img:1"]
            s.runningExecs = nil
        }
        var configuration = ContainerConfiguration(
            helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
            execConfigURL: root.appending(path: "exec.json"), opencodeDataDirectory: nil, runtime: runtime,
            registryVault: InMemorySecretVault()).projectContainerDefault()
        configuration.idleCheckInterval = .milliseconds(10)
        let service = EnvironmentService(configuration: configuration, store: try ProjectionStore(location: .inMemory))
        service.worktreeParent = { [root] directory in root.appending(path: "worktrees/\((directory as NSString).lastPathComponent)").path }
        await service.start()
        defer { service.stop() }
        #expect(await waitFor { service.runtime?.isReady == true })
        var settings = ProjectEnvironmentSettings()
        settings.image = "img:1"
        settings.idleStopMinutes = 1
        await service.update(project, settings: settings)
        let model = service.environment(for: project)
        service.activate(project)
        #expect(await waitFor { model.phase == .ready && model.record.containerID != nil })

        // Unknown: several idle checks, never a stop.
        func checksPass(_ count: Int) async -> Bool {
            let start = runtime.state.withLock { $0.execChecks }
            model.lastActivity = .distantPast
            return await waitFor {
                model.lastActivity = .distantPast
                return runtime.state.withLock { $0.execChecks } >= start + count
            }
        }
        #expect(await checksPass(3))
        #expect(runtime.state.withLock { $0.stopAttempts } == 0)
        #expect(model.phase == .ready)

        // Known idle, but the stop fails: still running, still ready.
        runtime.state.withLock { s in
            s.runningExecs = 0
            s.stopFails = true
        }
        #expect(await checksPass(3))
        #expect(runtime.state.withLock { $0.stopAttempts } >= 1)
        #expect(model.phase == .ready, "a failed stop is not an idle container")

        // Known idle and the stop succeeds: idle.
        // A check still in flight from the failed-stop phase may stamp activity after this point, so keep it in the past.
        runtime.state.withLock { $0.stopFails = false }
        #expect(await waitFor {
            model.lastActivity = .distantPast
            return model.phase == .idle
        })
    }

    /// N30: computing the container setting (main actor, every configuration write) creates nothing; the worktree
    /// folders it mounts are made off the main actor before the configuration is written and before a container starts.
    @Test func workspaceFoldersAreMadeOffTheSettingComputation() async throws {
        runtime.state.withLock { $0.images = ["img:1"] }
        let service = try await makeService()
        defer { service.stop() }
        #expect(await waitFor { service.runtime?.isReady == true })
        var settings = ProjectEnvironmentSettings()
        settings.image = "img:1"
        await service.update(project, settings: settings)
        let model = service.environment(for: project)
        #expect(await waitFor { model.phase == .idle })
        let worktrees = root.appending(path: "worktrees/project").path
        try? FileManager.default.removeItem(atPath: worktrees)
        let spec = try #require(service.workspaceSpec(model))
        #expect(spec.extraMounts.contains(worktrees))
        #expect(!FileManager.default.fileExists(atPath: worktrees), "computing the setting wrote nothing")
        service.scheduleConfigWrite()
        await service.writeConfigNow()
        #expect(await waitFor { FileManager.default.fileExists(atPath: worktrees) }, "made with the configuration write")
        // Stopping forwards leaves no placeholder tasks behind.
        service.stopForward(project, port: 3000)
        #expect(service.tasks.take("forward-\(model.projectKey)-3000") == nil)
    }

    @Test func imageSettingRunsAndASettingChangeRecreates() async throws {
        runtime.state.withLock { $0.images = ["img:1", "img:2"] }
        let service = try await makeService()
        defer { service.stop() }
        #expect(await waitFor { service.runtime?.isReady == true })
        var settings = ProjectEnvironmentSettings()
        settings.image = "img:1"
        await service.update(project, settings: settings)
        let model = service.environment(for: project)
        #expect(await waitFor { model.phase == .idle })
        service.activate(project)
        #expect(await waitFor { model.phase == .ready })
        let first = runtime.state.withLock { $0.ensureCount }
        #expect(first >= 1)
        settings.image = "img:2"
        await service.update(project, settings: settings)
        #expect(await waitFor { runtime.state.withLock { $0.ensureCount } > first })
        // The helper's configuration names the container and mounts the project at the same path.
        await service.writeConfigNow()
        let workspace = try #require(try config().workspace(for: project + "/src"))
        #expect(workspace.roots.first == project)
        #expect(workspace.blocked == nil)
    }

    @Test func secretGoesOnlyToOneOneShotCommandAndIsRedacted() async throws {
        runtime.state.withLock { $0.images = ["img:1"]; $0.output = Data("token=s3cr3t-value\n".utf8) }
        let service = try await makeService()
        defer { service.stop() }
        #expect(await waitFor { service.runtime?.isReady == true })
        var settings = ProjectEnvironmentSettings()
        settings.image = "img:1"
        await service.update(project, settings: settings)
        let result = try await service.runWithSecret(directory: project, command: "deploy", name: "API_TOKEN", secret: SecretValue("s3cr3t-value"))
        #expect(!result.output.contains("s3cr3t-value"))
        #expect(result.output.contains("<secret>"))
        _ = try await service.runSetup("make setup", in: project, projectDirectory: project)
        let execs = runtime.state.withLock { $0.execs }
        #expect(execs.allSatisfy { !$0.environment.values.contains("s3cr3t-value") }, "never in a shared-container exec")
        let calls = runtime.secretCalls.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls.first.map { String(decoding: $0.secret, as: UTF8.self) } == "s3cr3t-value")
        #expect(calls.first?.policy == SecretCommandPolicy(), "no network, read-only project by default")
        // Never in the container's configuration or the helper's file.
        await service.writeConfigNow()
        let file = try String(contentsOf: root.appending(path: "exec.json"), encoding: .utf8)
        #expect(!file.contains("s3cr3t-value"))
    }

    @Test func setupScriptsRunInTheContainerInTheWorktree() async throws {
        runtime.state.withLock { $0.images = ["img:1"] }
        let service = try await makeService()
        defer { service.stop() }
        #expect(await waitFor { service.runtime?.isReady == true })
        var settings = ProjectEnvironmentSettings()
        settings.image = "img:1"
        await service.update(project, settings: settings)
        let worktree = root.appending(path: "worktrees/project/feature").path
        _ = try await service.runSetup("npm ci", in: worktree, projectDirectory: project)
        let exec = try #require(runtime.state.withLock { $0.execs.last })
        #expect(exec.workingDir == worktree)
        #expect(exec.argv.last == "npm ci")
        // A folder outside every mounted root is refused, never run on the host.
        await #expect(throws: (any Error).self) { _ = try await service.runSetup("x", in: "/opt/elsewhere", projectDirectory: project) }
    }
}

@MainActor
@Suite("Container secret references")
struct ContainerSecretReferenceTests {
    @Test func oneUseOneThreadAndExpiry() throws {
        let references = ContainerSecretReferences()
        let now = Date()
        let reference = references.issue(account: "a", label: "Token", for: SessionID("s1"), now: now)
        #expect(ContainerSecretReferences.isContainerReference(reference))
        #expect(throws: ExtrasError.self) { try references.redeem(reference, by: SessionID("s2"), now: now) }
        #expect(try references.redeem(reference, by: SessionID("s1"), now: now).account == "a")
        #expect(throws: ExtrasError.self) { try references.redeem(reference, by: SessionID("s1"), now: now) }
        let late = references.issue(account: "b", label: "B", for: SessionID("s1"), now: now)
        #expect(throws: ExtrasError.self) { try references.redeem(late, by: SessionID("s1"), now: now.addingTimeInterval(3_601)) }
    }

    @Test func variableNamesExcludeReservedAndRuntimeSwitches() throws {
        #expect(try SecretVariableName.validate("NPM_TOKEN") == "NPM_TOKEN")
        for bad in ["", "PATH", "BUN_BE_BUN", "BELLOCODE_X", "1A", "A-B", "A B"] {
            #expect(throws: ExtrasError.self) { try SecretVariableName.validate(bad) }
        }
    }
}

@Suite("Container interception configuration", .timeLimit(.minutes(3)))
struct ContainerInterceptionTests {
    let execution = ContainerExecution(
        helperURL: URL(filePath: "/App/Contents/Helpers/bellocode-exec"), execConfigURL: URL(filePath: "/data/bellocode-exec.json"))

    @Test func serverEnvironmentRoutesTheShellAndNeverSetsTheJavaScriptRuntimeSwitch() {
        var configuration = ServerConfiguration(executableURL: URL(filePath: "/App/opencode"), dataRoot: URL(filePath: "/data"))
        configuration.containerExecution = execution
        configuration.extraEnvironment = ["BUN_BE_BUN": "1", "BUN_OPTIONS": "x"]
        let environment = configuration.environment(credentials: ServerCredentials(password: "p"))
        #expect(environment["SHELL"] == "/App/Contents/Helpers/bellocode-exec")
        #expect(environment["OPENCODE_DISABLE_PROJECT_CONFIG"] == "1")
        #expect(environment["GIT_CONFIG_KEY_0"] == "core.hooksPath")
        #expect(environment.keys.allSatisfy { !$0.hasPrefix("BUN_") })
        let content = environment["OPENCODE_CONFIG_CONTENT"] ?? ""
        #expect(content.contains("bellocode-exec"))
        #expect(content.contains(#""formatter":false"#) || content.contains(#""formatter" : false"#))
    }

    @Test func hostGitNeverRunsHooks() throws {
        let runner = GitRunner()
        let invocation = try #require(runner.invocation(["status"], in: NSTemporaryDirectory(), writableRoots: [], trusted: .init()))
        #expect(invocation.executable == HostGit.sandboxExecutable)
        let environment = invocation.environment
        let pairs = (0..<(Int(environment["GIT_CONFIG_COUNT"] ?? "0") ?? 0)).map { (environment["GIT_CONFIG_KEY_\($0)"], environment["GIT_CONFIG_VALUE_\($0)"]) }
        #expect(pairs.contains { $0.0 == "core.hooksPath" && $0.1 == "/dev/null" })
    }

    @Test func configurationScanFlagsEveryHostPath() {
        let entries: [JSONValue] = [
            .object(["shell": .string("/bin/zsh"), "formatter": .bool(true),
                     "mcp": .object(["servers": .object(["db": .object(["type": .string("local")])])])]),
        ]
        let checks = IsolationCheck.configurationChecks(entries, projects: [], helperPath: "/App/Contents/Helpers/bellocode-exec", guardInstalled: false)
        let byName = Dictionary(uniqueKeysWithValues: checks.map { ($0.name, $0.outcome) })
        #expect(byName["Configured shell"]?.isProblem == true)
        #expect(byName["Formatters"]?.isProblem == true)
        #expect(byName["Local MCP servers"]?.isProblem == true)
        #expect(byName["Plugin guard"]?.isProblem == true)
        let clean = IsolationCheck.configurationChecks(
            [.object(["shell": .string("/App/Contents/Helpers/bellocode-exec"), "formatter": .bool(false), "lsp": .bool(false)])],
            projects: [], helperPath: "/App/Contents/Helpers/bellocode-exec", guardInstalled: true)
        #expect(clean.allSatisfy { !$0.outcome.isProblem })
    }

    @Test func terminalsOpenTheHelperWithoutTheMacEnvironment() {
        let launch = TerminalLaunch.container(
            helper: URL(filePath: "/App/Contents/Helpers/bellocode-exec"), execConfig: URL(filePath: "/data/x.json"),
            processEnvironment: ["SSH_AUTH_SOCK": "/tmp/agent", "PATH": "/opt/homebrew/bin:/usr/bin", "LANG": "en_US.UTF-8"])
        #expect(launch.isContainer)
        #expect(launch.args.isEmpty)
        #expect(launch.environment["SSH_AUTH_SOCK"] == nil)
        #expect(launch.environment["PATH"] == "/usr/bin:/bin")
        #expect(launch.environment["BELLOCODE_EXEC_CONFIG"] == "/data/x.json")
    }
}

/// M5 (docs/reviews/M3-M6-review.md): same-named projects never share a worktree folder or a mount.
@MainActor
@Suite("Worktree folders per project", .timeLimit(.minutes(1)))
struct WorktreeFolderIsolationTests {
    @Test func sameNamedProjectsGetDifferentFoldersAndMountOnlyTheirOwnLegacyWorktrees() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bellocode-m5-\(UUID().uuidString)", directoryHint: .isDirectory).path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home"
        let a = try await TempRepo.make("service")
        let b = try await TempRepo.make("service")
        defer { a.remove(); b.remove() }
        let parentA = WorkspacePreferences.defaultParent(projectDirectory: a.path, home: home)
        let parentB = WorkspacePreferences.defaultParent(projectDirectory: b.path, home: home)
        #expect(parentA != parentB)
        #expect((parentA as NSString).lastPathComponent.hasPrefix("service-"))
        #expect(WorkspacePreferences.defaultParent(projectDirectory: a.path, home: home) == parentA, "stable")

        // Both projects made worktrees in the old shared folder.
        let legacy = WorkspacePreferences.legacyParent(projectDirectory: a.path, home: home)
        #expect(legacy == WorkspacePreferences.legacyParent(projectDirectory: b.path, home: home))
        try FileManager.default.createDirectory(atPath: legacy, withIntermediateDirectories: true)
        try await a.git("worktree", "add", "-q", "-b", "wa", legacy + "/wa")
        try await b.git("worktree", "add", "-q", "-b", "wb", legacy + "/wb")
        // A forged link: B's container points a folder's .git at A's repository; A's own record does not point back.
        try FileManager.default.createDirectory(atPath: legacy + "/forged", withIntermediateDirectories: true)
        try Data("gitdir: \(a.path)/.git/worktrees/wa\n".utf8).write(to: URL(filePath: legacy + "/forged/.git"))
        let ownA = WorkspacePreferences.ownWorktrees(in: legacy, projectDirectory: a.path)
        let ownB = WorkspacePreferences.ownWorktrees(in: legacy, projectDirectory: b.path)
        #expect(ownA.map { ($0 as NSString).lastPathComponent } == ["wa"])
        #expect(ownB.map { ($0 as NSString).lastPathComponent } == ["wb"])
    }

    @Test func aContainerMountsItsOwnFolderNeverTheSharedOne() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bellocode-m5s-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectA = root.appending(path: "team-a/service").path
        let projectB = root.appending(path: "team-b/service").path
        for project in [projectA, projectB] { try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true) }
        let service = EnvironmentService(
            configuration: ContainerConfiguration(
                helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"), execConfigURL: root.appending(path: "exec.json"),
                opencodeDataDirectory: nil, runtime: FakeWorkspaceRuntime(), registryVault: InMemorySecretVault()).projectContainerDefault(),
            store: try ProjectionStore(location: .inMemory))
        let home = root.appending(path: "home").path
        service.worktreeParent = { WorkspacePreferences.defaultParent(projectDirectory: $0, home: home) }
        let rootsA = service.workspaceRoots(service.environment(for: projectA), create: false)
        let rootsB = service.workspaceRoots(service.environment(for: projectB), create: false)
        #expect(Set(rootsA).isDisjoint(with: rootsB))
        #expect(!rootsA.contains { $0.hasSuffix("/worktrees/service") })
    }
}

extension ContainerConfiguration {
    /// Tests written for project containers (the behaviour before execution modes) run with that as the default,
    /// as an administrator would set it.
    func projectContainerDefault() -> ContainerConfiguration {
        var copy = self
        copy.managedExecution = { ManagedExecutionPolicy.Managed(defaultMode: .projectContainer, source: "test") }
        return copy
    }
}
