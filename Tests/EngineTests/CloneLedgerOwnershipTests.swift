import BelloCore
import Foundation
import Synchronization
import Testing

@testable import Engine

/// 1.0.3 W13 (Astra R1, R2): the clone ledger has one owner per database, and a clone's project is listed only once its
/// record is durable; a ledger that cannot be read refuses instead of reading as empty.
@Suite("Clone ledger ownership", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct CloneLedgerOwnershipTests {
    /// A loopback HTTPS endpoint that accepts connections into its backlog and never answers (not even the TLS handshake): a git clone from it stays
    /// running (its staging folder in place) until `close()`, which resets the connection.
    final class SilentServer: Sendable {
        let fd: Int32
        let port: UInt16
        private let closed = Mutex(false)

        init() throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                    bind(fd, pointer, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, pointer, &length) == 0
                }
            }
            guard bound else { Darwin.close(fd); throw POSIXError(.EADDRNOTAVAIL) }
            self.fd = fd
            port = UInt16(bigEndian: address.sin_port)
        }

        var url: String { "https://127.0.0.1:\(port)/group/project.git" }
        /// Closes once: a second close could hit a descriptor reused by something else in this process.
        func close() {
            let already = closed.withLock { value -> Bool in
                defer { value = true }
                return value
            }
            if !already { Darwin.close(fd) }
        }
    }

    /// The projects a service listed.
    @MainActor final class Listed {
        var directories: [String] = []
    }

    static func service(_ runner: GitRunner, store: ProjectionStore?, listed: Listed? = nil) -> GitProjectService {
        let git = GitService(client: { throw GitError.launchFailed("no server") }, store: store, runner: runner)
        return GitProjectService(git: git, provider: { nil }, addProject: { directory in listed?.directories.append(directory) })
    }

    static func stagingFolders(in parent: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []).filter { $0.contains(".bellocode-clone-") }
    }

    /// R1, Astra's case: two launches on one database. The first is cloning (its staging folder holds the clone in
    /// progress) when the second starts. The second must not remove that folder, settle its record or write the
    /// ledger, and it starts no clone of its own; the first clone is unaffected.
    @Test func aSecondLaunchNeverCleansALiveClone() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let url = repo.base.appending(path: "projection.sqlite")
        let server = try SilentServer()
        defer { server.close() }
        let parent = repo.base.appending(path: "clones").path
        let destination = parent + "/project"

        let first = Self.service(repo.runner, store: try ProjectionStore(location: .file(url)))
        await first.start()
        let job = try first.clone(url: server.url, into: destination)
        #expect(await waitUntilAsync(timeout: .seconds(30)) { !Self.stagingFolders(in: parent).isEmpty }, "the clone is running in its staging folder")
        let staging = parent + "/" + (try #require(Self.stagingFolders(in: parent).first))
        #expect(job.state == GitCloneJob.State.cloning)

        let secondStore = try ProjectionStore(location: .file(url))
        let second = Self.service(repo.runner, store: secondStore)
        let removed = await second.start()
        #expect(removed.isEmpty, "the second launch removed \(removed)")
        #expect(FileManager.default.fileExists(atPath: staging + "/" + GitProjectService.ownerFile), "the live clone's staging folder is intact")
        let stored = try #require(try await secondStore.preference(GitProjectService.ledgerKey, as: [CloneRecord].self))
        #expect(stored.count == 1 && stored[0].failure == nil && stored[0].staging == staging, "the live record is not settled")
        #expect(await second.sendRefusal(for: destination) == "The clone has not finished, so nothing was sent.")
        #expect(throws: GitError.self) { try second.clone(url: repo.path, into: parent + "/other") }
        #expect(!FileManager.default.fileExists(atPath: parent + "/other"), "a refused clone leaves no folder")
        #expect(job.state == GitCloneJob.State.cloning, "the first clone is still running")

        server.close()
        await job.waitUntilDone()
        #expect(Self.stagingFolders(in: parent).isEmpty, "the first clone cleaned its own staging folder")
    }

    /// R1: the lease is released when the engine owning it stops, so the next launch settles what it left.
    @Test func theNextLaunchOwnsTheLedgerOnceTheFirstStopped() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let url = repo.base.appending(path: "projection.sqlite")
        let first = Self.service(repo.runner, store: try ProjectionStore(location: .file(url)))
        await first.start()
        first.stop()
        let destination = repo.base.appending(path: "clones/project").path
        let staging = repo.base.appending(path: "clones/.project.bellocode-clone-0a1b2c3d").path
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        try CloneSafetyTests.ownedStaging(staging, token: "token")
        let store = try ProjectionStore(location: .file(url))
        try await store.setPreference(GitProjectService.ledgerKey, [
            CloneRecord(url: "https://gitlab.example/g/p.git", destination: destination, staging: staging, token: "token", owner: "earlier", started: .now, failure: nil),
        ])
        let second = Self.service(repo.runner, store: store)
        #expect(await second.start() == [staging])
        #expect(await second.sendRefusal(for: destination)?.contains("quit before the clone finished") == true)
        _ = first
    }

    /// R2, Astra's case: the first ledger write fails. The clone does not start and its empty folder is never listed
    /// as a project (a relaunch would find it with no record and let a send through); the folder the clone made is
    /// removed. Once the store accepts the record, a clone is listed as before.
    @Test func aCloneWhoseRecordFailsIsNeverListed() async throws {
        let repo = try await TempRepo.make(files: ["README.md": "origin\n"])
        defer { repo.remove() }
        let store = try ProjectionStore(location: .file(repo.base.appending(path: "projection.sqlite")))
        try await store.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_clone_ledger BEFORE INSERT ON app_preference WHEN NEW.key = 'git.unfinishedClones'
                BEGIN SELECT RAISE(ABORT, 'disk I/O error'); END
                """)
        }
        let listed = Listed()
        let service = Self.service(repo.runner, store: store, listed: listed)
        await service.start()
        let destination = repo.base.appending(path: "clones/project").path
        let job = try service.clone(url: repo.path, into: destination)
        await job.waitUntilDone()
        guard case .failed(let message) = job.state else { Issue.record("expected a failure, got \(job.state)"); return }
        #expect(message.contains("could not be recorded"))
        await Task.yield()
        #expect(listed.directories.isEmpty, "the project was listed without its durable guard")
        #expect(!FileManager.default.fileExists(atPath: destination), "the empty folder the clone made is gone")
        #expect(try await store.preference(GitProjectService.ledgerKey, as: [CloneRecord].self) == nil)

        try await store.writer.write { db in try db.execute(sql: "DROP TRIGGER refuse_clone_ledger") }
        let good = try service.clone(url: repo.path, into: destination)
        await good.waitUntilDone()
        #expect(good.state == .finished)
        #expect(await waitUntilAsync(timeout: .seconds(10)) { listed.directories == [destination] })
    }

    /// R2: a ledger that cannot be read is unknown, not empty. A send to a folder that is not a repository refuses with
    /// the reason, a repository is still sendable, no clone starts, and the stored records are left as they were.
    @Test func anUnreadableLedgerRefusesInsteadOfReadingEmpty() async throws {
        let repo = try await TempRepo.make()
        defer { repo.remove() }
        let store = try ProjectionStore(location: .inMemory)
        try await store.setPreference(GitProjectService.ledgerKey, ["not": "a list of clones"])
        let service = Self.service(repo.runner, store: store)
        await service.start()
        let empty = repo.base.appending(path: "clones/project").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        let refusal = try #require(await service.sendRefusal(for: empty), "an unknown folder must not read as a finished clone")
        #expect(refusal.contains("could not read its record of unfinished clones"))
        #expect(await service.sendRefusal(for: repo.path) == nil, "a repository the person opened is theirs")
        #expect(throws: GitError.self) { try service.clone(url: repo.path, into: repo.base.appending(path: "clones/new").path) }
        #expect(try await store.preference("git.unfinishedClones", as: [String: String].self) == ["not": "a list of clones"])
    }
}
