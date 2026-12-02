import Foundation
import Testing

@testable import Engine

/// 1.0.3 W3: worktree Undo and the copy-on-write checkout keep Git's two layers and its paths straight.
@Suite(.timeLimit(.minutes(3)))
struct WorktreeFidelityTests {
    /// A03: one path holds three versions (HEAD, the index, the working copy) and a sibling tracked file was deleted.
    /// Remove then Undo brings back the staged version in the index, the working bytes on disk, and the deletion.
    @Test func undoRestoresTheStagedVersionAndKeepsDeletionsDeleted() async throws {
        let repo = try await TempRepo.make(files: ["a.txt": "base\n", "gone.txt": "tracked\n"])
        defer { repo.remove() }
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "wt", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let directory = created.directory
        try Data("index-only\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        try await repo.git("add", "a.txt", in: directory)
        try Data("working\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        try FileManager.default.removeItem(atPath: directory + "/gone.txt")
        try Data("new\n".utf8).write(to: URL(filePath: directory + "/new.txt"))
        let before = try await repo.git("status", "--porcelain", in: directory)

        let removed = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: true, force: true)
        #expect(!FileManager.default.fileExists(atPath: directory))
        try await service.restore(removed)

        #expect(try await repo.git("show", ":a.txt", in: directory) == "index-only\n", "the staged version is back in the index")
        #expect(FileManager.default.contents(atPath: directory + "/a.txt") == Data("working\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: directory + "/gone.txt"), "a deleted file stays deleted")
        #expect(FileManager.default.contents(atPath: directory + "/new.txt") == Data("new\n".utf8))
        #expect(try await repo.git("status", "--porcelain", in: directory) == before)
        #expect(!FileManager.default.fileExists(atPath: try #require(removed.heldContents)), "the holding folder is consumed")
    }

    /// A03: a staged deletion (`git rm`) also survives Remove and Undo as a staged deletion.
    @Test func undoKeepsAStagedDeletion() async throws {
        let repo = try await TempRepo.make(files: ["a.txt": "a\n", "b.txt": "b\n"])
        defer { repo.remove() }
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "rm", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        try await repo.git("rm", "-q", "b.txt", in: created.directory)
        let before = try await repo.git("status", "--porcelain", in: created.directory)
        #expect(before == "D  b.txt\n")
        let removed = try await service.remove(directory: created.directory, projectDirectory: repo.path, deleteBranch: false, force: true)
        try await service.restore(removed)
        #expect(try await repo.git("status", "--porcelain", in: created.directory) == before)
    }

    /// V03: with Git's split index the worktree's index names a `sharedindex.*` file that `worktree remove` deletes.
    /// Remove then Undo still brings back the staged version, the working bytes, and a readable index.
    @Test func undoRestoresAWorktreeWithASplitIndex() async throws {
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "split", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let directory = created.directory
        try await repo.git("config", "core.splitIndex", "true", in: directory)
        try Data("index-only\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        try await repo.git("add", "a.txt", in: directory)
        try await repo.git("update-index", "--split-index", in: directory)
        try Data("working\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        let gitDirectory = try await repo.git("rev-parse", "--absolute-git-dir", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try FileManager.default.contentsOfDirectory(atPath: gitDirectory).contains { $0.hasPrefix("sharedindex.") }, "the index is split")
        let before = try await repo.git("status", "--porcelain", in: directory)

        let removed = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: true, force: true)
        try await service.restore(removed)

        #expect(try await repo.git("show", ":a.txt", in: directory) == "index-only\n", "the staged version is back in the index")
        #expect(FileManager.default.contents(atPath: directory + "/a.txt") == Data("working\n".utf8))
        #expect(try await repo.git("status", "--porcelain", in: directory) == before)
        #expect(!FileManager.default.fileExists(atPath: try #require(removed.heldContents)), "the holding folder is consumed")
    }

    /// W11: while the worktree is held, nothing in the repository refers to the staged-only versions, so `git gc
    /// --prune=now` deletes them. The hold keeps them in its own pack: Undo puts them back, the index is intact, and the
    /// pack goes with the held folder (nothing is left in the repository's object store beyond the restored objects).
    @Test func undoKeepsStagedVersionsThatGitPrunedWhileHeld() async throws {
        let repo = try await TempRepo.make(files: ["a.txt": "base\n", "b.txt": "b\n"])
        defer { repo.remove() }
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "gc", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let directory = created.directory
        try Data("staged-only a\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        try Data("staged-only new\n".utf8).write(to: URL(filePath: directory + "/new.txt"))
        try await repo.git("add", "a.txt", "new.txt", in: directory)
        try Data("working a\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        try Data("working new\n".utf8).write(to: URL(filePath: directory + "/new.txt"))
        let stagedA = try await repo.git("rev-parse", ":a.txt", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        let stagedNew = try await repo.git("rev-parse", ":new.txt", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        let before = try await repo.git("status", "--porcelain", in: directory)

        let removed = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: true, force: true)
        let held = try #require(removed.heldContents)
        let pack = (try? FileManager.default.contentsOfDirectory(atPath: held + "/" + WorktreeService.heldObjects)) ?? []
        #expect(pack.filter { $0.hasSuffix(".pack") }.count == 1 && pack.filter { $0.hasSuffix(".idx") }.count == 1, "\(pack)")
        try await repo.git("gc", "--prune=now", "--quiet")
        for object in [stagedA, stagedNew] {
            let exists = try await repo.runner.run(["cat-file", "-e", object], in: repo.path, allowFailure: true).status
            #expect(exists != 0, "git pruned the staged-only object")
        }

        try await service.restore(removed)
        #expect(try await repo.git("show", ":a.txt", in: directory) == "staged-only a\n", "the staged version is back in the index")
        #expect(try await repo.git("show", ":new.txt", in: directory) == "staged-only new\n")
        #expect(FileManager.default.contents(atPath: directory + "/a.txt") == Data("working a\n".utf8))
        #expect(try await repo.git("status", "--porcelain", in: directory) == before)
        #expect(!FileManager.default.fileExists(atPath: held), "the holding folder and its pack are consumed")
    }

    /// W11: a worktree whose index stages nothing new (only working changes) holds no pack.
    @Test func aHoldWithNothingStagedKeepsNoPack() async throws {
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "plain", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        try Data("working\n".utf8).write(to: URL(filePath: created.directory + "/a.txt"))
        let removed = try await service.remove(directory: created.directory, projectDirectory: repo.path, deleteBranch: false, force: true)
        let held = try #require(removed.heldContents)
        #expect(!FileManager.default.fileExists(atPath: held + "/" + WorktreeService.heldObjects))
        try await service.restore(removed)
        #expect(FileManager.default.contents(atPath: created.directory + "/a.txt") == Data("working\n".utf8))
    }

    /// V03: a held index that cannot be read (here, one that names a shared index which is gone, as a removal before
    /// this fix saved it) never strands the files: Undo puts them back with an index matching HEAD and says the staged
    /// versions were lost.
    @Test func anUnreadableHeldIndexStillPutsTheFilesBack() async throws {
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "bad", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let directory = created.directory
        try Data("staged\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        try await repo.git("add", "a.txt", in: directory)
        try Data("working\n".utf8).write(to: URL(filePath: directory + "/a.txt"))
        let removed = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: true, force: true)
        let savedIndex = try #require(removed.heldContents) + "/" + WorktreeService.heldIndex
        try Data("DIRC not an index".utf8).write(to: URL(filePath: savedIndex))
        await #expect(throws: WorktreeError.self) { try await service.restore(removed) }
        #expect(FileManager.default.contents(atPath: directory + "/a.txt") == Data("working\n".utf8), "the working file is back")
        #expect(try await repo.git("show", ":a.txt", in: directory) == "base\n", "the index matches HEAD")
    }

    /// A08: a project opened at a tracked subdirectory gets a pristine worktree from the fast checkout: every file at
    /// its repository-relative path, nothing extra at the root.
    @Test func copyOnWriteCheckoutOfASubdirectoryProjectKeepsRepositoryPaths() async throws {
        let repo = try await TempRepo.make(files: ["root.txt": "root\n", "module/module.txt": "module\n", "module/deep/inner.txt": "inner\n"])
        defer { repo.remove() }
        let service = WorktreeService(runner: repo.runner)
        let created = try await service.create(WorktreeCreation(
            projectDirectory: repo.path + "/module", branch: "sub", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: true))
        #expect(created.clonedFiles == 3 || created.clonedFiles == 0, "every tracked file was cloned (0 off APFS), not only the subdirectory's")
        #expect(try await repo.git("status", "--porcelain", "--untracked-files=all", in: created.directory).isEmpty)
        #expect(FileManager.default.contents(atPath: created.directory + "/module/module.txt") == Data("module\n".utf8))
        #expect(FileManager.default.contents(atPath: created.directory + "/module/deep/inner.txt") == Data("inner\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: created.directory + "/module.txt"))
    }
    /// B1 (Astra's scenario): a submodule initialized in a linked checkout keeps its repository in the worktree's admin
    /// folder (`.git/worktrees/<name>/modules/<sub>`), which `git worktree remove` deletes. Two local submodule commits
    /// exist only there and the updated submodule is staged in the superproject. Remove is refused with or without
    /// `force`, naming the submodule, before anything is moved; after `git gc --prune=now` both commits are still there.
    @Test func removeRefusesAWorktreeWhoseSubmoduleRepositoryLivesInItsAdminFolder() async throws {
        let library = try await TempRepo.make("lib", files: ["lib.txt": "v0\n"])
        defer { library.remove() }
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        try Self.submodule(["add", "-q", library.path, "sub"], in: repo.path)
        try await repo.git("commit", "-q", "-m", "add submodule")
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "sm", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let directory = created.directory
        try Self.submodule(["update", "--init", "-q"], in: directory)
        let submodule = directory + "/sub"
        var commits: [String] = []
        for version in ["v1", "v2"] {
            try Data("\(version)\n".utf8).write(to: URL(filePath: submodule + "/lib.txt"))
            try await repo.git("commit", "-q", "-am", version, in: submodule)
            commits.append(try await repo.git("rev-parse", "HEAD", in: submodule).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try await repo.git("add", "sub", in: directory)
        let admin = try await repo.git("rev-parse", "--absolute-git-dir", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(FileManager.default.fileExists(atPath: admin + "/modules/sub/HEAD"), "the submodule's repository is in the admin folder")
        let before = try await repo.git("status", "--porcelain", in: directory)

        for force in [false, true] {
            await #expect(throws: WorktreeError.submoduleRepositories(["sub"])) {
                _ = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: true, force: force)
            }
        }
        #expect(WorktreeError.submoduleRepositories(["sub"]).userMessage.contains("“sub”"))
        try await repo.git("gc", "--prune=now", "--quiet")
        #expect(FileManager.default.fileExists(atPath: admin + "/modules/sub/HEAD"), "nothing was removed")
        #expect(!FileManager.default.fileExists(atPath: repo.base.appending(path: "held").path), "nothing was held")
        #expect(try await repo.git("status", "--porcelain", in: directory) == before)
        #expect(try await repo.git("branch", "--list", "sm").contains("sm"), "the branch is kept")
        for commit in commits {
            #expect(try await repo.runner.run(["cat-file", "-e", commit], in: submodule, allowFailure: true).status == 0, "\(commit) survives")
        }
        #expect(FileManager.default.contents(atPath: submodule + "/lib.txt") == Data("v2\n".utf8))
    }

    /// B1 neighbour (Astra's re-check): the checkout uses Git's relative links and was moved aside, leaving its
    /// registration and the private submodule repository in its admin folder. Remove is refused with or without
    /// `force` (decided from the admin folder, not the checkout), automatic cleanup keeps it, and the `worktree prune`
    /// that Undo of another worktree's removal runs does not delete that admin folder. Moved back, the local
    /// submodule commit is still readable.
    @Test func removeRefusesAMissingRelativeLinkedCheckoutWhoseSubmoduleRepositoryLivesInItsAdminFolder() async throws {
        let library = try await TempRepo.make("lib", files: ["lib.txt": "v0\n"])
        defer { library.remove() }
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        try Self.submodule(["add", "-q", library.path, "sub"], in: repo.path)
        try await repo.git("commit", "-q", "-m", "add submodule")
        let service = WorktreeService.holding(in: repo)
        let parent = repo.base.appending(path: "wt").path
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "sm", base: "main", parentDirectory: parent, copyOnWrite: false))
        let directory = created.directory
        try Self.submodule(["update", "--init", "-q"], in: directory)
        let submodule = directory + "/sub"
        try await repo.git("checkout", "-q", "-b", "local", in: submodule)
        try Data("v1\n".utf8).write(to: URL(filePath: submodule + "/lib.txt"))
        try await repo.git("commit", "-q", "-am", "v1", in: submodule)
        let commit = try await repo.git("rev-parse", "HEAD", in: submodule).trimmingCharacters(in: .whitespacesAndNewlines)
        let admin = try await repo.git("rev-parse", "--absolute-git-dir", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        try await repo.git("worktree", "repair", "--relative-paths", directory)
        let gitdir = try String(contentsOfFile: admin + "/gitdir", encoding: .utf8)
        #expect(!gitdir.hasPrefix("/"), "the admin folder links back with a relative path")
        let aside = repo.base.appending(path: "aside").path
        try FileManager.default.moveItem(atPath: directory, toPath: aside)

        // As the app spells it and as Git lists it (`/private/var/…`).
        for spelling in [directory, WorktreeService.canonical(directory)] {
            for force in [false, true] {
                await #expect(throws: WorktreeError.submoduleRepositories(["sub"])) {
                    _ = try await service.remove(directory: spelling, projectDirectory: repo.path, deleteBranch: false, force: force)
                }
            }
        }
        let verdict = await service.cleanupVerdict(
            directory: directory, projectDirectory: repo.path, parent: parent, base: "main", sharedByOtherThreads: false)
        #expect(verdict != .remove)
        // Undo of another worktree's removal runs `git worktree prune`, which would delete the stale admin folder.
        let other = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "other", base: "main", parentDirectory: parent, copyOnWrite: false))
        let removed = try await service.remove(directory: other.directory, projectDirectory: repo.path, deleteBranch: false, force: false)
        try await service.restore(removed)
        #expect(FileManager.default.fileExists(atPath: admin + "/modules/sub/HEAD"), "the submodule's repository is still there")

        try FileManager.default.moveItem(atPath: aside, toPath: directory)
        #expect(try await repo.runner.run(["cat-file", "-e", commit], in: submodule, allowFailure: true).status == 0, "the local commit survives")
        await #expect(throws: WorktreeError.submoduleRepositories(["sub"])) {
            _ = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: false, force: true)
        }
    }

