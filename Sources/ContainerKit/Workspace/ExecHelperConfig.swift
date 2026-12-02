import Foundation

/// What `bellocode-exec` reads at start (path in `BELLOCODE_EXEC_CONFIG`). Written atomically by the app whenever a
/// project's environment changes; read on every command, so a fix (Rancher started, image chosen) applies to the next
/// command without restarting anything. Holds no secrets (non-secret environment values only).
public struct ExecHelperConfig: Codable, Sendable, Equatable {
    public static let currentVersion = 5

    /// Why commands in a workspace cannot run now, and the fix the user sees in the app.
    public struct Blocked: Codable, Sendable, Equatable {
        public var message: String
        /// The button in the app's banner ("Start Rancher Desktop", "Choose an image", "Sign in to the registry").
        public var fix: String?
        public init(message: String, fix: String? = nil) {
            self.message = message
            self.fix = fix
        }
    }

    /// How commands reach BelloCode's filtered Docker endpoint (`DockerFilterProxy`).
    public struct DockerAccess: Codable, Sendable, Equatable {
        /// `DOCKER_HOST` for commands: `tcp://host.docker.internal:<port>/<token>` in a container,
        /// `tcp://127.0.0.1:<port>/<token>` on the Mac (host docker-only mode).
        public var host: String
        /// Host docker-only mode: Rancher Desktop's `docker` by absolute path (never looked up on PATH).
        public var binary: String?
        /// Host docker-only mode: BelloCode's own `DOCKER_CONFIG` (no credential helpers, only Rancher's plugins).
        public var configDirectory: String?

        public init(host: String, binary: String? = nil, configDirectory: String? = nil) {
            self.host = host
            self.binary = binary
            self.configDirectory = configDirectory
        }

        /// Variables set for every command that may use docker (the legacy builder: BuildKit's gRPC is not proxied).
        public var environment: [String: String] {
            var values = ["DOCKER_HOST": host, "DOCKER_BUILDKIT": "0", "COMPOSE_BAKE": "false"]
            if let configDirectory { values["DOCKER_CONFIG"] = configDirectory }
            return values
        }
    }

    public struct Workspace: Codable, Sendable, Equatable {
        /// Host paths commands may run in, visible in the container at the same path (project root first, then its
        /// worktree folders).
        public var roots: [String]
        /// The container's name (`WorkspaceSpec.containerName`).
        public var container: String
        /// The configured user, for display only. Commands never run as it: the helper execs as the numeric uid:gid the
        /// container was created with (`WorkspaceManager.execTarget`), since Docker resolves a name from the container's
        /// own /etc/passwd at each exec.
        public var user: String?
        /// Shell inside the container, e.g. `/bin/sh`.
        public var shell: String
        /// Set when the app knows commands cannot run (no image, pull failed, runtime down): the helper reports it.
        public var blocked: Blocked?
        /// The full setting, so the helper can create or start the container on first use (it never pulls).
        public var spec: WorkspaceSpec?
        /// What the image offers, for the agent's guidance (the plugin reads it); nil until the container first ran.
        public var image: String?
        public var inventory: ContainerProbes.ToolInventory?
        /// `spec.mountIdentity()` when the app last ensured the container; a different value now means a mounted folder
        /// was replaced, and the helper recreates the container before running the command.
        public var mountIdentity: String?
        /// The project's services (names): `bellocode-exec --service NAME` opens a shell in one of them.
        public var services: [String]?
        /// Where commands run (nil: a container, as before execution modes).
        public var mode: ExecutionMode?
        /// The filtered Docker endpoint for this workspace, when it runs.
        public var docker: DockerAccess?

        public init(roots: [String], container: String, user: String? = nil, shell: String = "/bin/sh", blocked: Blocked? = nil,
                    spec: WorkspaceSpec? = nil, mountIdentity: String? = nil, image: String? = nil,
                    inventory: ContainerProbes.ToolInventory? = nil, services: [String]? = nil, mode: ExecutionMode? = nil,
                    docker: DockerAccess? = nil) {
            self.mode = mode
            self.docker = docker
            self.services = services
            self.mountIdentity = mountIdentity
            self.image = image
            self.inventory = inventory
            self.roots = roots
            self.container = container
            self.user = user
            self.shell = shell
            self.blocked = blocked
            self.spec = spec
        }

