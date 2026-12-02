import BelloCore
import Foundation
import Testing

@testable import Engine

/// 1.0.3 W3: a clone owns only what it created. git works in a private staging folder; the destination the person
/// sees is replaced by the finished clone only while it is still empty, and a failure removes the staging folder and
/// nothing else (A01). A send after a clone that did not finish refuses, whenever the clone ended (A13).
@Suite(.timeLimit(.minutes(3)))
@MainActor
struct CloneSafetyTests {
    static func service(_ runner: GitRunner) -> GitProjectService {
        let git = GitService(client: { throw GitError.launchFailed("no server") }, store: nil, runner: runner)
        return GitProjectService(git: git, provider: { nil }, addProject: { _ in })
    }

    /// A01: a file saved into the opened folder after `clone` returned survives the clone's failure.
    @Test func aFailedCloneNeverDeletesAFileAddedToTheFolder() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"
        let job = try service.clone(url: repo.base.appending(path: "missing-origin").path, into: destination)
        // The editor saves a note into the listed project before git has run.
        try Data("mine\n".utf8).write(to: URL(filePath: destination + "/my-note.txt"))
        await job.waitUntilDone()
        guard case .failed = job.state else { Issue.record("expected a failure, got \(job.state)"); return }
        #expect(FileManager.default.contents(atPath: destination + "/my-note.txt") == Data("mine\n".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == ["project"], "the staging folder is gone")
    }

    /// A01: a clone that succeeds while the person added a file is not merged over it: the folder is untouched, the
    /// job reports the conflict, and the staging folder is removed.
    @Test func aFinishedCloneIsNotPutIntoAFolderThatGainedFiles() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"
        let job = try service.clone(url: repo.path, into: destination)
        try Data("mine\n".utf8).write(to: URL(filePath: destination + "/my-note.txt"))
        await job.waitUntilDone()
        guard case .failed(let message) = job.state else { Issue.record("expected a conflict, got \(job.state)"); return }
        #expect(message.contains("Files were added"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination) == ["my-note.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == ["project"])
        #expect(await service.sendRefusal(for: destination) != nil)
    }

    /// The ordinary case still works: the clone lands in the destination, nothing is left beside it, and a send may go.
    @Test func aCloneIntoTheEmptyFolderLandsThere() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"
        let job = try service.clone(url: repo.path, into: destination)
        #expect(FileManager.default.fileExists(atPath: destination), "the folder exists at once, for the sidebar")
        await job.waitUntilDone()
        #expect(job.state == .finished)
        #expect(FileManager.default.contents(atPath: destination + "/README.md") == Data("origin\n".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == ["project"])
        #expect(try await GitRepository(directory: destination, runner: repo.runner).revParse("HEAD") == repo.repository.revParse("HEAD"))
        #expect(await service.sendRefusal(for: destination) == nil)
    }

    /// A13: a clone that already failed before Send was pressed refuses the send (its folder is not the project), and
    /// so does a cancelled one; a folder with no clone is not affected.
    @Test func aSendAfterAnEndedCloneRefuses() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let destination = repo.base.appending(path: "clones/project").path
        let job = try service.clone(url: repo.base.appending(path: "missing-origin").path, into: destination)
        await job.waitUntilDone()
        guard case .failed = job.state else { Issue.record("expected a failure, got \(job.state)"); return }
        let refusal = try #require(await service.sendRefusal(for: destination))
        #expect(refusal.contains("nothing was sent"))
        #expect(await service.sendRefusal(for: repo.path) == nil)
    }
}

