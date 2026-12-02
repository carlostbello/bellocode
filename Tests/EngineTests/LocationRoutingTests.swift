import BelloCore
import ContainerKit
import Foundation
import Synchronization
import Testing

@testable import Engine

/// 1.0.3 W10 (V09 follow-up): every location→project decision for containers and commands goes through repository
/// ownership. Two real repositories share a custom worktree parent: each worktree belongs to the project whose
/// repository it checks out, whatever the folder names or path lengths, and a folder there that is nobody's checkout
/// is refused rather than given to either project.
@MainActor
@Suite("Container routing by repository", .serialized, .timeLimit(.minutes(3)))
struct LocationRoutingTests {
    struct Repos {
        let fixture: MCPServiceFixture
        let other: String
        let shared: String
        let projectWorktree: String
        let otherWorktree: String
        let notes: String
    }

    /// The fixture's project (the longer folder name) and a second project, both real repositories, with one worktree
    /// each in the same custom worktree parent and a plain folder beside them.
    func makeRepos() async throws -> Repos {
        let fixture = try await MCPServiceFixture()
        let shared = fixture.base + "/shared"
        fixture.service.worktreeParent = { _ in shared }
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
        try FileManager.default.createDirectory(atPath: otherWorktree + "/src", withIntermediateDirectories: true)
        let notes = shared + "/notes"
        try FileManager.default.createDirectory(atPath: notes, withIntermediateDirectories: true)
        _ = fixture.service.environment(for: fixture.project)
        _ = fixture.service.environment(for: other)
        return Repos(fixture: fixture, other: other, shared: shared, projectWorktree: projectWorktree, otherWorktree: otherWorktree, notes: notes)
    }

    @Test func eachWorktreeRoutesToTheProjectWhoseRepositoryItChecksOut() async throws {
        let repos = try await makeRepos()
        defer { repos.fixture.stop() }
        let service = repos.fixture.service
        #expect(service.project(containing: repos.projectWorktree)?.directory == repos.fixture.project)
        #expect(service.project(containing: repos.otherWorktree + "/src")?.directory == repos.other,
                "not the project with the longer folder name")
        #expect(service.environment(for: repos.otherWorktree).directory == repos.other)
        #expect(service.policyRoots(for: repos.otherWorktree).first == repos.other)
        // Project folders are unchanged.
        #expect(service.project(containing: repos.fixture.project + "/src")?.directory == repos.fixture.project)
    }

    @Test func aFolderNoSingleProjectOwnsIsRefusedNotGuessed() async throws {
        let repos = try await makeRepos()
        defer { repos.fixture.stop() }
        let service = repos.fixture.service
        let projects = service.environments.map(\.directory)
        #expect(service.project(containing: repos.notes) == nil)
        guard case .ambiguous = service.owner(of: repos.notes) else {
            Issue.record("a plain folder in the shared parent is nobody's")
            return
        }
        // It never becomes a workspace of its own (the helper would run it in a new container).
        _ = service.environment(for: repos.notes)
        #expect(service.environments.map(\.directory) == projects)
        #expect(!service.helperConfig().workspaces.contains { $0.roots.first == repos.notes })
        // Commands BelloCode runs for it are refused with the reason.
        do {
            _ = try await service.readyContainer(repos.notes)
            Issue.record("a command for an ambiguous location ran")
        } catch let error as EnvironmentBlockedError {
            #expect(error.message.contains("more than one project"))
        }
        // The global MCP servers are not registered there for either project.
        service.projectInUse(repos.notes)
        #expect(!service.projectsInUse.contains(repos.notes))
    }

    /// The helper's own decision: both projects claim the shared folder as a root, so the helper decides as the app
    /// does (`LocationOwnership`, 1.0.3 W16): each worktree runs in the container of the project whose repository it
    /// checks out, never whichever sorts first, and the folder that is nobody's checkout is refused as ambiguous.
    @Test func theHelperRefusesTheSharedFolderInsteadOfPickingAContainer() async throws {
        let repos = try await makeRepos()
        defer { repos.fixture.stop() }
        let config = repos.fixture.service.helperConfig()
        #expect(config.workspaces.filter { $0.contains(repos.otherWorktree) }.count == 2, "both claim the shared folder")
        #expect(config.resolve(directory: repos.otherWorktree + "/src")?.workspace.roots.first == repos.other)
        #expect(config.resolve(directory: repos.projectWorktree)?.workspace.roots.first == repos.fixture.project)
        #expect(config.resolve(directory: repos.notes) == nil)
        #expect(config.isAmbiguous(directory: repos.notes))
        #expect(config.resolve(directory: repos.other)?.workspace.roots.first == repos.other)
    }
}

