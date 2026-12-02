import Foundation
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
