import BelloCore
import ContainerKit
import Foundation
import Observation
import OpenCodeKit
import os

/// Where containerised execution plugs into the app (docs/features/containers.md). Set by the app for the bundled
/// server; nil in mock mode and most tests (the service then reports itself off and never touches a runtime).
public struct ContainerConfiguration: Sendable {
    /// `Contents/Helpers/bellocode-exec`.
    public var helperURL: URL
    /// Where the helper's configuration is written (`BELLOCODE_EXEC_CONFIG`).
    public var execConfigURL: URL
    /// The supervised server's `XDG_DATA_HOME` (opencode keeps its worktrees in `<this>/opencode/worktree/<id6>`).
    public var opencodeDataDirectory: URL?
    /// The runtime; `LiveWorkspaceRuntime` in the app.
    public var runtime: any WorkspaceRuntime
    /// Registry passwords (Keychain service `app.bellocode.registry`, account = registry host).
    public var registryVault: any SecretVault
    /// How often the runtime is checked while it is not ready / while it is.
    public var pollWhileDown: Duration = .seconds(4)
    public var pollWhileUp: Duration = .seconds(30)
    /// How often idle containers are looked for.
    public var idleCheckInterval: Duration = .seconds(60)
    /// The `git` shim first on the server's PATH (opencode's host git, confined by `HostGit`); probed by the self-check.
    public var gitShim: URL?
    /// The administrator's image policy (managed preferences), read at start and when Settings asks.
    public var managedPolicy: @Sendable () -> ManagedImagePolicy.Managed? = { ManagedImagePolicy.read() }
    /// The administrator's code roots and execution modes (managed preferences).
    public var managedExecution: @Sendable () -> ManagedExecutionPolicy.Managed? = { ManagedExecutionPolicy.read() }
    /// Run BelloCode's filtered Docker endpoint (the app; tests that exercise it).
    public var dockerEndpoint = false
    /// Secret header and variable values of global MCP servers (Keychain service `app.bellocode.mcp`).
    public var mcpVault: any SecretVault = KeychainSecretVault(service: GlobalMCPSecrets.service)
    /// Where the helper keeps each image server's bounded error log (`<id>.log`).
    public var mcpLogDirectory: URL?
    /// The supervised server's isolated `XDG_CONFIG_HOME` (servers configured for all projects there are routed or refused).
    public var opencodeConfigDirectory: URL?
    /// The administrator's network settings (managed preferences) and the Mac's proxy settings.
    public var managedNetwork: @Sendable () -> ManagedNetworkPolicy.Managed? = { ManagedNetworkPolicy.read() }
    public var systemProxy: @Sendable () -> SystemProxySettings = { SystemProxySettings.current() }
    /// The certificates the Keychain trusts (enterprise roots are picked from these); injected by tests.
    public var certificateSource: any TrustedCertificateSource = KeychainCertificateSource()
    /// Where the exported bundles are written (`ca-bundle.pem`, `enterprise-roots.pem`).
    public var certificateDirectory: URL?
    /// Rancher Desktop's `docker-compose` (explicit path, never `PATH`), for compose-stack MCP servers.
    public var composeExecutable: @Sendable () -> URL? = { ComposeCLI.rancherExecutable() }
    /// Where compose-stack files (written ones, BelloCode's overrides) and compose's own `DOCKER_CONFIG` live.
    public var stackDirectory: URL?
    /// Runs one dev-container image build (nil: Rancher Desktop's `docker buildx`; tests replace it).
    public var devImageBuilder: (@Sendable (DevImageBuildRequest) async -> DevImageBuildResult)?

    public init(helperURL: URL, execConfigURL: URL, opencodeDataDirectory: URL?, runtime: any WorkspaceRuntime,
                registryVault: any SecretVault = KeychainSecretVault(service: "app.bellocode.registry")) {
        self.helperURL = helperURL
        self.execConfigURL = execConfigURL
        self.opencodeDataDirectory = opencodeDataDirectory
        self.runtime = runtime
        self.registryVault = registryVault
    }
}

/// One project's environment: its setting, where its container stands, its ports and forwards.
///
/// Threading: `@MainActor`, owned by `EnvironmentService`; values only (all container work happens in the service's
/// tasks off the main actor).
@MainActor
@Observable
public final class ProjectEnvironment {
    public let directory: String
    public internal(set) var settings: ProjectEnvironmentSettings
    public internal(set) var record: EnvironmentRecord
    public internal(set) var phase: EnvironmentPhase = .unknown
    /// The image actually used (the project's or the app default), nil when neither is set.
    public internal(set) var image: String?
    /// Why the running container is out of date (shown in details); it is recreated on next use.
    public internal(set) var outdatedReason: String?
    public internal(set) var ports: [ListeningPort] = []
    public internal(set) var portsUpdated: Date?
    public internal(set) var forwards: [PortForwardInfo] = []
    /// The last stray-process cleanup: how many and when.
    public internal(set) var lastReap: (count: Int, date: Date)?
    public internal(set) var lastActivity: Date?
    /// The last failure of an action started from the UI (pull, rebuild, forward), cleared by the next success.
    public internal(set) var lastError: String?
    /// File-watch bridge counters (Environment pane, measurements).
    public internal(set) var bridgeStats: FileEventBridge.Stats?
    /// The project's MCP servers as opencode reports them for its location (Environment pane).
    public internal(set) var mcpStatus: [MCPServerStatus] = []
    /// Servers turned off or removed here that opencode has not yet confirmed gone (R30): shown as "Removing…" and
    /// retried until its list no longer has them.
    public internal(set) var mcpPendingRemoval: Set<String> = []
    /// The project's services (compose file or the pane) and where each stands.
    public internal(set) var services: [ServiceState] = []
    public internal(set) var servicesSource: ServicesSource = .none
    /// The parsed definition with its ignored and rejected keys (shown in the pane).
    public internal(set) var servicesParse: ComposeParseResult?
    public internal(set) var serviceForwards: [ServiceForwardInfo] = []
    /// The project's opencode ID (names opencode's worktree folder).
    @ObservationIgnored var projectID: ProjectID?
    @ObservationIgnored var extraWorktrees: [String] = []

    init(directory: String, stored: StoredEnvironment) {
        self.directory = directory
        settings = stored.settings
        record = stored.record
        containerName = WorkspaceSpec.containerName(for: directory)
        containerKey = WorkspaceSpec.projectKey(for: directory)
    }

    /// The banner for threads and terminals in this project, or nil while commands can run.
    public var notice: EnvironmentNotice? { EnvironmentNotice.from(phase) }
    public var projectKey: String { WorkspaceSpec.projectKey(for: directory) }
    /// The container commands run in: the project's own, or the shared workspace (`mode`).
    public internal(set) var containerName: String
    /// Where the project's commands run (resolved from its setting and the app default).
    public internal(set) var mode: ExecutionMode = .projectContainer
    /// The key of the resources the container actions act on (the shared workspace's in shared mode).
    public internal(set) var containerKey: String
}

/// Containerised execution for every project (docs/features/containers.md): the runtime's state, each project's
/// workspace container (created on first use, stopped when idle, recreated when the setting, the image or the project
/// folder changes; its volumes are deleted only by the explicit, confirmed purge), the helper's configuration file, idle stop and the stray-process
/// reaper, the Ports list and its forwards, the file-watch bridge, secrets and setup scripts run in a container, and
/// the isolation self-check. Never falls back to the host: every state that cannot run commands is written to the
/// helper's configuration as a specific, actionable message and published as a banner.
///
/// Threading: `@MainActor` state; runtime calls run in tasks owned by this service (cancelled by `stop()`), off the
/// main actor, and hand back `Sendable` values. A refresh applies only if it is the newest for its project
/// (generation check).
@MainActor
@Observable
public final class EnvironmentService {
    /// Nil while the first check runs.
    public private(set) var runtime: RuntimeState?
    public internal(set) var defaults = EnvironmentDefaults()
    /// The last isolation self-check (at engine start and on demand).
    public internal(set) var isolation: IsolationReport?
    public internal(set) var isVerifyingIsolation = false
    /// False without a container configuration (mock mode, tests): the app then shows "Container execution is off".
    public let isEnabled: Bool