/// 1.0.3 W13 (Astra R3): project A's custom worktree parent is inside project B's folder, and A has a linked checkout
/// there. B's folder contains it directly and A's deeper worktree root contains it too. The app used to choose B (the
/// folder) while the helper chose A (the longest root), so B's MCP servers and environment could serve A's checkout.
/// Both now refuse the conflicting claim; everything else in both projects still routes as before.
@MainActor
@Suite("Conflicting worktree claims", .serialized, .timeLimit(.minutes(3)))
struct ConflictingWorktreeClaimTests {
    @Test func theAppAndTheHelperRefuseAWorktreeTwoProjectsClaim() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let project = fixture.project, other = fixture.base + "/web"
        let nested = other + "/wt"
        service.worktreeParent = { $0 == project ? nested : fixture.base + "/elsewhere/" + ($0 as NSString).lastPathComponent }
        try FileManager.default.createDirectory(atPath: other + "/src", withIntermediateDirectories: true)
        func git(_ arguments: String..., in directory: String) async throws {
            _ = try await TempRepo.testRunner.run(arguments, in: directory)
        }
        for repository in [project, other] {
            try Data("x\n".utf8).write(to: URL(filePath: repository + "/README.md"))
            try await git("init", "-q", "-b", "main", in: repository)
            try await git("add", "-A", in: repository)
            try await git("commit", "-q", "-m", "initial", in: repository)
        }
        let checkout = nested + "/feature"
        try await git("worktree", "add", "-q", "-b", "feature", checkout, in: project)
        _ = service.environment(for: project)
        _ = service.environment(for: other)

        // The app: neither project owns it (it is not attributed by folder alone).
        #expect(service.project(containing: checkout) == nil)
        guard case .ambiguous = service.owner(of: checkout + "/README.md") else {
            Issue.record("two projects claim the checkout: refused, never B's by folder")
            return
        }
        #expect(await LocationOwnership.owners([try #require(service.ownershipClaim(checkout))]).isEmpty, "no project MCP servers there")
        // The helper, from the configuration the same service generates, decides the same.
        let config = service.helperConfig()
        #expect(config.conflictedRoots == [nested])
        #expect(config.resolve(directory: checkout) == nil)
        #expect(config.isAmbiguous(directory: checkout + "/sub"))
        // Each project's own folder still routes to it, in the app and in the helper.
        #expect(service.project(containing: other + "/src")?.directory == other)
        #expect(config.resolve(directory: other + "/src")?.workspace.roots.first == other)
        #expect(service.project(containing: project)?.directory == project)
        #expect(config.resolve(directory: project)?.workspace.roots.first == project)
        // B2: the real helper, from the configuration the service installs, refuses a command there.
        await service.writeConfigNow()
        let run = try ExecHelperRun(config: fixture.base + "/exec.json", directory: checkout)
        #expect(run.status == 126 && run.stderr.contains("more than one project"), "\(run.status) \(run.stderr)")
        #expect(!run.ran)
    }
}