        public func contains(_ path: String) -> Bool {
            roots.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }

        /// `path` as it is mounted in the container: itself when a root contains it as spelled, otherwise translated
        /// from its canonical form to the spelling of the deepest root containing it canonically. nil: no root does.
        public func mounted(_ path: String) -> String? {
            if contains(path) { return path }
            let real = LocationOwnership.canonical(path)
            let inside = roots.compactMap { root -> (String, String)? in
                let canonical = LocationOwnership.canonical(root)
                return real == canonical || real.hasPrefix(canonical == "/" ? "/" : canonical + "/") ? (root, canonical) : nil
            }.max { $0.1.count < $1.1.count }
            return inside.map { $0.0 + real.dropFirst($0.1.count) }
        }
    }

    /// A project the app knows, with the roots that claim locations for it (its folder first, then its worktree
    /// folders, as the app's ownership uses them) and the index in `workspaces` of the workspace its commands run in
    /// (1.0.3 W16).
    public struct OwnedProject: Codable, Sendable, Equatable {
        public var directory: String
        public var roots: [String]
        public var workspace: Int
        public init(directory: String, roots: [String], workspace: Int) {
            self.directory = directory
            self.roots = roots
            self.workspace = workspace
        }
    }

    public var version: Int
    public var socket: String
    public var workspaces: [Workspace]
    /// When the whole runtime is unusable (not running, containerd), every command reports this.
    public var runtimeBlocked: Blocked?
    /// The app launch that wrote this file and its write generation (S4): the helper runs a command only when they
    /// match the app's `Requirement` (same launch, generation at least the required one).
    public var epoch: String?
    public var generation: Int?
    /// The developer's code roots (canonical): the policy layer treats paths inside them as in scope (`TrustedRoots`).
    public var trustedRoots: [String]?
    /// Global image-based MCP servers (`bellocode-exec --stdio --mcp <id>`), by id. Secret variable names only.
    public var mcpServers: [ImageMCPSpec]?
    /// Where the helper keeps the last part of each image server's error output (`<id>.log`, bounded).
    public var mcpLogDirectory: String?
    /// Worktree roots of one project that lie inside another project's folder (1.0.3 R3). The app refuses to attribute a
    /// location whose deepest root is one of these (both projects claim it), so the helper refuses it too: the two never
    /// pick different projects for one folder.
    public var conflictedRoots: [String]?
    /// Every project the app knows (1.0.3 W16). When present, the helper decides which project owns a directory with
    /// `LocationOwnership`, exactly as the app does, and runs the command in that project's workspace; a directory the
    /// app would refuse is refused. Only a directory no project claims falls back to the shared workspace's roots.
    public var projects: [OwnedProject]?

    public init(socket: String, workspaces: [Workspace], runtimeBlocked: Blocked? = nil, epoch: String? = nil, generation: Int? = nil,
                mcpServers: [ImageMCPSpec]? = nil, mcpLogDirectory: String? = nil) {
        version = Self.currentVersion
        self.socket = socket
        self.workspaces = workspaces
        self.runtimeBlocked = runtimeBlocked
        self.epoch = epoch
        self.generation = generation
        self.mcpServers = mcpServers
        self.mcpLogDirectory = mcpLogDirectory
    }

