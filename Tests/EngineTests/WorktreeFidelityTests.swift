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
}