/// 1.0.3 B2 (Astra V09/R3 follow-up): project A uses the shared workspace and its custom worktree folder is inside
/// project B, which has its own project container; both are under the code root. The shared workspace's mounts omit A's
/// worktree folder (the code root covers it), so the helper used to see only B's project root around A's checkout and
/// ran commands there in B's container while the app refused the checkout. The helper now refuses any path inside a
/// conflicted root unless a deeper root claims it: a project opened inside that folder keeps its own container.
@MainActor
@Suite("Conflicting worktree claims in mixed execution modes", .serialized, .timeLimit(.minutes(3)))
struct MixedModeConflictTests {
    @Test func aSharedProjectsWorktreeInsideAProjectContainerProjectIsRefusedByAppAndHelper() async throws {
        // A scratch folder whose path is already canonical, as a person's code root is (the temporary folders are under
        // `/var` → `/private/var`, spelled differently by the code roots and the workspace roots), and that code roots
        // accept (not in ~/Library). Removed at the end, after the service's last configuration write; the helper's
        // configuration and the other projects' worktree folders are in the temporary folder.
        let base = NSHomeDirectory() + "/.bellocode-test-b2-\(UUID().uuidString.prefix(8))"
        let scratch = NSTemporaryDirectory() + "bc-b2-\(UUID().uuidString.prefix(8))"
        defer {
            try? FileManager.default.removeItem(atPath: scratch)
            try? FileManager.default.removeItem(atPath: base)
        }
        let codeRoot = base + "/Repos", projectA = codeRoot + "/a", projectB = codeRoot + "/b"
        let nested = projectB + "/wt", deeper = nested + "/own"
        for path in [projectA, projectB + "/src", deeper] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        let runtime = FakeWorkspaceRuntime()
        runtime.state.withLock { $0.images = ["default:1", "own:1"] }
        let configuration = ContainerConfiguration(
            helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
            execConfigURL: URL(filePath: scratch + "/exec.json"), opencodeDataDirectory: nil, runtime: runtime, registryVault: InMemorySecretVault())
        let store = try ProjectionStore(location: .inMemory)
        try await store.setPreference(EnvironmentDefaults.preferenceKey, EnvironmentDefaults(defaultImage: "default:1"))
        let service = EnvironmentService(configuration: configuration, store: store)
        service.worktreeParent = { $0 == projectA ? nested : scratch + "/elsewhere/" + ($0 as NSString).lastPathComponent }
        await service.start()
        var failure: (any Error)?
        do {
            try await checkMixedModes(service, base: base, scratch: scratch)
        } catch {
            failure = error
        }
        service.stop()
        await service.lastConfigWrite?.value
        try? FileManager.default.removeItem(atPath: base)
        #expect(!FileManager.default.fileExists(atPath: base), "nothing is left in the home folder")
        if let failure { throw failure }
    }

    private func checkMixedModes(_ service: EnvironmentService, base: String, scratch: String) async throws {
        let codeRoot = base + "/Repos", projectA = codeRoot + "/a", projectB = codeRoot + "/b"
        let nested = projectB + "/wt", deeper = nested + "/own"
        await service.setCodeRoots([codeRoot])
        let runner = GitRunner(environment: TempRepo.testRunner.environment, writableRoots: [base])
        func git(_ arguments: String..., in directory: String) async throws {
            _ = try await runner.run(arguments, in: directory)
        }
        for repository in [projectA, projectB] {
            try Data("x\n".utf8).write(to: URL(filePath: repository + "/README.md"))
            try await git("init", "-q", "-b", "main", in: repository)
            try await git("add", "-A", in: repository)
            try await git("commit", "-q", "-m", "initial", in: repository)
        }
        let checkout = nested + "/feature"
        try await git("worktree", "add", "-q", "-b", "feature", checkout, in: projectA)
        let items = [projectA, projectB, deeper].map { ProjectItem(entry: ProjectEntry(directory: $0, sortOrder: 0, added: .now), project: nil) }
        service.projectsChanged(items)
        var own = ProjectEnvironmentSettings(image: "own:1")
        own.executionMode = .projectContainer
        await service.update(projectB, settings: own)
        await service.update(deeper, settings: own)
        #expect(service.mode(forDirectory: projectA) == .sharedWorkspace)
        #expect(service.mode(forDirectory: projectB) == .projectContainer)
        #expect(service.mode(forDirectory: deeper) == .projectContainer)
        #expect(service.codeRootsValidation.roots == [codeRoot])

        // The app refuses the checkout.
        #expect(service.project(containing: checkout) == nil)
        guard case .ambiguous = service.owner(of: checkout + "/README.md") else {
            Issue.record("two projects claim the checkout: refused, never B's by folder")
            return
        }
        // The installed configuration: A's worktree folder is conflicted but is no workspace root (the code root covers
        // it in the shared workspace), so B's project root is the deepest workspace root around the checkout.
        await service.writeConfigNow()
        let config = try JSONDecoder().decode(ExecHelperConfig.self, from: Data(contentsOf: URL(filePath: scratch + "/exec.json")))
        #expect(config.runtimeBlocked == nil)
        #expect(config.conflictedRoots == [nested])
        #expect(!config.workspaces.contains { $0.roots.contains(nested) }, "the shared workspace omits the covered folder")
        #expect(config.resolve(directory: checkout) == nil, "not B's container")
        #expect(config.resolve(directory: checkout + "/src") == nil)
        #expect(config.isAmbiguous(directory: checkout))
        let run = try ExecHelperRun(config: scratch + "/exec.json", directory: checkout)
        #expect(run.status == 126 && run.stderr.contains("more than one project"), "\(run.status) \(run.stderr)")
        #expect(!run.ran, "nothing ran in B's container")

        // Explicitly deeper ownership is kept: a project opened inside that folder owns it in the app and the helper.
        #expect(service.project(containing: deeper + "/x")?.directory == deeper)
        #expect(config.resolve(directory: deeper + "/x")?.workspace.container == WorkspaceSpec.containerName(for: deeper))
        // Everything else routes as before.
        #expect(service.project(containing: projectB + "/src")?.directory == projectB)
        #expect(config.resolve(directory: projectB + "/src")?.workspace.container == WorkspaceSpec.containerName(for: projectB))
        #expect(config.resolve(directory: projectA)?.workspace.container == WorkspaceSpec.sharedContainerName)
    }
}