    @ObservationIgnored let configuration: ContainerConfiguration?
    @ObservationIgnored let store: ProjectionStore
    @ObservationIgnored var models: [String: ProjectEnvironment] = [:]
    /// Enforced egress (secret manager, docs/features/secrets.md): set by the engine when BelloCode's egress proxy runs.
    @ObservationIgnored public var egress: EgressHooks?
    @ObservationIgnored let tasks = TaskBox()
    /// Project MCP servers registered with opencode, per location (`MCPServers.swift`).
    @ObservationIgnored var registeredMCP: [String: [String: JSONValue]] = [:]
    /// Every name BelloCode registered per location this launch (removal survives a superseded sync task).
    @ObservationIgnored var mcpEverRegistered: [String: Set<String>] = [:]
    @ObservationIgnored var mcpSyncRunning: Set<String> = []
    @ObservationIgnored var mcpSyncPending: Set<String> = []
    /// Consecutive syncs per project that left a removal unconfirmed (retry backoff).
    @ObservationIgnored var mcpRemovalAttempts: [String: Int] = [:]
    /// Names whose removal opencode has not confirmed yet, per location (the project's `mcpPendingRemoval` is their union).
    @ObservationIgnored var mcpRemovalPending: [String: Set<String>] = [:]
    /// The thread locations the app serves, ranked (`setThreadLocations`), and the project folder owning each one that is
    /// not itself a project folder.
    @ObservationIgnored var threadLocations: [String] = []
    @ObservationIgnored var threadLocationOwners: [String: String] = [:]
    /// Counts `setThreadLocations` calls: only the latest applies its (asynchronously verified) owners.
    @ObservationIgnored var threadLocationsRequest = 0
    /// Thread locations (not the project folder) where a project's servers are registered or being removed.
    @ObservationIgnored var mcpExtraLocations: [String: Set<String>] = [:]
    /// Delay before retrying an unconfirmed removal after `attempt` failures (tests shorten it).
    @ObservationIgnored var mcpRemovalRetryDelay: @Sendable (Int) -> Duration = { attempt in .seconds(min(60, 1 << min(attempt, 6))) }
    @ObservationIgnored var serviceForwarders: [String: [String: PortForwarder]] = [:]
    /// The compose file last read per project (stat stamp and text) and the last parse per definition text.
    @ObservationIgnored var servicesDefinitionCache: [String: (stamp: String, text: String)] = [:]
    @ObservationIgnored var servicesParseCache: [String: (text: String, parse: ComposeParseResult)] = [:]
    /// The administrator's policy (managed preferences), nil when none is managed.
    public private(set) var managedPolicy: ManagedImagePolicy.Managed?
    /// The administrator's code roots and modes (managed preferences), nil when none are managed.
    public internal(set) var managedExecution: ManagedExecutionPolicy.Managed?
    /// Called when the validated code roots change (the engine re-reads them for the risk policy).
    @ObservationIgnored var onCodeRootsChanged: (@MainActor () -> Void)?
    /// The code roots in force, validated (recomputed when Settings, the managed policy or the projects change).
    public internal(set) var codeRootsValidation = CodeRootPaths.Validation(roots: [], issues: [])
    /// Images BelloCode pulled that were not on this Mac before (image IDs): "Prune" may remove them when unused.
    @ObservationIgnored var pulledImageIDs: Set<String> = []
    @ObservationIgnored private var generations: [String: Int] = [:]
    @ObservationIgnored private var forwarders: [String: [Int: PortForwarder]] = [:]
    @ObservationIgnored private var bridges: [String: FileEventBridge] = [:]
    @ObservationIgnored private var bridgeContainers: [String: String] = [:]
    @ObservationIgnored private var started = false
    /// True once every project's saved policy is in force (S3). Before that nothing is created, published or run.
    @ObservationIgnored private(set) var settingsLoaded = false
    /// The whole settings table could not be read: every project is blocked (never run under defaults).
    @ObservationIgnored var policyReadFailure: String?
    /// Projects whose saved row could not be decoded: blocked until the person saves the setting again.
    @ObservationIgnored var unreadablePolicies: Set<String> = []
    /// Why the helper's configuration could not be saved (commands are refused meanwhile); nil when it is current.
    public private(set) var helperConfigProblem: String?
    /// This launch's identity in the helper's files: a configuration from an earlier launch never authorises a command.
    @ObservationIgnored let configEpoch = UUID().uuidString
    /// Serialised writes: each queued write awaits the previous one, so files land in generation order (S4).
    @ObservationIgnored private var writeChain: Task<Void, Never>?
    /// The last configuration write queued or in flight (tests wait for it after `stop()` before removing folders: a
    /// write already past its cancellation check still makes the mounted folders).
    var lastConfigWrite: Task<Void, Never>? { writeChain }
    @ObservationIgnored private var queuedWrite: Task<Void, Never>?
    @ObservationIgnored private var configGeneration = 0
    /// The configuration (without epoch and generation) known to be on disk, and its generation.
    @ObservationIgnored private var installedConfig: ExecHelperConfig?
    @ObservationIgnored private(set) var installedGeneration = 0
    /// Where the helper's files go (atomic, 0600). Tests inject failures and delays.
    @ObservationIgnored var fileSink: @Sendable (Data, URL) async throws -> Void = { data, url in
        try await EnvironmentService.writeFile(data, to: url)
    }
    @ObservationIgnored var configRetryDelay: Duration = .seconds(2)
    @ObservationIgnored var worktreeParent: @MainActor (String) -> String = { directory in
        (NSHomeDirectory() as NSString).appendingPathComponent(".bellocode/worktrees/\((directory as NSString).lastPathComponent)")
    }
    /// Folders where earlier versions put a project's worktrees beside other projects' (`WorkspacePreferences
    /// .earlierWorktreeFolders`): only the project's own worktrees there are mounted, one by one.
    @ObservationIgnored var earlierWorktreeFolders: @MainActor (String) -> [String] = { directory in
        [WorkspacePreferences.legacyParent(projectDirectory: directory)]
    }
    /// Lists a project's own worktrees in one earlier folder (`WorkspacePreferences.ownWorktrees`). Called off the main
    /// actor only (R07); tests count the calls.
    @ObservationIgnored var earlierWorktreeScanner: @Sendable (_ folder: String, _ projectDirectory: String) -> [String] = { folder, project in
        WorkspacePreferences.ownWorktrees(in: folder, projectDirectory: project)
    }
    /// Each project's own worktrees in its earlier folders, with the folders they were scanned from (R07). Scanned off
    /// the main actor (`refreshEarlierWorktrees`), before every step that makes worktree folders or starts a container,
    /// and when a lookup finds the folders changed; one entry per known project.
    @ObservationIgnored private var earlierWorktreeScan: [String: (folders: [String], worktrees: [String])] = [:]
    @ObservationIgnored private var earlierScanRequested = false
    /// The folders the person added as projects (the first-run code-roots suggestion is derived from them).
    @ObservationIgnored var projectDirectories: Set<String> = []
    /// The shared workspace's identity (one per developer). The smoke test uses its own, never the developer's.
    @ObservationIgnored public var sharedKeySeed = WorkspaceSpec.sharedSeed
    var sharedKey: String { WorkspaceSpec.projectKey(for: sharedKeySeed) }
    /// Dev container plans by project (file stamp and plan), read again when the file changes.
    @ObservationIgnored var devContainerCache: [String: (stamp: String, plan: DevContainerPlan?)] = [:]
    /// The content tag of each project's dev container build (R15), computed off the main actor from its build context.
    @ObservationIgnored var devTags: [String: String] = [:]
    /// Why the one-time execution-mode migration could not be saved (R17), nil when it was (or was not needed).
    public internal(set) var modesMigrationProblem: String?
    /// Projects whose dev tag is being computed, and those changed meanwhile (computed once more after).
    @ObservationIgnored var devTagsInFlight: Set<String> = []
    @ObservationIgnored var devTagsStale: Set<String> = []
    @ObservationIgnored let devDigestCache = DevContextDigestCache()
    @ObservationIgnored var gitWorktrees: @Sendable (String) async -> [String] = { _ in [] }
    /// BelloCode's filtered Docker endpoint (nil until started, and in tests that do not use it).
    @ObservationIgnored public internal(set) var dockerEndpoint: DockerEndpoint?
    @ObservationIgnored var dockerProxy: DockerFilterProxy?
    /// The image policy as the endpoint's tasks read it (updated with every configuration write).
    @ObservationIgnored let dockerPolicy = SharedImagePolicy()
    /// Docker requests the endpoint refused recently (newest last, at most 20): the Environment pane lists them.
    public internal(set) var dockerRefusals: [DockerFilterProxy.Refusal] = []
    /// The isolation self-check's server access (set by the engine).
    @ObservationIgnored var isolationContext: IsolationCheck.Context?
    /// Global MCP servers (Settings ▸ MCP Servers) and what BelloCode knows of each.
    public internal(set) var globalMCP = GlobalMCPList()
    public internal(set) var globalMCPStates: [String: GlobalMCPState] = [:]
    /// The last change to `globalMCP` queued: changes run one at a time, each on the list the previous left (A11).
    @ObservationIgnored var globalMCPTurn: Task<Void, Never>?
    /// Image servers from `docker run` entries of the isolated configuration files (`cfg-<name>`).
    @ObservationIgnored var configImageServers: [ImageMCPSpec] = []
    /// Projects whose threads were shown (global servers are registered for them) and those stopped when idle.
    @ObservationIgnored var projectsInUse: Set<String> = []
    @ObservationIgnored var idledOut: Set<String> = []
    @ObservationIgnored var stackForwarders: [String: PortForwarder] = [:]
    @ObservationIgnored var stackLastUse: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored var stackSeenConnections: [String: Int] = [:]
    @ObservationIgnored var stackPlans: [String: StackPlan] = [:]
    @ObservationIgnored var stackGates: [String: StackGate] = [:]
    /// The isolation self-check's scratch image server (present only while it runs).
    @ObservationIgnored var verifyImageSpec: ImageMCPSpec?
    /// Corporate network (certificates and proxies) as applied to containers and the server.
    public internal(set) var network = NetworkState()
    @ObservationIgnored nonisolated static let log = Logger(subsystem: "app.bellocode", category: "containers")
    @ObservationIgnored private nonisolated static let signposter = OSSignposter(subsystem: "app.bellocode.engine", category: "containers")

    public init(configuration: ContainerConfiguration?, store: ProjectionStore) {
        self.configuration = configuration
        self.store = store
        isEnabled = configuration != nil
    }

    // MARK: Lifecycle

    /// Loads settings, then checks the runtime and follows its events. Returns once every project's saved execution
    /// policy is in force. A model created before (a project list applied earlier, a pane asking) gets its saved
    /// setting now, replacing the placeholder; a read failure blocks commands instead of applying defaults (S3).
    public func start() async {
        guard !started else { return }
        started = true
        do {
            let (stored, unreadable) = try await store.environmentsChecked()
            unreadablePolicies = unreadable
            for directory in unreadable where models[directory] == nil {
                models[directory] = ProjectEnvironment(directory: directory, stored: StoredEnvironment())
            }
            for (directory, value) in stored {
                if let model = models[directory] {
                    model.settings = value.settings
                    model.record = value.record
                } else {
                    models[directory] = ProjectEnvironment(directory: directory, stored: value)
                }
            }
        } catch {
            policyReadFailure = "BelloCode could not read the saved environment settings (\(error)), so commands are not run under default settings. Restart BelloCode; if this persists, open Settings ▸ Environment."
        }
        if let saved = try? await store.preference(EnvironmentDefaults.preferenceKey, as: EnvironmentDefaults.self) { defaults = saved }
        if let pulled = try? await store.preference(Self.pulledImagesKey, as: [String].self) { pulledImageIDs = Set(pulled) }
        managedPolicy = configuration?.managedPolicy()
        managedExecution = configuration?.managedExecution()
        await migrateExecutionModes()
        recomputeCodeRoots()
        await loadGlobalMCP()
        settingsLoaded = true
        for model in models.values { refreshImageAndPhase(model) }
        guard isEnabled else { return }
        startDockerEndpoint()
        tasks.set("runtime", Task { [weak self] in await self?.runtimeLoop() })
        tasks.set("idle", Task { [weak self] in await self?.idleLoop() })
    }

    /// Why the project's saved policy is not in force, or nil when it is.
    func policyBlock(_ model: ProjectEnvironment) -> String? {
        if !settingsLoaded { return "BelloCode is still loading this project's environment settings. Retry in a moment." }
        if let policyReadFailure { return policyReadFailure }
        if unreadablePolicies.contains(model.directory) {
            return "This project's saved environment settings could not be read, so commands are not run under default settings. Review and save them in Project Settings ▸ Environment."
        }
        return nil
    }