    /// W17 (Astra's final re-check): an old-form submodule whose `.git` is a folder inside the checkout has a local-only
    /// branch, and its checked-out commit matches the superproject's gitlink, so the checkout is clean apart from one
    /// untracked file. Remove (confirmed, `force`) holds everything, submodule included, and Undo restores it. With the
    /// untracked file deleted, Redo (the same `force`) finds nothing to hold: it must not let `git worktree remove
    /// --force` delete the submodule's repository, so it is refused as an unforced Remove is. A second Undo then finds
    /// the worktree still there, and the submodule's local-only commit is intact throughout.
    @Test func redoOfAConfirmedRemovalKeepsAnEmbeddedSubmoduleRepositoryOnceTheCheckoutIsClean() async throws {
        let library = try await TempRepo.make("lib", files: ["lib.txt": "v0\n"])
        defer { library.remove() }
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        try Self.submodule(["add", "-q", library.path, "sub"], in: repo.path)
        try await repo.git("commit", "-q", "-m", "add submodule")
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "embedded", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let directory = created.directory
        let submodule = directory + "/sub"
        // The old form: a clone in place, its repository a `.git` folder in the checkout, not in an admin folder.
        try await repo.git("clone", "-q", library.path, submodule)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: submodule + "/.git", isDirectory: &isDirectory) && isDirectory.boolValue)
        let gitlink = try await repo.git("rev-parse", "HEAD:sub", in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        try await repo.git("checkout", "-q", "-b", "local", in: submodule)
        try Data("local\n".utf8).write(to: URL(filePath: submodule + "/lib.txt"))
        try await repo.git("commit", "-q", "-am", "local only", in: submodule)
        let commit = try await repo.git("rev-parse", "HEAD", in: submodule).trimmingCharacters(in: .whitespacesAndNewlines)
        try await repo.git("checkout", "-q", "--detach", gitlink, in: submodule)
        #expect(try await library.runner.run(["cat-file", "-e", commit], in: library.path, allowFailure: true).status != 0, "the commit is absent upstream")
        try Data("scratch\n".utf8).write(to: URL(filePath: directory + "/notes.txt"))
        func localCommitSurvives() async throws -> Bool {
            try await repo.runner.run(["cat-file", "-e", commit], in: submodule, allowFailure: true).status == 0
        }

        await #expect(throws: WorktreeError.self) {
            _ = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: false, force: false)
        }
        let removed = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: false, force: true)
        #expect(removed.heldContents != nil, "the confirmed removal held the files")
        try await service.restore(removed)  // Undo
        #expect(try await localCommitSurvives())
        #expect(try await repo.git("rev-parse", "local", in: submodule).trimmingCharacters(in: .whitespacesAndNewlines) == commit)

        try FileManager.default.removeItem(atPath: directory + "/notes.txt")  // clean
        #expect(try await repo.git("status", "--porcelain", "--ignored", in: directory).isEmpty, "the checkout is clean")
        await #expect(throws: (any Error).self, "Redo is refused as an unforced Remove of the clean checkout is") {
            _ = try await service.remove(directory: directory, projectDirectory: repo.path, deleteBranch: false, force: true)  // Redo
        }
        #expect(FileManager.default.fileExists(atPath: submodule + "/.git"), "the submodule's repository was not deleted")
        #expect(try await localCommitSurvives())
        _ = try? await service.restore(removed)  // the second Undo: the worktree is still there
        #expect(try await localCommitSurvives(), "the local-only commit survives Undo, clean, Redo and Undo")
        #expect(try await repo.git("rev-parse", "local", in: submodule).trimmingCharacters(in: .whitespacesAndNewlines) == commit)
        #expect(try await repo.git("worktree", "list", "--porcelain").contains(WorktreeService.canonical(directory)))
    }

    /// B1: a worktree whose submodule was never initialized there has no submodule repository to lose; it is removed.
    @Test func removeAllowsAWorktreeWithAnUninitializedSubmodule() async throws {
        let library = try await TempRepo.make("lib", files: ["lib.txt": "v0\n"])
        defer { library.remove() }
        let repo = try await TempRepo.make(files: ["a.txt": "base\n"])
        defer { repo.remove() }
        try Self.submodule(["add", "-q", library.path, "sub"], in: repo.path)
        try await repo.git("commit", "-q", "-m", "add submodule")
        let service = WorktreeService.holding(in: repo)
        let created = try await service.create(
            WorktreeCreation(projectDirectory: repo.path, branch: "plain", base: "main", parentDirectory: repo.base.appending(path: "wt").path, copyOnWrite: false))
        let removed = try await service.remove(directory: created.directory, projectDirectory: repo.path, deleteBranch: false, force: false)
        #expect(!FileManager.default.fileExists(atPath: created.directory))
        try await service.restore(removed)
        #expect(FileManager.default.contents(atPath: created.directory + "/a.txt") == Data("base\n".utf8))
    }

    /// `git submodule` is a shell script that runs other tools, which BelloCode's sandboxed git runner does not allow:
    /// the fixture runs it directly, with no global or system config and the test identity.
    static func submodule(_ arguments: [String], in directory: String) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-c", "protocol.file.allow=always", "submodule"] + arguments
        process.currentDirectoryURL = URL(filePath: directory)
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }
}