/// 1.0.3 W16 (Astra's B2 re-check): the helper decides which project owns a directory with the app's own function
/// (`LocationOwnership`, from the project roots the app writes into its configuration), canonically, so the two agree
/// for every spelling of a folder. (a) A project's configured worktree folder inside another project is a symbolic link:
/// the checkout's physical path is refused by both, not given to the outer project's container. (b) A shared-workspace
/// project nested inside a project-container project: its folder runs in the shared workspace in the helper too, never
/// in the outer project's container with its home volume. Both through the real `bellocode-exec`, in shared and
/// per-project modes.
@MainActor
@Suite("The app and the helper decide ownership alike", .serialized, .timeLimit(.minutes(3)))
struct HelperOwnershipParityTests {
    @Test(arguments: [ExecutionMode.sharedWorkspace, .projectContainer])
    func aCheckoutInASymlinkedWorktreeFolderInsideAnotherProjectIsRefusedForEverySpelling(_ modeA: ExecutionMode) async throws {
        try await withService { service, base, scratch in
            let codeRoot = base + "/Repos", projectA = codeRoot + "/a", projectB = codeRoot + "/b"
            let physical = projectB + "/real-wt", nested = projectB + "/wt"
            for path in [projectA, physical] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
            try FileManager.default.createSymbolicLink(atPath: nested, withDestinationPath: physical)
            service.worktreeParent = { $0 == projectA ? nested : scratch + "/elsewhere/" + ($0 as NSString).lastPathComponent }
            await service.setCodeRoots([codeRoot])
            try await Self.makeRepositories([projectA, projectB], base: base)
            try await Self.git(["worktree", "add", "-q", "-b", "feature", nested + "/feature", ], in: projectA, base: base)
            service.projectsChanged([projectA, projectB].map { ProjectItem(entry: ProjectEntry(directory: $0, sortOrder: 0, added: .now), project: nil) })
            await service.update(projectA, settings: Self.settings(modeA))
            await service.update(projectB, settings: Self.settings(.projectContainer))
            #expect(service.mode(forDirectory: projectA) == modeA)

            for spelling in [nested + "/feature", physical + "/feature"] {
                guard case .ambiguous = service.owner(of: spelling + "/README.md") else {
                    Issue.record("the app refuses \(spelling): two projects claim it")
                    continue
                }
            }
            let config = try await Self.installedConfig(service, scratch: scratch)
            for spelling in [nested + "/feature", physical + "/feature", physical + "/feature/sub"] {
                #expect(config.resolve(directory: spelling) == nil, "\(spelling): not B's container")
                #expect(config.isAmbiguous(directory: spelling), "\(spelling)")
            }
            // The process's current directory is the physical path whatever spelling it was started with.
            let run = try ExecHelperRun(config: scratch + "/exec.json", directory: nested + "/feature")
            #expect(run.status == 126 && run.stderr.contains("more than one project"), "\(run.status) \(run.stderr)")
            #expect(!run.ran)
            // B's own folder still runs in B's container.
            let own = try ExecHelperRun(config: scratch + "/exec.json", directory: projectB)
            #expect(own.status == 125 && own.stderr.contains(Self.route(WorkspaceSpec.containerName(for: projectB))), "\(own.stderr)")
        }
    }

