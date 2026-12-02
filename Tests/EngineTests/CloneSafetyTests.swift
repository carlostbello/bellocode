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
    static func service(_ runner: GitRunner, store: ProjectionStore? = nil) -> GitProjectService {
        let git = GitService(client: { throw GitError.launchFailed("no server") }, store: store, runner: runner)
        return GitProjectService(git: git, provider: { nil }, addProject: { _ in })
    }

    /// A staging folder an earlier launch created: the folder, its owner file with `token`, and git's `repo` inside.
    static func ownedStaging(_ path: String, token: String) throws {
        try GitProjectService.createStaging(path, token: token)
        try FileManager.default.createDirectory(atPath: GitProjectService.stagedRepository(path) + "/.git", withIntermediateDirectories: true)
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
        #expect(refusal.components(separatedBy: "Retry Clone").count == 2, "names Git ▸ Retry Clone exactly once: \(refusal)")
        #expect(await service.sendRefusal(for: repo.path) == nil)
    }

    /// NV4-03: Git ▸ Retry Clone finds the failed clone (the current project's first, else the latest), and a retry
    /// replaces it; a finished or running clone is never offered.
    @Test func retryCloneOffersOnlyAnEndedClone() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        #expect(service.retryableJob(preferring: nil) == nil)
        let failedDestination = repo.base.appending(path: "clones/failed").path
        let failed = try service.clone(url: repo.base.appending(path: "missing-origin").path, into: failedDestination)
        await failed.waitUntilDone()
        let goodDestination = repo.base.appending(path: "clones/good").path
        let good = try service.clone(url: repo.path, into: goodDestination)
        await good.waitUntilDone()
        #expect(good.state == .finished)
        #expect(service.retryableJob(preferring: goodDestination) == nil, "the current project's clone finished")
        #expect(service.retryableJob(preferring: failedDestination) === failed)
        #expect(service.retryableJob(preferring: nil) === failed, "else the latest failed clone")
        let again = try service.retry(failed)
        #expect(again !== failed && again.destination == failedDestination)
        await again.waitUntilDone()
        #expect(!service.clones.contains { $0 === failed })
    }

    /// W6: Finder (or the app showing the folder) writes `.DS_Store` into the opened destination. That alone does not
    /// count as content: the clone still lands, and the file is gone (the finished clone replaced the folder).
    @Test func aFinderDSStoreDoesNotBlockTheClone() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"
        let job = try service.clone(url: repo.path, into: destination)
        try Data([0, 0, 0, 1]).write(to: URL(filePath: destination + "/.DS_Store"))
        await job.waitUntilDone()
        #expect(job.state == .finished, "\(job.state)")
        #expect(FileManager.default.contents(atPath: destination + "/README.md") == Data("origin\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination + "/.DS_Store"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == ["project"])
    }

    /// W6: a destination holding only `.DS_Store` may be chosen; one with `.DS_Store` and anything else conflicts, and
    /// neither file is touched.
    @Test func onlyTheDSStoreIsIgnored() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(filePath: destination + "/.DS_Store"))
        let job = try service.clone(url: repo.path, into: destination)
        try Data("mine\n".utf8).write(to: URL(filePath: destination + "/my-note.txt"))
        await job.waitUntilDone()
        guard case .failed(let message) = job.state else { Issue.record("expected a conflict, got \(job.state)"); return }
        #expect(message.contains("Files were added"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination).sorted() == [".DS_Store", "my-note.txt"])
        #expect(FileManager.default.contents(atPath: destination + "/.DS_Store") == Data([1]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == ["project"])
    }

    /// V01: launch cleanup removes only a staging folder the app recorded and provably created (a real folder whose
    /// owner file holds the recorded token). Astra's case, a folder with the staging name the app never recorded,
    /// keeps its file; so do a recorded name without the owner file, a wrong token and a symbolic link.
    @Test func launchCleanupRemovesOnlyStagingTheAppProvablyCreated() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "bellocode-staging-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        let manager = FileManager.default
        let store = try ProjectionStore(location: .inMemory)
        func folder(_ name: String) throws -> String {
            let path = base + "/" + name
            try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
            return path
        }
        // Astra's reproduction: never recorded, so never the app's.
        let project = try folder("project")
        let unrecorded = base + "/.project.bellocode-clone-deadbeef"
        try manager.createDirectory(atPath: unrecorded, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: URL(filePath: unrecorded + "/my-own-file"))
        // Recorded and provably the app's: removed.
        let owned = base + "/.project.bellocode-clone-0a1b2c3d"
        try Self.ownedStaging(owned, token: "token-owned")
        // Recorded, but the folder at that path is not one the app made (no owner file), has another token, or is a link.
        let other = try folder("other")
        let noOwnerFile = base + "/.other.bellocode-clone-11111111"
        try manager.createDirectory(atPath: noOwnerFile, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: URL(filePath: noOwnerFile + "/my-own-file"))
        let third = try folder("third")
        let wrongToken = base + "/.third.bellocode-clone-22222222"
        try Self.ownedStaging(wrongToken, token: "someone-else")
        let fourth = try folder("fourth")
        let linkTarget = base + "/elsewhere"
        try Self.ownedStaging(linkTarget, token: "token-link")
        let link = base + "/.fourth.bellocode-clone-33333333"
        try manager.createSymbolicLink(atPath: link, withDestinationPath: linkTarget)
        func record(_ destination: String, _ staging: String, _ token: String) -> CloneRecord {
            CloneRecord(url: "https://gitlab.example/g/p.git", destination: destination, staging: staging, token: token, owner: "an-earlier-launch", started: .now, failure: nil)
        }
        try await store.setPreference(GitProjectService.ledgerKey, [
            record(project, owned, "token-owned"), record(other, noOwnerFile, "token-other"), record(third, wrongToken, "token-third"),
            record(fourth, link, "token-link"),
        ])
        let service = Self.service(GitRunner(), store: store)
        let removed = await service.start()
        #expect(removed == [owned])
        #expect(!manager.fileExists(atPath: owned))
        #expect(manager.contents(atPath: unrecorded + "/my-own-file") == Data("mine\n".utf8), "Astra's folder is untouched")
        #expect(manager.contents(atPath: noOwnerFile + "/my-own-file") == Data("mine\n".utf8))
        #expect(manager.fileExists(atPath: wrongToken + "/" + GitProjectService.ownerFile))
        #expect((try? manager.destinationOfSymbolicLink(atPath: link)) == linkTarget)
        #expect(manager.fileExists(atPath: GitProjectService.stagedRepository(linkTarget) + "/.git"), "a link is never followed")
        // Each interrupted clone now counts as failed: its empty folder refuses a send (A13).
        for destination in [project, other, third, fourth] {
            let refusal = try #require(await service.sendRefusal(for: destination))
            #expect(refusal.contains("quit before the clone finished"), "\(refusal)")
        }
        let stored = try #require(try await store.preference(GitProjectService.ledgerKey, as: [CloneRecord].self))
        #expect(stored.count == 4 && stored.allSatisfy { $0.staging == nil && $0.failure != nil }, "settled durably")
    }

    /// V01: a running clone's staging folder carries the owner file with its recorded token, and the clone's own
    /// cleanup removes it; a staging-named folder of another clone (or anyone else) beside it is never touched.
    @Test func aCloneCleansOnlyItsOwnStaging() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let store = try ProjectionStore(location: .inMemory)
        let service = Self.service(repo.runner, store: store)
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"
        try FileManager.default.createDirectory(atPath: parent + "/.project.bellocode-clone-deadbeef", withIntermediateDirectories: true)
        let job = try service.clone(url: repo.base.appending(path: "missing-origin").path, into: destination)
        await job.waitUntilDone()
        guard case .failed = job.state else { Issue.record("expected a failure, got \(job.state)"); return }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent).sorted() == [".project.bellocode-clone-deadbeef", "project"])
        let stored = try #require(try await store.preference(GitProjectService.ledgerKey, as: [CloneRecord].self))
        #expect(stored.count == 1 && stored[0].failure != nil && stored[0].staging == nil)
    }

    /// V02: Git ▸ Retry Clone that is refused (the person put a file in the folder) keeps the failed job, its record
    /// and the send refusal; nothing was replaced.
    @Test func aRefusedRetryKeepsTheFailedCloneAndTheSendRefusal() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let destination = repo.base.appending(path: "clones/project").path
        let failed = try service.clone(url: repo.base.appending(path: "missing-origin").path, into: destination)
        await failed.waitUntilDone()
        #expect(await service.sendRefusal(for: destination) != nil)
        try Data("mine\n".utf8).write(to: URL(filePath: destination + "/my-note.txt"))
        #expect(throws: GitError.self) { try service.retry(failed) }
        #expect(service.clones.contains { $0 === failed }, "the failed job stays")
        #expect(service.retryableJob(preferring: destination) === failed)
        let refusal = try #require(await service.sendRefusal(for: destination), "a refused retry must not unblock the send")
        #expect(refusal.contains("clone failed"))
    }

    /// A13: the "did not finish" state is durable: after a relaunch (a new service on the same store) the folder of a
    /// failed clone still refuses a send and Retry Clone is still offered for it, though no job survives.
    @Test func anEndedCloneStillRefusesAfterRelaunch() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let store = try ProjectionStore(location: .inMemory)
        let destination = repo.base.appending(path: "clones/project").path
        do {
            let first = Self.service(repo.runner, store: store)
            await first.start()
            let job = try first.clone(url: repo.base.appending(path: "missing-origin").path, into: destination)
            await job.waitUntilDone()
            guard case .failed = job.state else { Issue.record("expected a failure, got \(job.state)"); return }
        }
        let relaunched = Self.service(repo.runner, store: store)
        await relaunched.start()
        #expect(relaunched.clones.isEmpty)
        let refusal = try #require(await relaunched.sendRefusal(for: destination), "an empty folder from a failed clone never accepts a send")
        #expect(refusal.contains("clone failed"))
        #expect(relaunched.retryableJob(preferring: destination)?.destination == destination)
        #expect(relaunched.retryableJob(preferring: nil)?.destination == destination)
        // A clone that finishes there clears it, durably.
        let good = try relaunched.clone(url: repo.path, into: destination)
        await good.waitUntilDone()
        #expect(good.state == .finished)
        #expect(await relaunched.sendRefusal(for: destination) == nil)
        let stored = try await store.preference(GitProjectService.ledgerKey, as: [CloneRecord].self) ?? []
        #expect(stored.isEmpty)
    }

    /// A13: the display list keeps 16 jobs, but a failed clone whose job left it still refuses a send.
    @Test func anEndedCloneStillRefusesAfterItsJobLeftTheList() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let missing = repo.base.appending(path: "missing-origin").path
        let first = repo.base.appending(path: "clones/first").path
        await (try service.clone(url: missing, into: first)).waitUntilDone()
        for index in 0..<16 { await (try service.clone(url: missing, into: repo.base.appending(path: "clones/p\(index)").path)).waitUntilDone() }
        #expect(service.job(for: first) == nil, "evicted from the display list")
        #expect(await service.sendRefusal(for: first) != nil)
        #expect(service.retryableJob(preferring: first)?.destination == first)
    }

    /// V02: an ordinary file as the destination is refused before anything is listed (it used to leave a job
    /// cloning forever).
    @Test func aFileAsTheDestinationIsRefusedWithoutAJob() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let service = Self.service(repo.runner)
        let destination = repo.base.appending(path: "file-not-folder").path
        try Data("x".utf8).write(to: URL(filePath: destination))
        #expect(throws: GitError.self) { try service.clone(url: repo.path, into: destination) }
        #expect(service.clones.isEmpty)
        #expect(await service.sendRefusal(for: destination) == nil)
    }
}