    /// Stops forwards, bridges and loops. Containers keep running (they stop when idle or with Rancher Desktop).
    public func stop() {
        dockerProxy?.stop()
        dockerProxy = nil
        dockerEndpoint = nil
        tasks.cancelAll()
        queuedWrite?.cancel()
        writeChain?.cancel()
        for (_, ports) in forwarders { for forwarder in ports.values { forwarder.stop() } }
        forwarders.removeAll()
        for (_, ports) in serviceForwarders { for forwarder in ports.values { forwarder.stop() } }
        serviceForwarders.removeAll()
        for bridge in bridges.values { bridge.stop() }
        bridges.removeAll()
        stopStackForwarders()
        started = false
    }

    // MARK: Models

    /// The environment of the project containing `directory` (a project folder or one of its worktrees). A folder no
    /// project's roots contain gets its own environment. A location several projects' roots contain that none owns
    /// (W10) gets a transient one that is never registered, so it never becomes a workspace of its own; commands for it
    /// are refused (`readyContainer`, the helper).
    public func environment(for directory: String) -> ProjectEnvironment {
        switch owner(of: directory) {
        case .project(let model): return model
        case .ambiguous: return ProjectEnvironment(directory: directory, stored: StoredEnvironment())
        case .unclaimed: break
        }
        let model = ProjectEnvironment(directory: directory, stored: StoredEnvironment())
        models[directory] = model
        refreshImageAndPhase(model)
        return model
    }

    /// The project that owns `path` (its folder, or one of its worktrees), if exactly one does.
    public func project(containing path: String) -> ProjectEnvironment? {
        if case .project(let model) = owner(of: path) { model } else { nil }
    }

    /// Who a location belongs to, for its container and the commands run for it (1.0.3 W10). Inside a project folder:
    /// that project (the deepest). Under worktree folders only: the project whose repository the checkout there belongs
    /// to (`LocationOwnership`), never the longest path: projects can share a custom worktree parent.
    enum LocationOwner {
        case project(ProjectEnvironment)
        /// Some project's roots contain it, but no single project owns it: refused, never guessed.
        case ambiguous
        /// No project's roots contain it.
        case unclaimed
    }

    /// The helper decides from the same projects with the same function (`ExecHelperConfig.projects`, W16). A project's
    /// own folder is answered first without file reads: the same answer `LocationOwnership` gives (its exact-folder
    /// rule), except for two projects opened at one folder under two spellings, which the helper refuses.
    func owner(of path: String) -> LocationOwner {
        if let model = models[(path as NSString).standardizingPath] { return .project(model) }
        guard let claim = ownershipClaim(path) else { return .unclaimed }
        guard let owner = LocationOwnership.owner(claim), let model = models[owner] else { return .ambiguous }
        return .project(model)
    }

    /// Every project whose workspace roots contain `location` (compared canonically), each with the deepest such root.
    /// nil: none.
    func ownershipClaim(_ location: String) -> LocationOwnership.Claim? {
        LocationOwnership.claim(location, projects: ownershipProjects())
    }

    /// Every project with the roots that claim locations for it, as the helper is also given them (W16).
    func ownershipProjects() -> [LocationOwnership.Project] {
        models.values.sorted { $0.directory < $1.directory }.map {
            LocationOwnership.Project(directory: $0.directory, roots: workspaceRoots($0, create: false))
        }
    }

    /// Why nothing runs for a location no single project owns.
    static func ambiguousLocationMessage(_ directory: String) -> String {
        "\(directory) is inside the worktree folders of more than one project and cannot be attributed to one of them (it is not a checkout of exactly one project's repository), so it runs in no project's container. Move it into the project's own worktree folder, or open it as a project."
    }

    public var environments: [ProjectEnvironment] { models.values.sorted { $0.directory < $1.directory } }

    /// Called by the engine when the project list changes: known projects get a model. Archiving (hiding) a project
    /// only changes what the sidebar shows: its container, volumes, forwards and settings are untouched (U1 in
    /// docs/reviews/deep-review-1.md). Deleting them is the separate, confirmed `purge`.
    func projectsChanged(_ projects: [ProjectItem]) {
        projectDirectories = Set(projects.map(\.directory))
        for item in projects {
            var created = false
            let model = models[item.directory] ?? {
                let model = ProjectEnvironment(directory: item.directory, stored: StoredEnvironment())
                models[item.directory] = model
                created = true
                return model
            }()
            if model.projectID != item.projectID || created {
                model.projectID = item.projectID
                if started { refreshImageAndPhase(model) }
            }
        }
        if settingsLoaded { suggestCodeRootsIfNeeded() }
        guard isEnabled else { return }
        scheduleConfigWrite()
    }

    // MARK: Settings

    public func setDefaults(_ value: EnvironmentDefaults) async {
        let socketChanged = value.socketOverride != defaults.socketOverride
        defaults = value
        try? await store.setPreference(EnvironmentDefaults.preferenceKey, value)
        if socketChanged { await recheckRuntime() }
        for model in models.values { refreshImageAndPhase(model) }
        scheduleConfigWrite()
    }

    /// Saves a project's setting. A change that alters the container recreates it (running commands stop: the pane
    /// says so before saving).
    public func update(_ directory: String, settings: ProjectEnvironmentSettings) async {
        let model = environment(for: directory)
        guard model.settings != settings else { return }
        model.settings = settings
        model.lastError = nil
        if case .pullFailed = model.phase { model.phase = .unknown }
        await persist(model)
        // The person reviewed and saved the setting: it is the policy now (an unreadable row is replaced).
        unreadablePolicies.remove(model.directory)
        refreshImageAndPhase(model, recreate: true)
        restartBridge(model)
        scheduleConfigWrite()
        if model.phase == .ready {
            syncMCPServers(model)
            startServices(model)
        } else if projectsInUse.contains(model.directory) {
            syncMCPServers(model)
        }
    }

    func persist(_ model: ProjectEnvironment) async {
        try? await store.saveEnvironment(StoredEnvironment(settings: model.settings, record: model.record), directory: model.directory)
    }

    // MARK: Runtime

    /// Checks the runtime now (the banner's Retry).
    public func recheckRuntime() async {
        guard let runtime = configuration?.runtime else { return }
        let state = await runtimeFor(defaults).detect()
        _ = runtime
        apply(runtime: state)
    }

    private func runtimeFor(_ defaults: EnvironmentDefaults) -> any WorkspaceRuntime {
        guard let configuration else { fatalError("container execution is off") }
        if let override = defaults.socketOverride, override != configuration.runtime.socketPath,
           configuration.runtime is LiveWorkspaceRuntime {
            return LiveWorkspaceRuntime(socketOverride: override)
        }
        return configuration.runtime
    }

    var activeRuntime: any WorkspaceRuntime { runtimeFor(defaults) }

    private func runtimeLoop() async {
        guard let configuration else { return }
        while !Task.isCancelled {
            let state = await activeRuntime.detect()
            apply(runtime: state)
            try? await Task.sleep(for: state.isReady ? configuration.pollWhileUp : configuration.pollWhileDown)
        }
    }

    private func apply(runtime state: RuntimeState) {
        let wasReady = runtime?.isReady ?? false
        if runtime != state { runtime = state }
        if state.isReady && !wasReady {
            tasks.set("events", Task { [weak self] in await self?.followEvents() })
            // Secret-command containers a crash left behind (their command had the value in its environment).
            let runtime = activeRuntime
            tasks.set("secret-leftovers", Task { await runtime.removeLeftoverSecretContainers() })
            // Containers of image MCP servers whose connection ended without cleaning up, or that no longer exist.
            let known = Set(imageServerSpecs().map(\.id))
            tasks.set("mcp-leftovers", Task { await runtime.removeMCPLeftovers(knownIDs: known) })
            for model in models.values { refreshImageAndPhase(model) }
            checkGlobalImages()
            reconcileStacks()
        } else if !state.isReady {
            tasks.cancel("events")
            for model in models.values {
                model.phase = .runtimeUnavailable(state)
                stopForwards(model)
                bridges.removeValue(forKey: model.directory)?.stop()
            }
        }
        scheduleConfigWrite()
    }

    /// Engine events: (re)connects and overflows rebuild every project's phase from the list endpoints (a reconnect is
    /// not a replay); container start/die/destroy refresh one project; exec activity keeps containers from idling.
    private func followEvents() async {
        for await event in activeRuntime.events() {
            if Task.isCancelled { return }
            switch event {
            case .connected, .overflow:
                for model in models.values { refreshImageAndPhase(model) }
            case .disconnected:
                continue
            case .event(let event):
                handle(event)
            }
        }
    }

    private func handle(_ event: EngineEvent) {
        guard let name = event.attributes["name"], name.hasPrefix("bellocode-ws-") else { return }
        let action = event.action.split(separator: ":").first.map(String.init) ?? event.action
        // The shared workspace serves several projects: each follows it.
        for model in models.values where model.containerName == name { handle(action: action, model: model) }
    }

    private func handle(action: String, model: ProjectEnvironment) {
        switch action {
        case "exec_start", "exec_create":
            model.lastActivity = Date()
        case "exec_die":
            model.lastActivity = Date()
            scheduleReap(model)
        case "start", "die", "stop", "destroy", "kill", "oom":
            refreshImageAndPhase(model)
        default:
            break
        }
    }

    // MARK: Phase