    @Test(arguments: [ExecutionMode.sharedWorkspace, .projectContainer])
    func aProjectNestedInAProjectContainerProjectRunsInItsOwnWorkspace(_ modeInner: ExecutionMode) async throws {
        try await withService { service, base, scratch in
            let codeRoot = base + "/Repos", outer = codeRoot + "/o", inner = outer + "/inner"
            try FileManager.default.createDirectory(atPath: inner + "/src", withIntermediateDirectories: true)
            service.worktreeParent = { scratch + "/elsewhere/" + ($0 as NSString).lastPathComponent }
            await service.setCodeRoots([codeRoot])
            service.projectsChanged([outer, inner].map { ProjectItem(entry: ProjectEntry(directory: $0, sortOrder: 0, added: .now), project: nil) })
            await service.update(outer, settings: Self.settings(.projectContainer))
            await service.update(inner, settings: Self.settings(modeInner))
            #expect(service.mode(forDirectory: inner) == modeInner)
            #expect(service.project(containing: inner + "/src")?.directory == inner, "the app gives it to the inner project")

            let expected = modeInner == .sharedWorkspace ? WorkspaceSpec.sharedContainerName : WorkspaceSpec.containerName(for: inner)
            let config = try await Self.installedConfig(service, scratch: scratch)
            #expect(config.resolve(directory: inner + "/src")?.workspace.container == expected)
            let run = try ExecHelperRun(config: scratch + "/exec.json", directory: inner + "/src")
            #expect(run.status == 125 && run.stderr.contains(Self.route(expected)), "\(run.status) \(run.stderr)")
            #expect(!run.stderr.contains(Self.route(WorkspaceSpec.containerName(for: outer))), "never the outer project's container")
            // The outer project's own folder still runs in its container.
            let own = try ExecHelperRun(config: scratch + "/exec.json", directory: outer)
            #expect(own.stderr.contains(Self.route(WorkspaceSpec.containerName(for: outer))), "\(own.stderr)")
        }
    }