/// W6, V01: at launch the engine removes a recorded staging folder an interrupted clone left, and nothing else.
@Suite("Leftover clone staging at launch", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct CloneStagingLaunchTests {
    @Test func launchRemovesOnlyRecordedStagingBesideAListedProject() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "bellocode-staging-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let project = base.appending(path: "repos/project").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let stale = base.appending(path: "repos/.project.bellocode-clone-0a1b2c3d").path
        try CloneSafetyTests.ownedStaging(stale, token: "launch-token")
        let unrecorded = base.appending(path: "repos/.project.bellocode-clone-deadbeef").path
        try FileManager.default.createDirectory(atPath: unrecorded, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: URL(filePath: unrecorded + "/my-own-file"))
        let url = base.appending(path: "projection.sqlite")
        do {
            let store = try ProjectionStore(location: .file(url))
            var batch = StoreBatch()
            batch.registry = [ProjectEntry(directory: project, sortOrder: 0, added: .now)]
            try await store.apply(batch)
            try await store.setPreference(GitProjectService.ledgerKey, [
                CloneRecord(url: "https://gitlab.example/g/project.git", destination: project, staging: stale, token: "launch-token", owner: "earlier", started: .now, failure: nil),
            ])
        }
        var configuration = EngineConfiguration(server: .dynamic { nil }, store: .file(url))
        configuration.writeInterval = .milliseconds(5)
        let engine = try Engine(configuration: configuration)
        await engine.start()
        let removed = await waitUntilAsync(timeout: .seconds(20)) { !FileManager.default.fileExists(atPath: stale) }
        #expect(removed, "the recorded staging folder is gone")
        #expect(FileManager.default.fileExists(atPath: project))
        #expect(FileManager.default.contents(atPath: unrecorded + "/my-own-file") == Data("mine\n".utf8))
        #expect(await engine.gitProjects.sendRefusal(for: project) != nil, "the interrupted clone's folder refuses a send")
        await engine.stop()
    }
}