    /// Recomputes a project's phase from the runtime (image present? container status?). Starts a pull when the image
    /// is configured but missing (the configured image only; there is no built-in default). With `recreate`, an
    /// outdated running container is replaced now (a setting change).
    func refreshImageAndPhase(_ model: ProjectEnvironment, recreate: Bool = false) {
        let mode = mode(for: model)
        if model.mode != mode { model.mode = mode }
        let key = mode == .sharedWorkspace ? sharedKey : model.projectKey
        if model.containerKey != key { model.containerKey = key }
        let containerName = "bellocode-ws-\(key)"
        if model.containerName != containerName { model.containerName = containerName }
        model.image = mode == .hostDocker ? nil : mode == .sharedWorkspace ? defaultImage
            : devContainerPlan(model).map { $0.image ?? devTags[model.directory] } ?? model.settings.image ?? defaultImage
        guard isEnabled, started else { return }
        // A dev container built here: its tag follows the build context's content (R15), computed in the background;
        // until the first one is known nothing else is used in its place.
        let devBuildPlan = mode == .projectContainer ? devContainerPlan(model).flatMap { $0.build != nil ? $0 : nil } : nil
        if devBuildPlan == nil {
            // No longer a dev container built here (mode or setting changed): a build in progress is stopped (R31).
            tasks.cancel("devbuild-\(model.projectKey)")
            tasks.cancel("devtag-\(model.projectKey)")
            devTagsInFlight.remove(model.directory)
            if case .pulling(let progress) = model.phase, progress.detail == Self.buildingDevImage || progress.detail == Self.checkingDevContext {
                model.phase = .unknown
            }
        }
        if let devBuildPlan {
            refreshDevTag(model, plan: devBuildPlan)
            if devTags[model.directory] == nil, runtime?.isReady == true, policyBlock(model) == nil {
                model.phase = .pulling(PullProgress(detail: Self.checkingDevContext))
                scheduleConfigWrite()
                return
            }
        }
        loadServices(model)
        if let message = policyBlock(model) {
            if settingsLoaded { model.phase = .policyUnavailable(message) }
            scheduleConfigWrite()
            return
        }
        if case .policyUnavailable = model.phase { model.phase = .unknown }
        if mode == .hostDocker {
            // Nothing to create: one plain docker command at a time runs on the Mac through the filtered endpoint.
            bridges.removeValue(forKey: model.directory)?.stop()
            stopForwards(model)
            if let runtime { model.phase = runtime.isReady ? .ready : .runtimeUnavailable(runtime) }
            if runtime?.isReady == true { ensureHostDockerGateway(model) }
            scheduleConfigWrite()
            return
        }
        if mode == .sharedWorkspace, let message = outsideRootsMessage(model) {
            model.phase = .outsideCodeRoots(message)
            bridges.removeValue(forKey: model.directory)?.stop()
            scheduleConfigWrite()
            return
        }
        if case .outsideCodeRoots = model.phase { model.phase = .unknown }
        // A dev container built here gets a local tag: the registry allowlist applies to its Dockerfile's base images
        // (checked before each build), never to that tag (R14).
        let builtLocally = mode == .projectContainer && devContainerPlan(model)?.build != nil
        if let image = model.image, !builtLocally, let refusal = imageRefusal(image) {
            model.phase = .imageRefused(refusal)
            bridges.removeValue(forKey: model.directory)?.stop()
            scheduleConfigWrite()
            return
        }
        if case .imageRefused = model.phase { model.phase = .unknown }
        guard let runtime, runtime.isReady else {
            if let runtime { model.phase = .runtimeUnavailable(runtime) }
            scheduleConfigWrite()
            return
        }
        guard model.image != nil else {
            model.phase = .noImage
            scheduleConfigWrite()
            return
        }
        if model.phase == .noImage { model.phase = .unknown }
        if case .pulling = model.phase { return }
        if case .pullFailed = model.phase, !recreate { return }
        let generation = nextGeneration(model.directory)
        let spec = workspaceSpec(model)
        let runtimeRef = activeRuntime
        tasks.set("refresh-\(model.projectKey)", Task { [weak self] in
            guard let spec else { return }
            do {
                let image = try await runtimeRef.image(spec.image)
                guard let self, self.generations[model.directory] == generation, !Task.isCancelled else { return }
                guard let image else {
                    if let plan = self.devContainerPlan(model), plan.build != nil {
                        self.buildDevImage(model, plan: plan)
                        return
                    }
                    if self.imagePolicy.pullPolicy == .never {
                        model.phase = .imageRefused("The image \(spec.image) is not on this Mac, and the image policy does not allow pulling. Load it by other means, or ask your administrator.")
                        self.scheduleConfigWrite()
                        return
                    }
                    self.pull(model)
                    return
                }
                model.record.imageID = image.id
                model.record.imageDigest = image.repoDigests?.first
                let declared = PackageCache.declared(byImageLabels: image.labels)
                if (model.record.imageCaches ?? [:]) != declared {
                    model.record.imageCaches = declared
                    // The caches are part of the spec: compute it again with them.
                    if let updated = self.workspaceSpec(model), updated != spec {
                        self.refreshImageAndPhase(model, recreate: recreate)
                        return
                    }
                }
                // The project's earlier worktrees as they are now (R07): a changed set is a new spec.
                if await self.refreshEarlierWorktrees().contains(model.directory), self.workspaceSpec(model) != spec {
                    guard self.generations[model.directory] == generation, !Task.isCancelled else { return }
                    self.refreshImageAndPhase(model, recreate: recreate)
                    return
                }
                // Worktree folders made, and every mount checked, off the main actor (N30).
                let unmountable = await Self.prepareMounts(spec)
                guard self.generations[model.directory] == generation, !Task.isCancelled else { return }
                guard unmountable.isEmpty else {
                    model.phase = .unmountable(unmountable)
                    self.scheduleConfigWrite()
                    return
                }
                let status = try await runtimeRef.status(spec)
                guard self.generations[model.directory] == generation, !Task.isCancelled else { return }
                model.outdatedReason = status.outdatedReason
                if let id = status.containerID { model.record.containerID = id }
                switch status.phase {
                case .running: model.phase = .ready
                case .outdated where recreate:
                    self.activate(model.directory)
                    return
                case .outdated:
                    // Still running (commands work); replaced on the next activation, with the reason in details.
                    model.phase = status.containerID == nil ? .idle : .ready
                default: model.phase = .idle
                }
                if model.phase == .ready {
                    self.restartBridge(model)
                    // Idempotent and cheap without servers; reconnects servers an idle stop or recreate ended.
                    self.syncMCPServers(model)
                    // The container was started outside the app (a command through the helper): services follow it.
                    if model.services.contains(where: { $0.phase == .notStarted }) { self.startServices(model) }
                } else {
                    self.bridges.removeValue(forKey: model.directory)?.stop()
                }
                self.scheduleConfigWrite()
            } catch {
                guard let self, self.generations[model.directory] == generation else { return }
                model.phase = .failed(Self.describe(error))
                self.scheduleConfigWrite()
            }
        })
    }

    func nextGeneration(_ directory: String) -> Int {
        let value = (generations[directory] ?? 0) + 1
        generations[directory] = value
        return value
    }

    /// Creates or starts the project's container now (a thread in the project is shown, a terminal opens, a setting
    /// changed). Idempotent; a no-op while blocked.
    public func activate(_ directory: String) {
        guard isEnabled, let runtime, runtime.isReady else { return }
        let model = environment(for: directory)
        guard policyBlock(model) == nil, model.mode != .hostDocker else { return }
        guard let spec = workspaceSpec(model) else {
            // A dev build whose content tag is still being computed is not "no image": the refresh continues it.
            if model.image == nil, devContainerPlan(model)?.build == nil { model.phase = .noImage }
            return
        }
        switch model.phase {
        case .ready where model.outdatedReason == nil, .pulling, .noImage, .unmountable, .pullFailed, .runtimeUnavailable, .starting, .imageRefused,
             .outsideCodeRoots:
            return
        default:
            break
        }
        // Read before the phase changes (N21): an idle (stopped) container is started again, so "always" pulls first.
        let wasIdle = model.phase == .idle
        let wasRunning = model.phase == .ready
        model.phase = .starting
        let generation = nextGeneration(model.directory)
        let runtimeRef = activeRuntime
        let firstInventory = model.record.inventory == nil || model.outdatedReason != nil
        let devBuild = devContainerPlan(model)?.build != nil
        // Pull policy "always": fetch the image again before (re)creating, so a moved tag is followed. Never a tag built
        // here (R15): it exists nowhere to pull from.
        let pullFirst = !devBuild && imagePolicy.pullPolicy == .always
            && (model.record.containerID == nil || model.outdatedReason != nil || wasIdle)
        let auth = pullFirst ? registryAuth(for: spec.image) : nil
        let egressPreflight = egress?.preflight
        tasks.set("activate-\(model.projectKey)", Task { [weak self] in
            let interval = Self.signposter.beginInterval("ensureRunning")
            defer { Self.signposter.endInterval("ensureRunning", interval) }
            do {
                // A dev container image built here that is missing (its inputs changed) is built, never pulled.
                if devBuild, try await runtimeRef.image(spec.image) == nil {
                    guard let self, self.generations[model.directory] == generation, !Task.isCancelled else { return }
                    if let plan = self.devContainerPlan(model), plan.build != nil { self.buildDevImage(model, plan: plan) }
                    return
                }
                if pullFirst { try await runtimeRef.pull(spec.image, auth: auth) { _ in } }
                // The project's earlier worktrees as they are now (R07): a removed one is not made again as an empty folder.
                var spec = spec
                if let self, !spec.isShared, await self.refreshEarlierWorktrees().contains(model.directory) {
                    guard self.generations[model.directory] == generation, !Task.isCancelled, let fresh = self.workspaceSpec(model) else { return }
                    spec = fresh
                }
                if !spec.isShared { await Self.makeFolders(spec.extraMounts) }
                let previousID = model.record.containerID
                let wasStopped = !wasRunning
                let id = try await runtimeRef.ensureRunning(spec)
                // Enforced egress: the container starts on its internal network (no way out) and the gateway joins it.
                if let egressPreflight { try await egressPreflight(spec) }
                // The shared workspace mounts code roots outside the folders Rancher Desktop is known to share: check
                // each is really visible in the container (a marker written on the Mac), once per container.
                if spec.isShared {
                    let hidden = await Self.invisibleRoots(spec.workspaceRoots, container: id, runtime: runtimeRef)
                    if !hidden.isEmpty { throw WorkspaceError.unmountable(hidden) }
                }
                var inventory: ContainerProbes.ToolInventory?
                if firstInventory { inventory = try? await runtimeRef.inventory(container: id) }
                guard let self, self.generations[model.directory] == generation, !Task.isCancelled else { return }
                model.record.containerID = id
                model.record.mountIdentity = spec.mountIdentity()
                model.record.lastUsed = Date()
                if let inventory { model.record.inventory = inventory }
                model.outdatedReason = nil
                model.phase = .ready
                model.lastActivity = Date()
                model.lastError = nil
                await self.persist(model)
                self.restartBridge(model)
                self.scheduleConfigWrite()
                self.syncMCPServers(model)
                self.startServices(model)
                self.devContainerStarted(model, container: id, created: previousID != id, wasStopped: wasStopped)
            } catch {
                guard let self, self.generations[model.directory] == generation else { return }
                if case WorkspaceError.unmountable(let paths) = error { model.phase = .unmountable(paths) } else {
                    model.phase = .failed(Self.describe(error))
                }
                self.scheduleConfigWrite()
            }
        })
    }