    /// W17 (Astra's final re-check): project A's earlier custom worktree folder is inside project B, and A's checkout
    /// there was made by an earlier version (A's own, found only by the earlier-worktree scan). Git then converts its
    /// links to relative ones (`git worktree repair --relative-paths`). The scan must still find it, so A's claim stays:
    /// the app and the real helper decide exactly as with absolute links (two projects claim it: refused, R3), and
    /// never route it to B's container and home as B's by folder alone.
    @Test(arguments: [false, true])
    func aRelativeLinkedEarlierCheckoutKeepsItsProjectsClaim(_ relative: Bool) async throws {
        try await withService { service, base, scratch in
            let codeRoot = base + "/Repos", projectA = codeRoot + "/a", projectB = codeRoot + "/b"
            let earlier = projectB + "/old-wt", checkout = earlier + "/feature"
            try FileManager.default.createDirectory(atPath: projectA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: projectB + "/src", withIntermediateDirectories: true)
            service.worktreeParent = { scratch + "/elsewhere/" + ($0 as NSString).lastPathComponent }
            service.earlierWorktreeFolders = { $0 == projectA ? [earlier] : [] }
            await service.setCodeRoots([codeRoot])
            try await Self.makeRepositories([projectA, projectB], base: base)
            try await Self.git(["worktree", "add", "-q", "-b", "feature", checkout], in: projectA, base: base)
            if relative {
                try await Self.git(["worktree", "repair", "--relative-paths", checkout], in: projectA, base: base)
                let link = try String(contentsOfFile: checkout + "/.git", encoding: .utf8)
                #expect(link.hasPrefix("gitdir: ../"), "the checkout links to its admin folder relatively: \(link)")
                let admin = projectA + "/.git/worktrees/feature"
                #expect(!(try String(contentsOfFile: admin + "/gitdir", encoding: .utf8)).hasPrefix("/"), "and back")
            }
            // The shared scan both callers use.
            #expect(WorkspacePreferences.isOwnWorktree(checkout, projectDirectory: projectA))
            #expect(!WorkspacePreferences.isOwnWorktree(checkout, projectDirectory: projectB))
            #expect(WorkspacePreferences.ownWorktrees(in: earlier, projectDirectory: projectA) == [checkout])
            // Through a symlinked spelling of the folder too: a relative link's `..` is physical, as Git takes it.
            let alias = base + "/alias"
            try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: earlier)
            #expect(WorkspacePreferences.isOwnWorktree(alias + "/feature", projectDirectory: projectA))
            try FileManager.default.removeItem(atPath: alias)
            service.projectsChanged([projectA, projectB].map { ProjectItem(entry: ProjectEntry(directory: $0, sortOrder: 0, added: .now), project: nil) })
            await service.update(projectA, settings: Self.settings(.projectContainer))
            await service.update(projectB, settings: Self.settings(.projectContainer))
            await service.refreshEarlierWorktrees()
            let modelA = try #require(service.environments.first { $0.directory == projectA })
            #expect(service.workspaceRoots(modelA, create: false).contains(checkout), "A's claim on its earlier checkout")

            // The app: not B's by folder.
            guard case .ambiguous = service.owner(of: checkout + "/README.md") else {
                Issue.record("A's checkout inside B is not B's")
                return
            }
            // The real helper, from the configuration the service installs.
            let config = try await Self.installedConfig(service, scratch: scratch)
            #expect(config.resolve(directory: checkout) == nil, "never B's container")
            #expect(config.isAmbiguous(directory: checkout))
            let run = try ExecHelperRun(config: scratch + "/exec.json", directory: checkout)
            #expect(run.status == 126 && run.stderr.contains("more than one project"), "\(run.status) \(run.stderr)")
            #expect(!run.stderr.contains(Self.route(WorkspaceSpec.containerName(for: projectB))), "never B's container")
            #expect(!run.ran)
            // B's own folder still runs in B's container.
            let own = try ExecHelperRun(config: scratch + "/exec.json", directory: projectB + "/src")
            #expect(own.status == 125 && own.stderr.contains(Self.route(WorkspaceSpec.containerName(for: projectB))), "\(own.stderr)")
        }
    }

    // MARK: Fixture

    /// The marker a workspace reports instead of running (`installedConfig`).
    static func route(_ container: String) -> String { "ROUTE[\(container)]" }

    static func settings(_ mode: ExecutionMode) -> ProjectEnvironmentSettings {
        var settings = ProjectEnvironmentSettings(image: "own:1")
        settings.executionMode = mode
        return settings
    }

    /// The configuration the service installs, rewritten (same launch and generation) so each workspace reports its
    /// container instead of running: the real helper's exit then names the workspace it chose.
    static func installedConfig(_ service: EnvironmentService, scratch: String) async throws -> ExecHelperConfig {
        await service.writeConfigNow()
        let url = URL(filePath: scratch + "/exec.json")
        var config = try JSONDecoder().decode(ExecHelperConfig.self, from: Data(contentsOf: url))
        #expect(config.runtimeBlocked == nil)
        for index in config.workspaces.indices {
            config.workspaces[index].blocked = .init(message: route(config.workspaces[index].container))
        }
        try config.write(to: url)
        return config
    }

    static func git(_ arguments: [String], in directory: String, base: String) async throws {
        _ = try await GitRunner(environment: TempRepo.testRunner.environment, writableRoots: [base]).run(arguments, in: directory)
    }

    static func makeRepositories(_ directories: [String], base: String) async throws {
        for repository in directories {
            try Data("x\n".utf8).write(to: URL(filePath: repository + "/README.md"))
            try await git(["init", "-q", "-b", "main"], in: repository, base: base)
            try await git(["add", "-A"], in: repository, base: base)
            try await git(["commit", "-q", "-m", "initial"], in: repository, base: base)
        }
    }

    /// A service with a ready fake runtime and its helper configuration in a temporary folder, and a scratch folder in
    /// the home folder (canonical, and accepted as a code root), removed afterwards (as `MixedModeConflictTests`).
    func withService(_ body: (EnvironmentService, _ base: String, _ scratch: String) async throws -> Void) async throws {
        let base = NSHomeDirectory() + "/.bellocode-test-w16-\(UUID().uuidString.prefix(8))"
        let scratch = NSTemporaryDirectory() + "bc-w16-\(UUID().uuidString.prefix(8))"
        defer {
            try? FileManager.default.removeItem(atPath: scratch)
            try? FileManager.default.removeItem(atPath: base)
        }
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let runtime = FakeWorkspaceRuntime()
        runtime.state.withLock { $0.images = ["default:1", "own:1"] }
        let configuration = ContainerConfiguration(
            helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
            execConfigURL: URL(filePath: scratch + "/exec.json"), opencodeDataDirectory: nil, runtime: runtime, registryVault: InMemorySecretVault())
        let store = try ProjectionStore(location: .inMemory)
        try await store.setPreference(EnvironmentDefaults.preferenceKey, EnvironmentDefaults(defaultImage: "default:1"))
        let service = EnvironmentService(configuration: configuration, store: store)
        await service.start()
        var failure: (any Error)?
        do {
            try await body(service, base, scratch)
        } catch {
            failure = error
        }
        service.stop()
        await service.lastConfigWrite?.value
        try? FileManager.default.removeItem(atPath: base)
        #expect(!FileManager.default.fileExists(atPath: base), "nothing is left in the home folder")
        if let failure { throw failure }
    }
}

/// Runs the built `bellocode-exec` once in `directory` with an installed configuration (its requirement beside it): a
/// command that would create a marker file. Fails the test when the helper is not built.
struct ExecHelperRun {
    let status: Int32
    let stderr: String
    let ran: Bool

