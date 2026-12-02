import BelloCore
import ContainerKit
import Foundation
import OpenCodeKit
import Testing

@testable import Engine

/// A22 (1.0.3): visiting drafts in many project folders must not grow the per-project git preference cache without
/// bound, and a project the person configured keeps answering its own preferences synchronously (the container
/// mount of its worktree folder reads them that way).
@Suite(.timeLimit(.minutes(3)))
@MainActor
struct GitPreferenceCacheTests {
    @Test func defaultPreferencesAreBoundedAndConfiguredOnesStay() async throws {
        let store = try ProjectionStore(location: .inMemory)
        let git = GitService(client: { throw GitError.launchFailed("no server") }, store: store)
        var configured = WorkspacePreferences()
        configured.worktreeParent = "/Volumes/Work/worktrees"
        configured.copyOnWrite = false
        await git.setPreferences(configured, projectDirectory: "/configured")

        for index in 0..<500 {
            _ = await git.preferences(projectDirectory: "/projects/p\(index)")
        }
        #expect(git.preferenceCacheCount <= GitService.defaultPreferenceLimit + 1, "\(git.preferenceCacheCount)")
        #expect(git.cachedPreferences(projectDirectory: "/configured") == configured)
        #expect(git.cachedPreferences(projectDirectory: "/projects/p0") == WorkspacePreferences())

        // An evicted project reads the store again; one saved meanwhile comes back with its saved value.
        var saved = WorkspacePreferences()
        saved.branchPrefix = "carlos/"
        try await store.setPreference("workspace./projects/p1", saved)
        #expect(await git.preferences(projectDirectory: "/projects/p1") == saved)
        #expect(git.cachedPreferences(projectDirectory: "/projects/p1") == saved)

        // Saving the defaults again releases the permanent entry.
        await git.setPreferences(WorkspacePreferences(), projectDirectory: "/configured")
        #expect(git.cachedPreferences(projectDirectory: "/configured") == WorkspacePreferences())
        #expect(git.preferenceCacheCount <= GitService.defaultPreferenceLimit + 1)
    }
}

/// 1.0.3 W10 (V09 follow-up): after a relaunch, a project's saved worktree folder is known before any container can
/// start. Before, the synchronous lookup the container mounts use answered the defaults until something read the
/// project's preferences, so a container started in that window mounted the default worktree folder.
@Suite("Saved git preferences at launch", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct GitPreferencesAtLaunchTests {
    @Test func loadSavedPreferencesFillsTheSynchronousLookup() async throws {
        let store = try ProjectionStore(location: .inMemory)
        var configured = WorkspacePreferences()
        configured.worktreeParent = "/Volumes/Work/worktrees"
        try await store.setPreference("workspace./configured", configured)
        try await store.setPreference("workspace./plain", WorkspacePreferences())
        try await store.setPreference("workspace.broken", "not preferences")
        let git = GitService(client: { throw GitError.launchFailed("no server") }, store: store)
        #expect(git.cachedPreferences(projectDirectory: "/configured") == WorkspacePreferences(), "nothing read yet")
        await git.loadSavedPreferences()
        #expect(git.cachedPreferences(projectDirectory: "/configured") == configured)
        #expect(git.cachedPreferences(projectDirectory: "/plain") == WorkspacePreferences())
        // A save made meanwhile wins over the launch read.
        var newer = configured
        newer.branchPrefix = "carlos/"
        await git.setPreferences(newer, projectDirectory: "/configured")
        await git.loadSavedPreferences()
        #expect(git.cachedPreferences(projectDirectory: "/configured") == newer)
    }

    @Test func aRelaunchedEngineWritesTheHelperConfigurationWithTheSavedWorktreeFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bellocode-gitprefs-\(UUID().uuidString)", directoryHint: .isDirectory)
        let project = root.appending(path: "alpha").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let harness = try await MockHarness.start(.empty(directory: project))
        defer {
            Task {
                await harness.stop()
                try? FileManager.default.removeItem(at: root)
            }
        }
        let runtime = FakeWorkspaceRuntime()
        func configuration() -> EngineConfiguration {
            var configuration = EngineConfiguration(server: .fixed(harness.connection), store: .file(root.appending(path: "projection.sqlite")))
            configuration.eventBackoff = BackoffPolicy(initial: .milliseconds(20), maximum: .milliseconds(200))
            configuration.writeInterval = .milliseconds(20)
            configuration.secretVault = InMemorySecretVault()
            configuration.startsExtras = false
            configuration.containers = ContainerConfiguration(
                helperURL: URL(filePath: "/Applications/BelloCode.app/Contents/Helpers/bellocode-exec"),
                execConfigURL: root.appending(path: "exec.json"), opencodeDataDirectory: nil, runtime: runtime, registryVault: InMemorySecretVault())
                // Its own container (no image is set, so nothing is created or mounted: only the configuration is checked).
                .projectContainerDefault()
            return configuration
        }
        var saved = WorkspacePreferences()
        saved.worktreeParent = root.appending(path: "custom-worktrees").path
        let expected = saved.parentDirectory(projectDirectory: project)

        let first = try await Engine.make(configuration: configuration())
        await first.start()
        await first.addProject(directory: project)
        try await waitUntil("project") { first.root.projects.contains { $0.directory == project } }
        await first.git.setPreferences(saved, projectDirectory: project)
        await first.flush()
        await first.stop()

        // Relaunch: nothing reads the project's preferences before the helper's configuration is written at start.
        let engine = try await Engine.make(configuration: configuration())
        await engine.start()
        defer { Task { await engine.stop() } }
        #expect(engine.git.cachedPreferences(projectDirectory: project) == saved)
        let written = try JSONDecoder().decode(ExecHelperConfig.self, from: Data(contentsOf: root.appending(path: "exec.json")))
        let roots = written.workspaces.first { $0.roots.first == project }?.roots ?? []
        #expect(roots.contains(expected), "the saved worktree folder is mounted, not the default: \(roots)")
        #expect(!roots.contains(WorkspacePreferences.defaultParent(projectDirectory: project)))
    }
}