    // MARK: Actions

    /// Pulls the project's image with progress (the configured image; credentials from the Keychain, in the request
    /// header only). On success the container is created on first use.
    public func pull(_ model: ProjectEnvironment) {
        guard isEnabled, policyBlock(model) == nil, let image = model.image else { return }
        // A dev container image built here is built again, never pulled (R15).
        if let plan = devContainerPlan(model), plan.build != nil {
            buildDevImage(model, plan: plan)
            return
        }
        if let refusal = imageRefusal(image) {
            model.phase = .imageRefused(refusal)
            scheduleConfigWrite()
            return
        }
        let auth = registryAuth(for: image)
        model.phase = .pulling(PullProgress(detail: "starting"))
        model.lastError = nil
        scheduleConfigWrite()
        let generation = nextGeneration(model.directory)
        let runtimeRef = activeRuntime
        let aggregator = PullAggregator()
        tasks.set("pull-\(model.projectKey)", Task { [weak self] in
            let interval = Self.signposter.beginInterval("pull")
            defer { Self.signposter.endInterval("pull", interval) }
            let ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, self.generations[model.directory] == generation else { return }
                    if case .pulling = model.phase { model.phase = .pulling(aggregator.progress) }
                }
            }
            defer { ticker.cancel() }
            do {
                let present = (try? await runtimeRef.image(image)) != nil
                try await runtimeRef.pull(image, auth: auth) { aggregator.add($0) }
                if !present { self?.recordPulled(image) }
                guard let self, self.generations[model.directory] == generation else { return }
                model.phase = .idle
                self.refreshImageAndPhase(model, recreate: true)
                self.activate(model.directory)
            } catch {
                guard let self, self.generations[model.directory] == generation else { return }
                let containerError = ContainerError.from(error)
                model.phase = .pullFailed(message: Self.describe(error), needsSignIn: containerError.needsRegistrySignIn)
                model.lastError = Self.describe(error)
                self.scheduleConfigWrite()
            }
        })
    }

    /// Pulls the image again and recreates the container ("Rebuild"). A dev container built here runs its build plan
    /// again instead (the builder's cache skips unchanged steps), and the container is replaced only after the build
    /// succeeded (R15).
    public func rebuild(_ directory: String) {
        let model = environment(for: directory)
        model.outdatedReason = "rebuild requested"
        if let plan = devContainerPlan(model), plan.build != nil {
            buildDevImage(model, plan: plan, recreate: true)
            return
        }
        pull(model)
    }

    /// Retries whatever is blocking (the banner's Retry): re-checks the runtime, retries a failed pull, re-activates.
    public func retry(_ directory: String) async {
        reloadManagedPolicy()
        await recheckRuntime()
        let model = environment(for: directory)
        if case .pullFailed = model.phase { pull(model); return }
        if case .failed = model.phase { model.phase = .idle }
        refreshImageAndPhase(model)
        activate(directory)
    }

    public func stopContainer(_ directory: String) {
        let model = environment(for: directory)
        guard let id = model.record.containerID else { return }
        stopForwards(model)
        bridges.removeValue(forKey: model.directory)?.stop()
        let runtimeRef = activeRuntime
        tasks.set("stop-\(model.projectKey)", Task { [weak self] in
            do { try await runtimeRef.stop(container: id) } catch { model.lastError = Self.describe(error) }
            self?.refreshImageAndPhase(model)
        })
    }

    public func restartContainer(_ directory: String) {
        let model = environment(for: directory)
        guard let id = model.record.containerID else { return activate(directory) }
        stopForwards(model)
        let runtimeRef = activeRuntime
        model.phase = .starting
        tasks.set("restart-\(model.projectKey)", Task { [weak self] in
            do { try await runtimeRef.restart(container: id) } catch { model.lastError = Self.describe(error) }
            self?.refreshImageAndPhase(model)
        })
    }

    /// Removes the project's container (never its volumes: caches and $HOME stay). It is created again on next use.
    public func removeContainer(_ directory: String) {
        let model = environment(for: directory)
        stopForwards(model)
        bridges.removeValue(forKey: model.directory)?.stop()
        let key = model.containerKey
        let runtimeRef = activeRuntime
        tasks.set("remove-\(model.projectKey)", Task { [weak self] in
            do { try await runtimeRef.remove(projectKey: key) } catch { model.lastError = Self.describe(error) }
            model.record.containerID = nil
            self?.refreshImageAndPhase(model)
        })
    }

    /// What "Delete Container and Data…" would delete for the project: shown in its confirmation (it cannot be undone).
    public func storageToPurge(_ directory: String) async throws -> WorkspaceStorage {
        guard isEnabled else { throw EnvironmentBlockedError(message: "Container execution is off in this build.") }
        return try await activeRuntime.storage(projectKey: environment(for: directory).containerKey)
    }

    /// The explicit destructive action: removes the project's containers and exactly the volumes the person confirmed
    /// (its persistent $HOME and caches). The only path in the app that deletes a volume. Throws when the runtime
    /// refuses; the pane shows the error.
    public func purge(_ directory: String, confirmed storage: WorkspaceStorage) async throws {
        let model = environment(for: directory)
        guard storage.projectKey == model.containerKey else {
            throw EnvironmentBlockedError(message: "The confirmed list belongs to another project; nothing was deleted.")
        }
        stopForwards(model)
        bridges.removeValue(forKey: model.directory)?.stop()
        _ = nextGeneration(model.directory)
        tasks.cancel("refresh-\(model.projectKey)")
        tasks.cancel("activate-\(model.projectKey)")
        do {
            try await activeRuntime.purge(storage)
        } catch {
            model.lastError = Self.describe(error)
            refreshImageAndPhase(model)
            throw error
        }
        model.record.containerID = nil
        model.record.inventory = nil
        model.phase = .idle
        await persist(model)
        refreshImageAndPhase(model)
    }

    /// Removes the project's container and waits for it (tests, `make smoke`).
    public func removeContainerNow(_ directory: String) async {
        removeContainer(directory)
        await tasks.take("remove-\(environment(for: directory).projectKey)")?.value
    }

    /// BelloCode-managed containers (Containers view), with their project when known.
    public func managedContainers() async -> [ManagedContainer] {
        guard isEnabled, runtime?.isReady == true else { return [] }
        let summaries = (try? await activeRuntime.managedContainers()) ?? []
        return summaries.map { summary in
            ManagedContainer(
                id: summary.id, name: summary.name, image: summary.labels[WorkspaceSpec.labelImage] ?? summary.image,
                state: summary.state, status: summary.status ?? summary.state,
                projectDirectory: summary.labels[WorkspaceSpec.labelProject],
                created: summary.created.map { Date(timeIntervalSince1970: TimeInterval($0)) }, service: summary.labels[ServiceLabels.service])
        }.sorted { ($0.projectDirectory ?? $0.name, $0.service ?? "") < ($1.projectDirectory ?? $1.name, $1.service ?? "") }
    }

    /// Starts, stops, restarts or removes one managed container by ID (Containers view).
    public func perform(_ action: ContainerAction, on id: String) async throws {
        let runtimeRef = activeRuntime
        switch action {
        case .start: try await runtimeRef.start(container: id)
        case .stop: try await runtimeRef.stop(container: id)
        case .restart: try await runtimeRef.restart(container: id)
        case .remove: try await runtimeRef.removeContainer(id)
        }
        for model in models.values where model.record.containerID == id { refreshImageAndPhase(model) }
    }

    public enum ContainerAction: String, Sendable, CaseIterable { case start, stop, restart, remove }

    /// The container's own output (its last `tail` lines), for the logs sheet. Display only, never logged.
    public func logs(containerID: String, tail: Int = 300) async -> String {
        guard let data = try? await activeRuntime.logs(container: containerID, tail: tail) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Idle stop and reaper

    private func idleLoop() async {
        guard let configuration else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: configuration.idleCheckInterval)
            guard runtime?.isReady == true else { continue }
            var sharedHandled = false
            for model in models.values where model.phase == .ready && model.mode != .hostDocker {
                if model.mode == .sharedWorkspace {
                    if !sharedHandled { sharedHandled = true; await stopSharedIfIdle() }
                    continue
                }
                let minutes = model.settings.idleStopMinutes
                guard minutes > 0, model.forwards.isEmpty, model.serviceForwards.isEmpty, let id = model.record.containerID else { continue }
                let last = model.lastActivity ?? model.record.lastUsed ?? .distantPast
                guard Date().timeIntervalSince(last) > TimeInterval(minutes * 60) else { continue }
                guard await stopForIdle(container: id) else {
                    model.lastActivity = Date()
                    continue
                }
                bridges.removeValue(forKey: model.directory)?.stop()
                stopServices(model)
                model.phase = .idle
                scheduleConfigWrite()
                projectIdled(model)
            }
            stopIdleStacks()
            stopIdleSharedImageServers()
        }
    }

    /// Stops `id` for idleness only when nothing is known to run in it and the stop succeeded (A12). An unknown exec count
    /// (nil) is not idle, and a failed stop is not a stop: either leaves the container running and returns false.
    func stopForIdle(container id: String) async -> Bool {
        let runtimeRef = activeRuntime
        guard let running = await runtimeRef.runningExecs(container: id), running == 0 else { return false }
        _ = try? await runtimeRef.reap(container: id)
        do {
            try await runtimeRef.stop(container: id)
        } catch ContainerError.notFound {
            // Already gone: not running either.
        } catch {
            Self.log.error("idle stop failed; the container stays running")
            return false
        }
        return true
    }

    /// After a command ends (or is cancelled), once nothing runs in the container any more, kills processes that
    /// escaped their command (`setsid`, double forks). The wrapper's TERM→KILL takes 2 s, so wait 3 s first.
    private func scheduleReap(_ model: ProjectEnvironment) {
        guard let id = model.record.containerID, workspaceSpec(model) != nil else { return }
        let runtimeRef = activeRuntime
        tasks.set("reap-\(model.projectKey)", Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, await runtimeRef.runningExecs(container: id) == 0 else { return }
            guard let count = try? await runtimeRef.reap(container: id) else { return }
            if count > 0 {
                model.lastReap = (count, Date())
                Self.log.info("reaped \(count, privacy: .public) stray processes")
            }
            self?.tasks.remove("reap-\(model.projectKey)")
        })
    }

    /// Runs the reaper now (Containers view, "Clean Up Processes"). Returns how many were stopped.
    public func cleanUpProcesses(_ directory: String) async -> Int {
        let model = environment(for: directory)
        guard let id = model.record.containerID, workspaceSpec(model) != nil else { return 0 }
        let count = (try? await activeRuntime.reap(container: id)) ?? 0
        model.lastReap = (count, Date())
        return count
    }

    // MARK: Ports and forwards

    /// Reads what listens in the project's container (Ports list).
    public func refreshPorts(_ directory: String) async {
        let model = environment(for: directory)
        guard model.phase == .ready, let id = model.record.containerID, workspaceSpec(model) != nil else {
            model.ports = []
            return
        }
        do {
            model.ports = try await activeRuntime.listeningPorts(container: id)
            model.portsUpdated = Date()
        } catch {
            model.lastError = Self.describe(error)
        }
    }

    /// Forwards a container port to host loopback (the same port number when free) and returns its URL.
    @discardableResult
    public func forward(_ directory: String, port: Int) throws -> URL {
        let model = environment(for: directory)
        if let existing = model.forwards.first(where: { $0.containerPort == port }) { return existing.url }
        guard model.phase == .ready, let id = model.record.containerID, workspaceSpec(model) != nil else {
            throw ContainerError.notFound("the project's container is not running")
        }
        let listener = model.ports.first { $0.port == port } ?? ListeningPort(port: port, address: "127.0.0.1")
        let forwarder: PortForwarder
        do {
            forwarder = try activeRuntime.makeForwarder(container: id, port: listener, hostPort: port)
        } catch {
            forwarder = try activeRuntime.makeForwarder(container: id, port: listener, hostPort: 0)
        }
        forwarders[model.directory, default: [:]][port] = forwarder
        tasks.set("forward-\(model.projectKey)-\(port)", Task { await forwarder.run() })
        model.forwards.append(PortForwardInfo(containerPort: port, hostPort: forwarder.hostPort, url: forwarder.url, connections: 0))
        model.forwards.sort { $0.containerPort < $1.containerPort }
        model.lastActivity = Date()
        return forwarder.url
    }

    public func stopForward(_ directory: String, port: Int) {
        let model = environment(for: directory)
        forwarders[model.directory]?.removeValue(forKey: port)?.stop()
        tasks.cancel("forward-\(model.projectKey)-\(port)")
        model.forwards.removeAll { $0.containerPort == port }
    }

    private func stopForwards(_ model: ProjectEnvironment) {
        for (port, forwarder) in forwarders.removeValue(forKey: model.directory) ?? [:] {
            forwarder.stop()
            tasks.cancel("forward-\(model.projectKey)-\(port)")
        }
        model.forwards = []
    }

    /// The URL the built-in browser opens for a dev-server URL printed in the project's container
    /// (`http://localhost:5173/x` → `http://127.0.0.1:<forwarded>/x`), forwarding the port on demand. Nil for URLs that
    /// are not the container's loopback, or when the container is not running.
    public func browserURL(for url: URL, directory: String) async -> URL? {
        guard isEnabled, let host = url.host?.lowercased(), ["localhost", "127.0.0.1", "0.0.0.0", "[::1]", "::1"].contains(host),
              let port = url.port ?? (url.scheme == "https" ? 443 : 80) as Int? else { return nil }
        let model = environment(for: directory)
        // Already a forward's own address (opened from the Ports list): nothing to map.
        if model.forwards.contains(where: { $0.hostPort == port && $0.hostPort != $0.containerPort }) { return url }
        guard model.phase == .ready else { return nil }
        if model.ports.isEmpty { await refreshPorts(directory) }
        guard let forwarded = try? forward(directory, port: port) else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = "127.0.0.1"
        components?.port = URLComponents(url: forwarded, resolvingAgainstBaseURL: false)?.port
        return components?.url
    }

    // MARK: File-watch bridge

    func stopBridge(_ model: ProjectEnvironment) { bridges.removeValue(forKey: model.directory)?.stop() }

    private func restartBridge(_ model: ProjectEnvironment) {
        guard model.settings.fileWatchBridge, model.phase == .ready, let id = model.record.containerID,
              let spec = workspaceSpec(model) else {
            bridges.removeValue(forKey: model.directory)?.stop()
            return
        }
        // The same folders into the same container: keep the running stream (no gap, counters kept).
        if let current = bridges[model.directory], current.isRunning, current.roots == spec.workspaceRoots, bridgeContainers[model.directory] == id {
            return
        }
        bridges.removeValue(forKey: model.directory)?.stop()
        bridgeContainers[model.directory] = id
        let runtimeRef = activeRuntime
        let bridge = FileEventBridge(roots: spec.workspaceRoots) { paths in
            try await runtimeRef.touch(container: id, paths: paths)
        }
        bridges[model.directory] = bridge
        bridge.start()
    }

    /// Refreshes the bridge counters shown in the Environment pane.
    public func refreshBridgeStats(_ directory: String) {
        let model = environment(for: directory)
        model.bridgeStats = bridges[model.directory]?.stats
    }

    // MARK: Registry credentials

    /// Stores registry credentials in the Keychain (service `app.bellocode.registry`, account = registry host).
    public func signIn(registry: String, username: String, password: SecretValue) throws {
        guard let vault = configuration?.registryVault else { return }
        let document = try JSONSerialization.data(withJSONObject: ["u": username, "p": String(decoding: password.utf8, as: UTF8.self)])
        try vault.store(account: registry, label: "BelloCode registry \(registry)", value: SecretValue(data: document))
    }

    public func signOut(registry: String) throws { try configuration?.registryVault.delete(account: registry) }

    /// The signed-in user for a registry, if any (the password is never returned).
    public func registryUser(_ registry: String) -> String? {
        guard let value = try? configuration?.registryVault.read(account: registry),
              let object = try? JSONSerialization.jsonObject(with: value.utf8) as? [String: String] else { return nil }
        return object["u"]
    }

    func registryAuth(for image: String) -> RegistryAuth? {
        let registry = RegistryAuth.registry(of: image)
        guard let value = try? configuration?.registryVault.read(account: registry),
              let object = try? JSONSerialization.jsonObject(with: value.utf8) as? [String: String],
              let username = object["u"] else { return nil }
        guard let password = object["p"] else { return nil }
        return RegistryAuth(username: username, password: password, serverAddress: registry)
    }

    // MARK: Commands BelloCode itself runs in the container

    /// Runs `command` with `secret` in the environment variable `name`, in a one-shot sibling of the project's container
    /// (`WorkspaceManager.runSecretCommand`: no network and a read-only project unless `policy` says otherwise, no
    /// shared home, the value on stdin, never in any configuration). Output is bounded (head and tail kept, the rest
    /// counted) and every verbatim occurrence of the value is replaced with `<secret>`. That replacement only prevents
    /// accidental display: a command that encodes or splits the value is not caught, which is why the user approves the
    /// exact command first (docs/features/orchestration-extras.md, "Secrets").
    public func runWithSecret(directory: String, command: String, name: String, secret: SecretValue, policy: SecretCommandPolicy = .init(),
                              timeout: Duration = .seconds(300)) async throws -> (exitCode: Int, output: String, truncated: Bool) {
        let (_, spec, shell) = try await readyContainer(directory)
        let result = try await activeRuntime.runSecretCommand(
            spec, shell: shell, command: command, workingDir: directory, name: name, secret: Data(secret.utf8), policy: policy, timeout: timeout)
        let value = String(decoding: secret.utf8, as: UTF8.self)
        var output = result.output.stdout.text + result.output.stderr.text
        if !value.isEmpty { output = output.replacingOccurrences(of: value, with: "<secret>") }
        return (result.exitCode, output, result.output.isTruncated)
    }

    /// Runs a worktree setup script in the container (never on the host), in the new worktree folder.
    public func runSetup(_ script: String, in worktree: String, projectDirectory: String) async throws -> WorktreeSetupResult {
        let start = ContinuousClock.now
        let (id, spec, shell) = try await readyContainer(projectDirectory)
        guard spec.contains(worktree) else {
            throw ContainerError.notFound("\(worktree) is not mounted in the project's container; choose a worktree folder inside the project's worktree location")
        }
        let result = try await activeRuntime.run(
            container: id, argv: [shell, "-c", script], workingDir: worktree,
            environment: ["BELLOCODE_WORKTREE_PATH": worktree, "BELLOCODE_PROJECT_ROOT": projectDirectory],
            timeout: .seconds(600))
        // stdout and stderr each keep their head and tail (marked when cut); the combined text keeps both ends too.
        let combined = WorktreeSetupResult.headAndTail(
            String(decoding: result.stdout, as: UTF8.self) + String(decoding: result.stderr, as: UTF8.self), alreadyOmitted: result.omittedBytes)
        return WorktreeSetupResult(exitCode: Int32(truncatingIfNeeded: result.exitCode), output: combined.text,
                                   duration: ContinuousClock.now - start, omittedBytes: combined.omitted)
    }

    /// Ensures the container runs and returns (id, spec, shell). Throws the blocked message otherwise.
    func readyContainer(_ directory: String) async throws -> (String, WorkspaceSpec, String) {
        guard isEnabled else { throw EnvironmentBlockedError(message: "Container execution is off in this build.") }
        // Earlier worktrees as they are now (R07): ownership and mounts below read the scan.
        await refreshEarlierWorktrees()
        if case .ambiguous = owner(of: directory) { throw EnvironmentBlockedError(message: Self.ambiguousLocationMessage(directory)) }
        let model = environment(for: directory)
        if let message = policyBlock(model) { throw EnvironmentBlockedError(message: message) }
        if let blocked = model.phase.blocked { throw EnvironmentBlockedError(message: blocked.message) }
        guard let spec = workspaceSpec(model) else { throw EnvironmentBlockedError(message: EnvironmentPhase.noImage.blocked?.message ?? "No image is set.") }
        let id = try await activeRuntime.ensureRunning(spec)
        if let egressPreflight = egress?.preflight { try await egressPreflight(spec) }
        model.record.containerID = id
        if model.phase != .ready { refreshImageAndPhase(model) }
        return (id, spec, shell(model))
    }

    // MARK: Spec and helper configuration

    /// The folders mounted at the same path: the project, BelloCode's worktree folder for it, opencode's worktree
    /// folder for it, and any other worktree git lists. With `create`, missing worktree folders are created (they must
    /// exist to be mounted).
    func workspaceRoots(_ model: ProjectEnvironment, create: Bool) -> [String] {
        var roots = [model.directory, worktreeParent(model.directory)]
        if let id = model.projectID, let data = configuration?.opencodeDataDirectory {
            roots.append(data.appending(path: "opencode/worktree/\(id.rawValue.prefix(6))").path)
        }
        roots += model.extraWorktrees
        roots += earlierOwnWorktrees(model)
        var seen = Set<String>()
        let standardized = roots.map { ($0 as NSString).standardizingPath }.filter { seen.insert($0).inserted }
        // A root inside another one adds nothing as a mount (the project itself always stays first).
        let unique = standardized.enumerated().filter { index, root in
            index == 0 || !isInside(root, anyOf: standardized.filter { $0 != root })
        }.map(\.element)
        if create {
            for root in unique.dropFirst() where !FileManager.default.fileExists(atPath: root) {
                try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            }
        }
        return unique
    }

    /// Worktrees earlier versions made beside other projects' (the shared `~/.bellocode/worktrees/<name>` folder, and a
    /// custom worktree parent before 1.0.3 W10): only this project's own, one by one, never the folder, which other
    /// projects share.
    ///
    /// Read from the last scan (R07: the folder may be a large shared one, and this runs on the main actor for every
    /// project at each location lookup). Folders not scanned yet count as none until the scan, which this requests.
    func earlierOwnWorktrees(_ model: ProjectEnvironment) -> [String] {
        let folders = earlierFolders(model)
        if folders.isEmpty { return [] }
        if let scan = earlierWorktreeScan[model.directory], scan.folders == folders { return scan.worktrees }
        requestEarlierWorktreeScan()
        return []
    }

    /// The earlier folders of `model` other than its current worktree folder.
    private func earlierFolders(_ model: ProjectEnvironment) -> [String] {
        let current = (worktreeParent(model.directory) as NSString).standardizingPath
        return earlierWorktreeFolders(model.directory).filter { ($0 as NSString).standardizingPath != current }
    }

    /// Scans every known project's earlier folders off the main actor and keeps the result. Returns the projects whose
    /// earlier worktrees changed.
    @discardableResult
    func refreshEarlierWorktrees() async -> Set<String> {
        let jobs = models.values.map { (directory: $0.directory, folders: earlierFolders($0)) }
        let scanned = await Self.scanEarlierWorktrees(jobs, scanner: earlierWorktreeScanner)
        var changed: Set<String> = []
        for entry in scanned where models[entry.directory] != nil {
            let old = earlierWorktreeScan[entry.directory]
            if old?.worktrees != entry.worktrees { changed.insert(entry.directory) }
            earlierWorktreeScan[entry.directory] = (entry.folders, entry.worktrees)
        }
        earlierWorktreeScan = earlierWorktreeScan.filter { models[$0.key] != nil }
        return changed
    }

    /// A lookup found a project whose earlier folders were not scanned: scan soon (coalesced) and, when that finds
    /// worktrees, write the helper configuration again.
    private func requestEarlierWorktreeScan() {
        guard !earlierScanRequested else { return }
        earlierScanRequested = true
        tasks.set("earlier-worktrees", Task { [weak self] in
            guard let self else { return }
            let changed = await self.refreshEarlierWorktrees()
            self.earlierScanRequested = false
            if !changed.isEmpty { self.scheduleConfigWrite() }
        })
    }

    @concurrent
    nonisolated static func scanEarlierWorktrees(
        _ jobs: [(directory: String, folders: [String])], scanner: @Sendable (String, String) -> [String]
    ) async -> [(directory: String, folders: [String], worktrees: [String])] {
        jobs.map { job in (job.directory, job.folders, job.folders.flatMap { scanner($0, job.directory) }) }
    }

    /// Makes the worktree folders a project container mounts and returns the mounts that cannot be used, off the main
    /// actor (N30).
    @concurrent
    nonisolated static func prepareMounts(_ spec: WorkspaceSpec) async -> [String] {
        if !spec.isShared { await makeFolders(spec.extraMounts) }
        return spec.unmountablePaths()
    }

    /// Creates missing folders, off the main actor (N30).
    @concurrent
    nonisolated static func makeFolders(_ paths: [String]) async {
        for path in paths where !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
    }

    func workspaceSpec(_ model: ProjectEnvironment) -> WorkspaceSpec? {
        switch mode(for: model) {
        case .hostDocker: return nil
        case .sharedWorkspace: return outsideRootsMessage(model) == nil ? sharedSpec() : nil
        case .projectContainer: break
        }
        let dev = devContainerPlan(model)
        // A dev build without a known content tag yet has no spec (never another image in its place).
        guard let image = dev.map({ $0.image ?? devTags[model.directory] }) ?? model.settings.image ?? defaultImage,
              dev?.build != nil || imageRefusal(image) == nil else { return nil }
        // N30: no file system writes here (it runs on the main actor for every configuration write); missing worktree
        // folders are made off it, before the configuration is written and before the container is created.
        let roots = workspaceRoots(model, create: false)
        var spec = WorkspaceSpec(
            projectRoot: model.directory, extraMounts: Array(roots.dropFirst()), userMounts: model.settings.userMounts,
            image: image, network: model.settings.network, resources: model.settings.resources,
            environment: model.settings.environment)
        spec.serviceNetwork = serviceNetwork(model)
        if let dev {
            spec.environment.merge(dev.containerEnv.merging(dev.remoteEnv) { _, remote in remote }) { own, _ in own }
            if let user = dev.remoteUser, !user.isEmpty { spec.user = user }
        }
        if !network.corporate.isEmpty {
            spec.corporateNetwork = network.corporate
            spec.serviceNames = spec.serviceNetwork == nil ? nil : model.services.map(\.name).sorted()
        }
        let caches = model.settings.cacheMounts(imageDeclared: model.record.imageCaches ?? [:])
        spec.cacheMounts = caches.isEmpty ? nil : caches
        if let egress, let (attachment, corporate) = egress.attachment(model.projectKey, model.services.map(\.name).sorted()) {
            spec.egress = attachment
            spec.corporateNetwork = corporate
        }
        return spec
    }

    /// The shell used in the container: bash when the image has it.
    func shell(_ model: ProjectEnvironment) -> String {
        model.record.inventory?.tools.contains("bash") == true ? "/bin/bash" : "/bin/sh"
    }

    /// The helper's configuration for the current state (pure apart from reading models).
    func helperConfig() -> ExecHelperConfig {
        let socket = isEnabled ? activeRuntime.socketPath : ""
        var runtimeBlocked: ExecHelperConfig.Blocked?
        if let runtime, !runtime.isReady {
            runtimeBlocked = .init(message: runtime.userMessage, fix: EnvironmentFix(runtime.fix)?.title)
        } else if runtime == nil {
            runtimeBlocked = nil  // not checked yet: the helper tries and reports what it finds
        }
        var workspaces: [ExecHelperConfig.Workspace] = []
        var sharedModels: [ProjectEnvironment] = []
        // Every project with its ownership roots and the workspace its commands run in (W16): the helper decides the
        // owner with `LocationOwnership`, as the app does, whatever the workspaces' mounts.
        var projects: [ExecHelperConfig.OwnedProject] = []
        for model in models.values.sorted(by: { $0.directory < $1.directory }) {
            let mode = mode(for: model)
            let policy = policyBlock(model).map { ExecHelperConfig.Blocked(message: $0, fix: EnvironmentFix.openSettings.title) }
            let roots = workspaceRoots(model, create: false)
            if mode == .sharedWorkspace, policy == nil, outsideRootsMessage(model) == nil {
                sharedModels.append(model)
                projects.append(ExecHelperConfig.OwnedProject(directory: model.directory, roots: roots, workspace: -1))
                continue
            }
            projects.append(ExecHelperConfig.OwnedProject(directory: model.directory, roots: roots, workspace: workspaces.count))
            if mode == .hostDocker {
                workspaces.append(ExecHelperConfig.Workspace(
                    roots: workspaceRoots(model, create: false), container: "", user: "\(getuid()):\(getgid())", shell: "/bin/sh",
                    blocked: policy ?? model.phase.blocked, mode: .hostDocker, docker: hostDockerAccess(model)))
                continue
            }
            let spec = workspaceSpec(model)
            workspaces.append(ExecHelperConfig.Workspace(
                roots: spec?.workspaceRoots ?? workspaceRoots(model, create: false), container: model.containerName,
                user: spec?.user ?? "\(getuid()):\(getgid())", shell: shell(model),
                blocked: policy ?? model.phase.blocked,
                spec: policy == nil ? spec : nil,
                mountIdentity: model.record.mountIdentity, image: model.image, inventory: model.record.inventory,
                services: model.services.filter { $0.phase != .refused }.map(\.name), mode: mode,
                docker: containerDockerAccess(scope: model.projectKey, spec: spec)))
        }
        // One entry for the shared workspace: every directory inside the code roots (and the shared worktree folders)
        // runs there. A project inside a root that has its own mode keeps its own, longer, root.
        if let first = sharedModels.first {
            for index in projects.indices where projects[index].workspace == -1 { projects[index].workspace = workspaces.count }
            let spec = sharedSpec()
            let blocked = sharedModels.compactMap { $0.phase.blocked }.first ?? (spec == nil ? EnvironmentPhase.noImage.blocked : nil)
            workspaces.append(ExecHelperConfig.Workspace(
                roots: spec?.workspaceRoots ?? codeRootsValidation.roots, container: "bellocode-ws-\(sharedKey)",
                user: spec?.user ?? "\(getuid()):\(getgid())", shell: shell(first), blocked: blocked,
                spec: spec, mountIdentity: first.record.mountIdentity, image: spec?.image, inventory: first.record.inventory,
                mode: .sharedWorkspace, docker: containerDockerAccess(scope: sharedKey, spec: spec)))
        }
        var config = ExecHelperConfig(socket: socket, workspaces: workspaces, runtimeBlocked: runtimeBlocked, mcpServers: imageServerSpecs(),
                                      mcpLogDirectory: configuration?.mcpLogDirectory?.path)
        config.trustedRoots = codeRootsValidation.roots.isEmpty ? nil : codeRootsValidation.roots
        let conflicted = conflictedRoots()
        config.conflictedRoots = conflicted.isEmpty ? nil : conflicted
        config.projects = projects
        return config
    }

    /// Worktree roots of a project that lie inside another project's folder (R3: a custom worktree parent in another
    /// project). `LocationOwnership` refuses a location whose deepest root is one of these; the helper is told so it
    /// refuses the same locations instead of choosing by path length.
    func conflictedRoots() -> [String] {
        let directories = models.keys.map { ($0 as NSString).standardizingPath }
        var conflicted: Set<String> = []
        for model in models.values {
            let own = (model.directory as NSString).standardizingPath
            for root in workspaceRoots(model, create: false).dropFirst() {
                let deepest = directories.filter { root == $0 || root.hasPrefix($0 + "/") }.max { $0.count < $1.count }
                if let deepest, deepest != own { conflicted.insert(root) }
            }
        }
        return conflicted.sorted()
    }

    /// Writes the helper configuration soon (coalesced, serialised). Off the main actor, atomically.
    func scheduleConfigWrite() {
        dockerPolicy.update(imagePolicy)
        guard isEnabled, settingsLoaded, configuration?.execConfigURL != nil else { return }
        _ = enqueueConfigWrite(delay: .milliseconds(30))
    }

    /// Writes now and waits for the attempt (engine start, before the server launches; tests). A failure is in
    /// `helperConfigProblem` and retried.
    public func writeConfigNow() async {
        guard isEnabled, settingsLoaded, configuration?.execConfigURL != nil else { return }
        await enqueueConfigWrite(delay: nil).value
    }

    /// One writer at a time: a new write waits for the one before it, then writes the configuration as it is *then*
    /// (so the last write always carries the newest state). A write not started yet absorbs later requests.
    private func enqueueConfigWrite(delay: Duration?) -> Task<Void, Never> {
        if let queuedWrite { return queuedWrite }
        let previous = writeChain
        let task = Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            self.queuedWrite = nil
            await self.performConfigWrite()
        }
        queuedWrite = task
        writeChain = task
        return task
    }

    /// Writes the requirement (this launch, the new generation), then the configuration with that generation. Success
    /// is recorded only after both are on disk. If the requirement cannot be written the configuration is removed, and
    /// if the configuration cannot be written the newer requirement already refuses it: either way the helper fails
    /// closed. The problem is published and the write retried.
    private func performConfigWrite() async {
        guard let url = configuration?.execConfigURL else { return }
        // Earlier worktrees as they are now (R07), before the configuration lists them and their folders are made.
        await refreshEarlierWorktrees()
        let body = helperConfig()
        // The worktree folders project containers mount (the helper may create a container from this configuration).
        await Self.makeFolders(body.workspaces.compactMap(\.spec).filter { !$0.isShared }.flatMap(\.extraMounts))
        guard body != installedConfig || helperConfigProblem != nil else { return }
        configGeneration += 1
        let generation = configGeneration
        var config = body
        config.epoch = configEpoch
        config.generation = generation
        let requirementURL = ExecHelperConfig.Requirement.url(forConfig: url)
        let sink = fileSink
        var requirementWritten = false
        do {
            try await sink(try ExecHelperConfig.Requirement(epoch: configEpoch, generation: generation).encoded(), requirementURL)
            requirementWritten = true
            try await sink(try config.encoded(), url)
            installedConfig = body
            installedGeneration = generation
            if helperConfigProblem != nil { helperConfigProblem = nil }
        } catch {
            Self.log.error("could not write the helper configuration")
            installedConfig = nil
            if !requirementWritten { await Self.removeFile(url) }
            helperConfigProblem = "BelloCode could not save the command policy for its container helper (\(error.localizedDescription)). Commands are refused until it is saved; retrying."
            let delay = configRetryDelay
            tasks.set("config-retry", Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.scheduleConfigWrite()
            })
        }
    }

    // MARK: Caches

    /// Every cache volume (Settings ▸ Containers ▸ Caches) with sizes.
    public func cacheVolumes() async -> [CacheVolume] {
        guard isEnabled, runtime?.isReady == true else { return [] }
        return (try? await activeRuntime.cacheVolumes()) ?? []
    }

    /// Empties one cache (deletes its volume; it is created again, empty, on next use).
    public func cleanCache(_ name: String) async throws {
        try await activeRuntime.cleanCache(name)
        for model in models.values where model.phase == .ready { refreshImageAndPhase(model) }
    }

    // MARK: Housekeeping

    /// What "Prune BelloCode Resources…" would remove now (listed before anything is removed). Volumes of projects
    /// BelloCode still has are kept, and only images BelloCode itself pulled are candidates.
    public func prunePlan() async throws -> PrunePlan {
        guard isEnabled else { throw EnvironmentBlockedError(message: "Container execution is off in this build.") }
        guard runtime?.isReady == true else { throw EnvironmentBlockedError(message: runtime?.userMessage ?? "Rancher Desktop is not ready.") }
        return try await activeRuntime.prunePlan(keepProjectKeys: Set(models.values.map(\.projectKey)).union(stackProjectKeys).union([sharedKey]),
                                                 pulledImageIDs: pulledImageIDs)
    }

    /// Removes exactly the confirmed items that still qualify. Cannot be undone.
    public func prune(_ plan: PrunePlan) async throws -> PruneResult {
        let result = try await activeRuntime.prune(plan, keepProjectKeys: Set(models.values.map(\.projectKey)).union(stackProjectKeys).union([sharedKey]),
                                                   pulledImageIDs: pulledImageIDs)
        let removedImages = Set(plan.images.filter { result.removed.contains($0.name) }.map(\.id))
        if !removedImages.isEmpty {
            pulledImageIDs.subtract(removedImages)
            try? await store.setPreference(Self.pulledImagesKey, Array(pulledImageIDs).sorted())
        }
        for model in models.values { refreshImageAndPhase(model) }
        return result
    }

    // MARK: Image policy

    /// The policy in force: the administrator's (managed) or the one set in Settings.
    public var imagePolicy: ImagePolicy { managedPolicy?.policy ?? defaults.imagePolicy ?? .open }

    /// The app-wide default image: the administrator's, else Settings'.
    public var defaultImage: String? { managedPolicy?.defaultImage ?? defaults.defaultImage }

    /// Why `image` may not run under the policy, or nil.
    public func imageRefusal(_ image: String) -> String? { imagePolicy.refusal(for: image) }

    /// Re-reads the managed policy (Settings opens, Retry) and re-evaluates every project.
    public func reloadManagedPolicy() {
        let execution = configuration?.managedExecution()
        if execution != managedExecution {
            managedExecution = execution
            recomputeCodeRoots()
            for model in models.values { refreshImageAndPhase(model) }
            scheduleConfigWrite()
        }
        let managed = configuration?.managedPolicy()
        guard managed != managedPolicy else { return }
        managedPolicy = managed
        for model in models.values { refreshImageAndPhase(model) }
        scheduleConfigWrite()
    }

    nonisolated static let pulledImagesKey = "containers.pulledImages"

    /// Remembers an image BelloCode pulled that was not on this Mac (so Prune may remove it once unused).
    func recordPulled(_ image: String) {
        let runtimeRef = activeRuntime
        tasks.set("record-pull-\(image)", Task { [weak self] in
            guard let id = try? await runtimeRef.image(image)?.id, let self else { return }
            self.pulledImageIDs.insert(id)
            try? await self.store.setPreference(Self.pulledImagesKey, Array(self.pulledImageIDs).sorted())
        })
    }

    @concurrent
    nonisolated static func writeFile(_ data: Data, to url: URL) async throws {
        try ExecHelperConfig.writeAtomically(data, to: url)
    }

    @concurrent
    nonisolated static func removeFile(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }

    nonisolated static func describe(_ error: any Error) -> String {
        if let error = error as? WorkspaceError { return error.description }
        if let error = error as? EnvironmentBlockedError { return error.message }
        if let error = error as? ForeignResourceError { return error.description }
        return ContainerError.from(error).description
    }
}