    init(config: String, directory: String) throws {
        let helper = try #require(HostGitIsolationTests.helper, "bellocode-exec is not built")
        let marker = NSTemporaryDirectory() + "bc-exec-ran-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: marker) }
        let process = Process()
        process.standardInput = FileHandle.nullDevice
        process.executableURL = URL(filePath: helper)
        process.arguments = ["-c", "touch \(marker)"]
        process.currentDirectoryURL = URL(filePath: directory)
        process.environment = ["BELLOCODE_EXEC_CONFIG": config, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        status = process.terminationStatus
        stderr = String(decoding: output, as: UTF8.self)
        ran = FileManager.default.fileExists(atPath: marker)
    }
}

/// 1.0.3 W13 (Astra R4): a project opened at a subfolder of its repository (`repo/sample`). Its repository is found above
/// its folder, so its linked worktrees in a worktree folder are its own (they used to be nobody's), and its worktrees an
/// earlier version made in the legacy folder are still mounted (the scan assumed `.git/worktrees` in the project folder).
@MainActor
@Suite("Project at a repository subfolder", .serialized, .timeLimit(.minutes(3)))
struct SubfolderProjectWorktreeTests {
    @Test func aProjectAtARepositorySubfolderOwnsItsWorktrees() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let repository = fixture.base + "/repo", project = repository + "/sample"
        let parent = fixture.base + "/wt", legacy = fixture.base + "/legacy"
        service.worktreeParent = { $0 == project ? parent : fixture.base + "/elsewhere/" + ($0 as NSString).lastPathComponent }
        service.earlierWorktreeFolders = { $0 == project ? [legacy] : [] }
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        func git(_ arguments: String..., in directory: String) async throws {
            _ = try await TempRepo.testRunner.run(arguments, in: directory)
        }
        try Data("x\n".utf8).write(to: URL(filePath: project + "/README.md"))
        try await git("init", "-q", "-b", "main", in: repository)
        try await git("add", "-A", in: repository)
        try await git("commit", "-q", "-m", "initial", in: repository)
        let feature = parent + "/feature", old = legacy + "/old"
        try await git("worktree", "add", "-q", "-b", "feature", feature, in: repository)
        try await git("worktree", "add", "-q", "-b", "old", old, in: repository)
        let model = service.environment(for: project)

        // The owner lookup, with this project as the only candidate.
        #expect(service.project(containing: feature)?.directory == project)
        #expect(service.project(containing: feature + "/sample")?.directory == project)
        #expect(LocationOwnership.projectRepository(project) == LocationOwnership.repository(containing: feature, within: feature))
        // The legacy scan finds the worktree through the repository's common directory.
        #expect(WorkspacePreferences.ownWorktrees(in: legacy, projectDirectory: project) == [old])
        // Earlier folders are scanned off the main actor before the steps that mount them (W12 R07).
        await service.refreshEarlierWorktrees()
        #expect(service.workspaceRoots(model, create: false).contains(old), "its earlier worktree is still mounted")
        #expect(service.project(containing: old)?.directory == project)
    }
}