    enum CodingKeys: String, CodingKey { case version, socket, workspaces, runtimeBlocked, epoch, generation, mcpServers, mcpLogDirectory, trustedRoots, conflictedRoots, projects }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        socket = try c.decode(String.self, forKey: .socket)
        workspaces = try c.decode([Workspace].self, forKey: .workspaces)
        runtimeBlocked = try c.decodeIfPresent(Blocked.self, forKey: .runtimeBlocked)
        epoch = try c.decodeIfPresent(String.self, forKey: .epoch)
        generation = try c.decodeIfPresent(Int.self, forKey: .generation)
        trustedRoots = try c.decodeIfPresent([String].self, forKey: .trustedRoots)
        mcpServers = try c.decodeIfPresent([ImageMCPSpec].self, forKey: .mcpServers)
        mcpLogDirectory = try c.decodeIfPresent(String.self, forKey: .mcpLogDirectory)
        conflictedRoots = try c.decodeIfPresent([String].self, forKey: .conflictedRoots)
        projects = try c.decodeIfPresent([OwnedProject].self, forKey: .projects)
    }

    /// What the app requires of the installed configuration (S4 in docs/reviews/deep-review-1.md): written *before*
    /// each configuration with that configuration's generation, so a configuration write that failed, was overtaken or
    /// is left from an earlier launch never authorises a command. Kept next to the configuration
    /// (`bellocode-exec.required`).
    public struct Requirement: Codable, Sendable, Equatable {
        public var epoch: String
        public var generation: Int

        public init(epoch: String, generation: Int) {
            self.epoch = epoch
            self.generation = generation
        }

        public static func url(forConfig config: URL) -> URL {
            config.deletingPathExtension().appendingPathExtension("required")
        }

        public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    }

    /// The message the helper reports instead of running, or nil when this configuration may authorise commands.
    public func refusal(requirement: Requirement?) -> String? {
        let pending = "BelloCode has not finished saving the current command policy for this launch (or could not save it), so nothing ran under an older one. Retry in a moment; if this persists, open Settings ▸ Containers."
        guard let requirement, let epoch, let generation else { return pending }
        guard epoch == requirement.epoch, generation >= requirement.generation else { return pending }
        return nil
    }

    /// The configuration's encoded form (sorted keys), as written to disk.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(self)
    }

    /// Writes `data` atomically with mode 0600, creating the folder (0700) if needed.
    public static func writeAtomically(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The workspace for a working directory, or nil: no workspace, or one the app would refuse (`decide`).
    public func workspace(for directory: String) -> Workspace? {
        if case .run(let workspace, _) = decide(directory: directory) { workspace } else { nil }
    }

    /// The workspace for a working directory and that directory as it is mounted in the container (the process's
    /// current directory is a resolved path, `/private/var/…`, while roots are kept as the user opened them). nil
    /// when nothing may run there (`decide`).
    public func resolve(directory: String) -> (workspace: Workspace, directory: String)? {
        if case .run(let workspace, let mounted) = decide(directory: directory) { (workspace, mounted) } else { nil }
    }

    /// Nothing may run in `directory` because more than one project claims it (the helper says so instead of "not in
    /// a project").
    public func isAmbiguous(directory: String) -> Bool {
        if case .ambiguous = decide(directory: directory) { true } else { false }
    }

    /// Where a command in a directory runs.
    public enum Decision: Equatable {
        /// In this workspace, at the directory as it is mounted there.
        case run(Workspace, directory: String)
        /// More than one project claims it: refused.
        case ambiguous
        /// No project or workspace claims it: refused.
        case none
    }

    /// The one decision for a directory. With `projects` (1.0.3 W16): the project `LocationOwnership` gives it, as the
    /// app decides from the same roots (canonically, so every spelling of a folder gets one answer), runs it in that
    /// project's workspace; a claimed directory no single project owns is refused; a directory no project claims runs
    /// only in the shared workspace, inside its roots. Without `projects` (a configuration from an earlier version):
    /// the longest workspace root, refusing any ambiguity found for the given or the resolved spelling.
    public func decide(directory: String) -> Decision {
        let path = (directory as NSString).standardizingPath
        guard let projects else { return legacyDecision(path) }
        let owned = projects.map { LocationOwnership.Project(directory: $0.directory, roots: $0.roots) }
        if let claim = LocationOwnership.claim(path, projects: owned) {
            guard let owner = LocationOwnership.owner(claim), let project = projects.first(where: { $0.directory == owner }),
                  workspaces.indices.contains(project.workspace)
            else { return .ambiguous }
            let workspace = workspaces[project.workspace]
            return workspace.mounted(path).map { .run(workspace, directory: $0) } ?? .none
        }
        let shared = workspaces.filter { $0.mode == .sharedWorkspace }
        guard shared.count == 1, let mounted = shared[0].mounted(path) else { return .none }
        return .run(shared[0], directory: mounted)
    }

    private func legacyDecision(_ path: String) -> Decision {
        let resolved = (path as NSString).resolvingSymlinksInPath
        let plain = match(path, resolvingRoots: false), physical = match(resolved, resolvingRoots: true)
        if case .ambiguous = plain { return .ambiguous }
        if case .ambiguous = physical { return .ambiguous }
        if case .one(let workspace, _) = plain { return .run(workspace, directory: path) }
        guard case .one(let workspace, let root) = physical else { return .none }
        let real = (root as NSString).resolvingSymlinksInPath
        return .run(workspace, directory: root + resolved.dropFirst(real.count))
    }

    private enum Match {
        case none
        case ambiguous
        case one(Workspace, root: String)
    }

    /// The workspace whose root containing `path` is the longest; two different workspaces at that length are
    /// ambiguous, and so is a path inside a conflicted root (another project's folder contains it, R3) unless a
    /// workspace root deeper than that conflicted root contains it (a project opened inside it owns it explicitly).
    /// The conflicted roots are checked on their own, not only among the workspace roots: the shared workspace's
    /// roots omit folders a code root already covers, so a conflicted worktree root there is never a workspace root
    /// and the containing project's shorter root would otherwise win (B2).
    /// `resolvingRoots`: compare with each root's resolved form (the root itself is returned).
    private func match(_ path: String, resolvingRoots: Bool) -> Match {
        let conflicted = Set((conflictedRoots ?? []).map { ($0 as NSString).standardizingPath })
        func contains(_ root: String) -> (Bool, Int) {
            let compared = resolvingRoots ? (root as NSString).resolvingSymlinksInPath : root
            return (path == compared || path.hasPrefix(compared.hasSuffix("/") ? compared : compared + "/"), compared.count)
        }
        let deepestConflict = conflicted.compactMap { root -> Int? in
            let (inside, length) = contains(root)
            return inside ? length : nil
        }.max()
        var best: [(workspace: Workspace, root: String)] = []
        var length = -1
        for workspace in workspaces {
            for root in workspace.roots {
                let (inside, rootLength) = contains(root)
                guard inside else { continue }
                if rootLength > length {
                    length = rootLength
                    best = [(workspace, root)]
                } else if rootLength == length, !best.contains(where: { $0.workspace == workspace }) {
                    best.append((workspace, root))
                }
            }
        }
        if best.contains(where: { conflicted.contains(($0.root as NSString).standardizingPath) }) { return .ambiguous }
        if let deepestConflict, deepestConflict >= length { return .ambiguous }
        switch best.count {
        case 0: return .none
        case 1: return .one(best[0].workspace, root: best[0].root)
        default: return .ambiguous
        }
    }

    /// Writes the file atomically with mode 0600 (no partial file is ever read by a running helper).
    public func write(to url: URL) throws {
        try Self.writeAtomically(try encoded(), to: url)
    }

    /// Host variables that describe the Mac, not the container, or that belong to opencode or BelloCode. Everything
    /// else in the command's environment (TERM, LANG, session variables set through opencode) is passed to the exec.
    public static let hostOnlyNames: Set<String> = [
        "PATH", "HOME", "TMPDIR", "SHELL", "USER", "LOGNAME", "PWD", "OLDPWD", "SHLVL", "_", "SSH_AUTH_SOCK",
        "COMMAND_MODE", "MallocNanoZone", "LaunchInstanceID", "SECURITYSESSIONID", "XPC_FLAGS", "XPC_SERVICE_NAME",
        "BELLOCODE_EXEC_CONFIG", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "OPENCODE_CLIENT",
        // The Mac's docker settings never reach a command: BelloCode sets its own filtered endpoint.
        "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG", "DOCKER_CERT_PATH", "DOCKER_TLS_VERIFY", "DOCKER_TLS",
        "DOCKER_BUILDKIT", "COMPOSE_BAKE",
        // The Mac's certificate and proxy settings (opencode's): containers get their own at creation (CorporateNetwork),
        // which a host path or a Mac-loopback proxy here would override.
        "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE", "PIP_CERT", "GIT_SSL_CAINFO", "CURL_CA_BUNDLE",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "no_proxy", "all_proxy",
    ]
    public static let hostOnlyPrefixes = ["XDG_", "__CF", "DYLD_", "OPENCODE_PASSWORD", "OPENCODE_SERVER", "OPENCODE_DISABLE",
                                          "OPENCODE_CONFIG", "OPENCODE_PTY", "OPENCODE_EXPERIMENTAL", "BUN_", "Apple_",
                                          "LC_TERMINAL", "BELLOCODE_",
                                          // Host git policy (hooks off for host git) must not leak into the container's git.
                                          "GIT_CONFIG_"]

    public static func forwardedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { name, _ in
            !hostOnlyNames.contains(name) && !hostOnlyPrefixes.contains { name.hasPrefix($0) }
        }
    }
}