/// A command BelloCode itself would run (setup script, secret exec) cannot run now; `message` says why and what to do.
public struct EnvironmentBlockedError: Error, CustomStringConvertible, Sendable, Equatable {
    public var message: String
    public var description: String { message }
}

/// True when `path` is strictly inside one of `roots`.
private func isInside(_ path: String, anyOf roots: [String]) -> Bool {
    roots.contains { path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
}

/// Aggregates per-layer pull progress into one fraction (thread-safe; fed from the pull's stream).
final class PullAggregator: Sendable {
    private let state = Mutex<[String: (current: Int64, total: Int64)]>([:])
    private let status = Mutex("starting")

    func add(_ message: ProgressMessage) {
        if let id = message.id, let detail = message.progressDetail, let total = detail.total, total > 0 {
            state.withLock { $0[id] = (detail.current ?? 0, total) }
        }
        if let text = message.status { status.withLock { $0 = text } }
    }

    var progress: PullProgress {
        let layers = state.withLock { $0 }
        let total = layers.values.reduce(Int64(0)) { $0 + $1.total }
        let current = layers.values.reduce(Int64(0)) { $0 + min($1.current, $1.total) }
        let fraction = total > 0 ? Double(current) / Double(total) : nil
        let detail = fraction.map { "\(Int($0 * 100)) % of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))" }
            ?? status.withLock { String($0.prefix(60)) }
        return PullProgress(fraction: fraction, detail: detail)
    }
}

import Synchronization

/// How the secret manager's enforced egress plugs into workspace containers (docs/features/secrets.md "Egress"):
/// which attachment and certificate bundle a project's container gets, what must run before it starts (the gateway),
/// and what to do once its services run (join them to the internal network).
@MainActor
public struct EgressHooks {
    /// Scope key (the container's project key, or the shared workspace's) and service names on the internal network.
    public var attachment: @MainActor (String, [String]) -> (EgressAttachment, CorporateNetwork?)?
    public var preflight: @Sendable (WorkspaceSpec) async throws -> Void
    public var servicesStarted: @MainActor (ProjectEnvironment) -> Void
    /// The filtered Docker endpoint started after gateways were made: they are refreshed to relay it.
    public var dockerEndpointStarted: @MainActor () -> Void

    public init(attachment: @escaping @MainActor (String, [String]) -> (EgressAttachment, CorporateNetwork?)?,
                preflight: @escaping @Sendable (WorkspaceSpec) async throws -> Void,
                servicesStarted: @escaping @MainActor (ProjectEnvironment) -> Void,
                dockerEndpointStarted: @escaping @MainActor () -> Void = {}) {
        self.attachment = attachment
        self.preflight = preflight
        self.servicesStarted = servicesStarted
        self.dockerEndpointStarted = dockerEndpointStarted
    }
}