/// 1.0.3 W10 (V09 follow-up): a custom worktree parent shared by two projects. Each project's new worktrees go in its own
/// subfolder (`<parent>/<name>-<hash>`) and its container mounts only that subfolder plus its own worktrees made
/// directly in the parent by earlier versions, one by one: never the parent, so it never sees the other project's.
@MainActor
@Suite("Shared custom worktree parent mounts", .serialized, .timeLimit(.minutes(3)))
struct SharedWorktreeParentMountTests {
    @Test func eachProjectGetsItsOwnSubfolderOfACustomParent() {
        var preferences = WorkspacePreferences()
        preferences.worktreeParent = "/wt"
        let app = preferences.parentDirectory(projectDirectory: "/code/app")
        let web = preferences.parentDirectory(projectDirectory: "/code/web")
        let sameName = preferences.parentDirectory(projectDirectory: "/other/app")
        #expect(app.hasPrefix("/wt/app-") && web.hasPrefix("/wt/web-") && sameName.hasPrefix("/wt/app-"))
        #expect(Set([app, web, sameName]).count == 3, "never one folder for two projects")
        #expect(app == "/wt/" + WorkspacePreferences.projectFolderName("/code/app"))
        #expect(preferences.earlierWorktreeFolders(projectDirectory: "/code/app").contains("/wt"))
        // The default location is unchanged.
        #expect(WorkspacePreferences().parentDirectory(projectDirectory: "/code/app")
            == WorkspacePreferences.defaultParent(projectDirectory: "/code/app"))
    }

    @Test func aProjectsContainerMountsOnlyItsOwnWorktreesOfASharedParent() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let shared = fixture.base + "/shared"
        var preferences = WorkspacePreferences()
        preferences.worktreeParent = shared
        // As the engine wires them, from the saved preferences.
        service.worktreeParent = { preferences.parentDirectory(projectDirectory: $0) }
        service.earlierWorktreeFolders = { preferences.earlierWorktreeFolders(projectDirectory: $0) }
        let project = fixture.project, other = fixture.base + "/web"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        func git(_ arguments: String..., in directory: String) async throws {
            _ = try await TempRepo.testRunner.run(arguments, in: directory)
        }
        for repository in [project, other] {
            try Data("x\n".utf8).write(to: URL(filePath: repository + "/README.md"))
            try await git("init", "-q", "-b", "main", in: repository)
            try await git("add", "-A", in: repository)
            try await git("commit", "-q", "-m", "initial", in: repository)
        }
        // Worktrees made before 1.0.3 W10, directly in the shared parent, and new ones in each project's subfolder.
        let oldOwn = shared + "/old-a", oldOther = shared + "/old-b"
        let newOwn = preferences.parentDirectory(projectDirectory: project) + "/feature-a"
        let newOther = preferences.parentDirectory(projectDirectory: other) + "/feature-b"
        try await git("worktree", "add", "-q", "-b", "old-a", oldOwn, in: project)
        try await git("worktree", "add", "-q", "-b", "old-b", oldOther, in: other)
        try await git("worktree", "add", "-q", "-b", "a", newOwn, in: project)
        try await git("worktree", "add", "-q", "-b", "b", newOther, in: other)
        let model = service.environment(for: project)
        _ = service.environment(for: other)
        await service.refreshEarlierWorktrees()

        let roots = service.workspaceRoots(model, create: false)
        func mounted(_ path: String) -> Bool { roots.contains { path == $0 || path.hasPrefix($0 + "/") } }
        #expect(!roots.contains(shared), "the shared parent is never mounted whole")
        #expect(mounted(newOwn) && mounted(oldOwn), "its own worktrees, new and earlier, keep working")
        #expect(!mounted(newOther) && !mounted(oldOther), "never the other project's")
        #expect(!mounted(shared + "/notes"))
        // Each worktree now has exactly one owner, for the app and for the helper.
        #expect(service.project(containing: oldOther)?.directory == other)
        #expect(service.project(containing: newOwn)?.directory == project)
        let config = service.helperConfig()
        #expect(config.resolve(directory: newOther + "/src")?.workspace.roots.first == other)
        #expect(config.resolve(directory: oldOwn)?.workspace.roots.first == project)
        #expect(config.resolve(directory: shared + "/notes") == nil)
    }

    /// R07: finding a location's project lists no folder on the main actor. Earlier worktrees in a shared parent are
    /// scanned off it, and every lookup reads the last scan.
    @Test func earlierWorktreesAreScannedOffTheMainActorNotAtEachLookup() async throws {
        let fixture = try await MCPServiceFixture()
        defer { fixture.stop() }
        let service = fixture.service
        let shared = fixture.base + "/shared"
        var preferences = WorkspacePreferences()
        preferences.worktreeParent = shared
        service.worktreeParent = { preferences.parentDirectory(projectDirectory: $0) }
        service.earlierWorktreeFolders = { preferences.earlierWorktreeFolders(projectDirectory: $0) }
        let scans = Mutex((count: 0, onMain: 0))
        service.earlierWorktreeScanner = { folder, project in
            scans.withLock {
                $0.count += 1
                if pthread_main_np() != 0 { $0.onMain += 1 }
            }
            return WorkspacePreferences.ownWorktrees(in: folder, projectDirectory: project)
        }
        let project = fixture.project
        try Data("x\n".utf8).write(to: URL(filePath: project + "/README.md"))
        for arguments in [["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "initial"], ["worktree", "add", "-q", "-b", "old", shared + "/old"]] {
            _ = try await TempRepo.testRunner.run(arguments, in: project)
        }
        _ = service.environment(for: project)
        for _ in 0..<20 { _ = service.project(containing: shared + "/old") }
        #expect(scans.withLock { $0.onMain } == 0, "lookups never list a folder on the main actor")
        await service.refreshEarlierWorktrees()
        #expect(scans.withLock { $0.count } >= 1)
        // Lookups read the last scan; background refreshes (configuration writes) may scan again, never on the main actor.
        for _ in 0..<20 { #expect(service.project(containing: shared + "/old")?.directory == project) }
        #expect(scans.withLock { $0.onMain } == 0)
    }
}
