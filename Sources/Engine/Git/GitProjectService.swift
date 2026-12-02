import BelloCore
import Foundation
import Observation
import os

/// One background clone (T3 Code: "the project opens right away while the clone runs in the background: you can write
/// your first prompt, and sending waits until the files are in place").
@MainActor
@Observable
public final class GitCloneJob: Identifiable {
    public enum State: Sendable, Equatable {
        case cloning
        case finished
        case failed(String)
        case cancelled
    }

    public let id = UUID()
    public let url: String
    public let destination: String
    /// `group/project` for display.
    public let name: String
    public private(set) var state: State = .cloning
    public let started = ContinuousClock.now
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    init(url: String, destination: String, name: String, state: State = .cloning) {
        self.url = url
        self.destination = destination
        self.name = name
        self.state = state
    }

    public var isFinished: Bool { state == .finished }

    func finish(_ state: State) {
        self.state = state
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    /// Returns once the clone ended (any outcome); `state` says how. A send waits here.
    public func waitUntilDone() async {
        if state != .cloning { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func cancel() { task?.cancel() }
}

/// Clone from GitLab, publish to GitLab, and new projects from scratch (docs/features/git-parity.md rows 19, 20, 22).
/// git runs confined on the host; HTTPS authentication goes through the app's credential helper.
@MainActor
@Observable
public final class GitProjectService {
    public private(set) var clones: [GitCloneJob] = []
    @ObservationIgnored let git: GitService
    @ObservationIgnored let provider: @MainActor () -> GitLabProvider?
    @ObservationIgnored let addProject: @MainActor (String) async -> Void
    /// Every clone that has not finished, by standardized destination (V01, V02, A13): the durable authority for
    /// "this folder is not the project yet" and for which staging folder the app created. Kept in the store
    /// (`git.unfinishedClones`) so it survives relaunch, Retry and the 16-job display cap. A finished clone removes
    /// its record; a failed or cancelled one keeps it (with the reason) until a retry finishes.
    @ObservationIgnored private(set) var unfinished: [String: CloneRecord] = [:]
    /// Identifies this service's clones in the ledger. A record of another owner was left by an earlier launch: only
    /// the holder of the ledger's lease (`claimLedger`) settles records, and no other service runs clones, so another
    /// owner's clone cannot still be running (R1).
    @ObservationIgnored let owner = UUID().uuidString
    /// Sole ownership of the ledger and of launch cleanup for this data (R1): nil until claimed, or when another
    /// launch on the same database holds it (then this service never settles, removes, writes or clones).
    @ObservationIgnored private var lease: CloneLedgerLease?
    /// Whether this service owns the ledger; nil until first asked.
    @ObservationIgnored private var ownsLedger: Bool?
    /// The stored ledger could not be read at launch (R2): which folders are unfinished clones is unknown, so a send to
    /// a folder that is not a repository refuses, and no clone starts (its save would overwrite the unread records).
    @ObservationIgnored private(set) var ledgerUnreadable = false
    @ObservationIgnored private var loading: Task<[String], Never>?
    @ObservationIgnored private var saving: Task<Bool, Never>?
    static let ledgerKey = "git.unfinishedClones"
    /// Records kept at most. A new clone past it is refused with a reason (rule 5), never a record dropped.
    static let ledgerLimit = 64
    static let log = Logger(subsystem: "dev.bellocode.engine", category: "clone")

    init(git: GitService, provider: @escaping @MainActor () -> GitLabProvider?, addProject: @escaping @MainActor (String) async -> Void) {
        self.git = git
        self.provider = provider
        self.addProject = addProject
    }

    /// `~/BelloCode/<host>/<group>/<project>` (ghq-style layout; editable before cloning).
    public static func defaultDestination(for url: String, home: String = NSHomeDirectory()) -> String? {
        guard let parsed = GitRemoteURL(url) else { return nil }
        return (home as NSString).appendingPathComponent("BelloCode/\(parsed.host)/\(parsed.projectPath)")
    }

    public func job(for directory: String) -> GitCloneJob? { clones.last { $0.destination == directory } }

    /// The clone Git ▸ Retry Clone starts again: the one for `directory` when it failed or was cancelled, otherwise the
    /// most recent failed or cancelled clone; nil when there is none. A clone that did not finish in an earlier launch,
    /// or whose job left the display list, comes from its durable record.
    public func retryableJob(preferring directory: String?) -> GitCloneJob? {
        func retryable(_ job: GitCloneJob) -> Bool { job.state != .cloning && job.state != .finished }
        if let directory {
            if let job = job(for: directory) { return retryable(job) ? job : nil }
            return unfinished[Self.key(directory)].flatMap(Self.restoredJob)
        }
        if let job = clones.last(where: retryable) { return job }
        return unfinished.values.filter { $0.failure != nil }.max { $0.started < $1.started }.flatMap(Self.restoredJob)
    }

    private static func restoredJob(_ record: CloneRecord) -> GitCloneJob? {
        guard let failure = record.failure else { return nil }
        return GitCloneJob(
            url: record.url, destination: record.destination, name: GitRemoteURL(record.url)?.projectPath ?? (record.destination as NSString).lastPathComponent,
            state: .failed(failure))
    }

    nonisolated static func key(_ directory: String) -> String { (directory as NSString).standardizingPath }

    public func searchProjects(_ instance: GitLabInstance, search: String) async throws -> [GitLabProjectSummary] {
        guard let provider = provider() else { return [] }
        return try await provider.searchProjects(instance, search: search)
    }

    /// Starts cloning `url` into `destination` (which must not exist or be empty) and returns at once. The project is
    /// added to the sidebar at once (T3 Code: it opens right away); `sendRefusal(for:)` lets the composer's send wait
    /// for the files. A failed clone leaves the project listed with the job's error and Retry.
    ///
    /// git clones into a private staging folder beside the destination, never into the destination itself (A01). Only
    /// a complete clone is moved into place, with one `rename(2)`, which succeeds only while the destination is still
    /// empty. Anything the person (or an editor) put there meanwhile is never touched: the clone then fails with a
    /// conflict. Cleanup after any failure removes the staging folder and nothing else.
    ///
    /// Before git runs, the clone is recorded in the store with its staging path and a random token; the staging
    /// folder is created by the app and holds that token in `.bellocode-clone-owner` (git clones into its `repo`
    /// subfolder). Launch cleanup removes only a recorded staging folder whose owner file holds the recorded token
    /// (V01). Everything is checked before anything changes: a refused clone leaves no job, folder or record (V02).
    @discardableResult
    public func clone(url: String, into destination: String) throws -> GitCloneJob {
        let manager = FileManager.default
        let key = Self.key(destination)
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: destination, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw GitError.failed(command: "clone", status: 1, message: "\((destination as NSString).abbreviatingWithTildeInPath) is a file, not a folder.")
            }
            guard Self.isEmptyForClone(destination) else {
                throw GitError.failed(command: "clone", status: 1, message: "The folder \((destination as NSString).abbreviatingWithTildeInPath) already exists and is not empty.")
            }
        }
        if let current = unfinished[key], current.failure == nil {
            throw GitError.failed(command: "clone", status: 1, message: "\((destination as NSString).abbreviatingWithTildeInPath) is already being cloned.")
        }
        if let refusal = ledgerRefusal() { throw GitError.failed(command: "clone", status: 1, message: refusal) }
        if unfinished[key] == nil, unfinished.count >= Self.ledgerLimit {
            pruneRecordsWithoutFolders()
            if unfinished.count >= Self.ledgerLimit {
                throw GitError.failed(
                    command: "clone", status: 1,
                    message: "\(unfinished.count) clones that did not finish are still listed. Retry them or delete their empty folders first.")
            }
        }
        let parent = (destination as NSString).deletingLastPathComponent
        let createdDestination = !manager.fileExists(atPath: destination)
        try manager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: destination, withIntermediateDirectories: true)
        let job = GitCloneJob(url: url, destination: destination, name: GitRemoteURL(url)?.projectPath ?? (destination as NSString).lastPathComponent)
        clones.append(job)
        if clones.count > 16 { clones.removeFirst(clones.count - 16) }
        let runner = git.runner
        let staging = Self.stagingPath(for: destination)
        let token = UUID().uuidString
        unfinished[key] = CloneRecord(url: url, destination: destination, staging: staging, token: token, owner: owner, started: .now, failure: nil)
        let add = addProject
        job.task = Task { [weak self, weak job] in
            let result: GitCloneJob.State
            do {
                // Recorded before the staging folder exists: launch cleanup can always tell it is the app's.
                guard await self?.save() == true else {
                    // Never listed (R2): without its durable record a relaunch would take the empty folder for the
                    // project. The folder is removed only if the app made it and it is still empty.
                    if createdDestination { rmdir(destination) }
                    throw CloneConflict(message: "The clone could not be recorded, so it was not started and the folder was not added. Choose Git ▸ Retry Clone.")
                }
                // Listed only now that its record (the first-send guard) is durable (R2); it still opens at once.
                Task { await add(destination) }
                try Task.checkCancellation()
                try Self.createStaging(staging, token: token)
                _ = try await runner.run(["clone", "--quiet", "--", url, Self.stagedRepository(staging)], in: parent, timeout: .seconds(1_800), writableRoots: [parent])
                try Task.checkCancellation()
                try Self.moveIntoPlace(Self.stagedRepository(staging), destination)
                result = .finished
            } catch is CancellationError {
                result = .cancelled
            } catch let conflict as CloneConflict {
                result = .failed(conflict.message)
            } catch {
                result = .failed((error as? GitError)?.userMessage ?? "The clone failed.")
            }
            Self.discardStaging(staging, token: token)
            self?.recordOutcome(result, key: key, token: token)
            if result == .finished { self?.git.refreshAll(under: destination) }
            job?.finish(result)
            _ = await self?.save()
        }
        return job
    }

    /// The clone's record after it ended: a finished clone has none, an ended one keeps its reason (A13). A record
    /// replaced since (another clone of the destination) is left alone.
    private func recordOutcome(_ result: GitCloneJob.State, key: String, token: String) {
        guard var record = unfinished[key], record.token == token else { return }
        switch result {
        case .finished: unfinished[key] = nil
        case .failed(let message):
            record.failure = message
            record.staging = nil
            unfinished[key] = record
        case .cancelled, .cloning:
            record.failure = Self.cancelledReason
            record.staging = nil
            unfinished[key] = record
        }
    }

    nonisolated static let cancelledReason = "The clone was cancelled."
    nonisolated static let interruptedReason = "BelloCode quit before the clone finished."

    // MARK: Ledger

    /// Loads the unfinished clones and settles the ones an earlier launch left (W6, V01): a recorded staging folder is
    /// removed only when it is a real folder (never a link) whose owner file holds the recorded token; anything else is
    /// left where it is. Such a clone is then a failed one ("quit before it finished"), so its empty folder refuses a
    /// send until a retry finishes (A13). Records whose folder is gone are dropped. Returns the staging folders removed.
    /// Called once at launch; the work runs off the main actor.
    @discardableResult
    public func start() async -> [String] { await beginLoading().value }

    /// Starts the launch load (once; later calls return the same task). Synchronous, so a send asked for right after
    /// launch already waits for it.
    @discardableResult
    public func beginLoading() -> Task<[String], Never> {
        if let loading { return loading }
        let owns = claimLedger()
        let task = Task<[String], Never> { [weak self] in
            guard let self, let store = self.git.store else { return [] }
            let stored: [CloneRecord]
            do {
                stored = try await store.preference(Self.ledgerKey, as: [CloneRecord].self) ?? []
            } catch {
                // Unknown is not empty (R2): sends to folders that are not repositories refuse, and no clone starts.
                Self.log.error("the unfinished clone records are unreadable; none were settled")
                self.ledgerUnreadable = true
                return []
            }
            guard owns else {
                // Another launch owns these records and may be running their clones (R1): they are read, so their
                // folders refuse a send here, but nothing is settled, removed or written.
                Self.log.error("another launch owns the clone records; none were settled")
                for record in stored where self.unfinished[Self.key(record.destination)] == nil {
                    self.unfinished[Self.key(record.destination)] = record
                }
                return []
            }
            let settled = await Self.settle(stored, owner: self.owner)
            for record in settled.records where self.unfinished[Self.key(record.destination)] == nil {
                self.unfinished[Self.key(record.destination)] = record
            }
            if settled.records != stored {
                let snapshot = self.unfinished.values.sorted { $0.destination < $1.destination }
                if (try? await store.setPreference(Self.ledgerKey, snapshot)) == nil {
                    Self.log.error("the settled clone records could not be saved")
                }
            }
            return settled.removed
        }
        loading = task
        return task
    }

    @concurrent
    nonisolated static func settle(_ records: [CloneRecord], owner: String) async -> (records: [CloneRecord], removed: [String]) {
        var kept: [CloneRecord] = []
        var removed: [String] = []
        for var record in records where record.owner != owner {
            if let staging = record.staging {
                if removeOwnedStaging(staging, token: record.token) { removed.append(staging) }
                record.staging = nil
            }
            if record.failure == nil { record.failure = interruptedReason }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: record.destination, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            kept.append(record)
        }
        return (kept, removed.sorted())
    }

    /// Drops ended records whose destination folder no longer exists (nothing is left to send into).
    private func pruneRecordsWithoutFolders() {
        for (key, record) in unfinished where record.failure != nil {
            var isDirectory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: record.destination, isDirectory: &isDirectory) || !isDirectory.boolValue { unfinished[key] = nil }
        }
        Task { _ = await save() }
    }

    /// Writes the ledger, after the launch load and after every earlier write (each write takes the newest state when
    /// it runs, so the last one always reflects every change made before it was asked for). True when it is durable
    /// (or there is no store).
    private func save() async -> Bool {
        guard let store = git.store else { return true }
        let previous = saving
        let loading = loading
        let task = Task<Bool, Never> { [weak self] in
            _ = await previous?.value
            _ = await loading?.value
            // Never over records this service does not own or could not read (R1, R2).
            guard let self, self.ledgerRefusal(claiming: false) == nil else { return false }
            let snapshot = self.unfinished.values.sorted { $0.destination < $1.destination }
            do {
                try await store.setPreference(Self.ledgerKey, snapshot)
                return true
            } catch {
                Self.log.error("the unfinished clone records could not be saved")
                return false
            }
        }
        saving = task
        return await task.value
    }

    /// Claims sole ownership of the ledger for this database (R1), once: true with no store or an in-memory one (no
    /// other launch can open it), else whether this service holds the lease beside the database file. Launch cleanup
    /// starts before the server's data lock, so it cannot rely on that one.
    private func claimLedger() -> Bool {
        if let ownsLedger { return ownsLedger }
        var owns = true
        if case .file(let url) = git.store?.location {
            lease = CloneLedgerLease.acquire(url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".clones.lock").path)
            owns = lease != nil
        }
        ownsLedger = owns
        return owns
    }

    /// Why no clone may start or be recorded now (R1, R2), or nil. Without `claiming`, an unclaimed ledger (after
    /// `stop`) refuses too: a clone cancelled by the stop never writes over the next launch's records.
    private func ledgerRefusal(claiming: Bool = true) -> String? {
        if ledgerUnreadable {
            return "BelloCode could not read its record of unfinished clones, so no clone was started (it would overwrite that record). Quit and reopen BelloCode, then try again."
        }
        if !(claiming ? claimLedger() : ownsLedger == true) {
            return "Another BelloCode is using the same local data, so the clone was not started there. Quit the other one, then try again."
        }
        return nil
    }

    /// The engine stopped: running clones are cancelled and the ledger's lease is released, so a later launch on the
    /// same data owns it and settles what is left (no clone of this service runs on after that).
    func stop() {
        for job in clones where job.state == .cloning { job.cancel() }
        lease = nil
        ownsLedger = nil
        loading = nil
        ledgerUnreadable = false
    }

    /// A folder only this clone uses: hidden, beside the destination (same volume, so the final move is a rename).
    nonisolated static func stagingPath(for destination: String) -> String {
        let parent = (destination as NSString).deletingLastPathComponent
        let name = (destination as NSString).lastPathComponent
        return (parent as NSString).appendingPathComponent(".\(name).bellocode-clone-\(UUID().uuidString.prefix(8).lowercased())")
    }

    struct CloneConflict: Error {
        let message: String
    }

    /// Finder's folder metadata: Finder (or the app, showing the folder) may write it into the opened destination. It is
    /// the only entry a destination may hold and still count as empty; it is removed before the clone is moved in.
    nonisolated static let finderMetadata = ".DS_Store"

    /// Whether `directory` is empty but for Finder's `.DS_Store`.
    nonisolated static func isEmptyForClone(_ directory: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).allSatisfy { $0 == finderMetadata }
    }

    /// Replaces the (empty) destination folder with the finished clone in one `rename(2)`. POSIX allows that only
    /// while the destination is an empty directory (or absent), so content added there is never replaced. A `.DS_Store`
    /// alone is removed first (a regular file only, by `unlink`); Finder may write it again before the rename, so that
    /// case is retried a few times.
    nonisolated static func moveIntoPlace(_ staging: String, _ destination: String) throws {
        var code: Int32 = 0
        for _ in 0..<3 {
            removeFinderMetadata(destination)
            if rename(staging, destination) == 0 { return }
            code = errno
            guard code == ENOTEMPTY || code == EEXIST, isEmptyForClone(destination) else { break }
        }
        if code == ENOTEMPTY || code == EEXIST {
            throw CloneConflict(message: "Files were added to \((destination as NSString).abbreviatingWithTildeInPath) while it was cloning, so the clone was not put there and nothing in the folder was changed. Move those files elsewhere, then choose Git ▸ Retry Clone.")
        }
        throw CloneConflict(message: "The clone finished but could not be moved into \((destination as NSString).abbreviatingWithTildeInPath) (\(String(cString: strerror(code)))). Nothing in the folder was changed.")
    }

    /// Removes `directory/.DS_Store` when it is the folder's only entry and a regular file; nothing else, ever.
    nonisolated static func removeFinderMetadata(_ directory: String) {
        guard (try? FileManager.default.contentsOfDirectory(atPath: directory)) == [finderMetadata] else { return }
        let path = (directory as NSString).appendingPathComponent(finderMetadata)
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return }
        unlink(path)
    }

    /// The owner file the app writes into a staging folder it created; it holds the clone's recorded token.
    nonisolated static let ownerFile = ".bellocode-clone-owner"

    /// Where git clones inside the staging folder (the folder itself holds the owner file, so git cannot use it).
    nonisolated static func stagedRepository(_ staging: String) -> String { (staging as NSString).appendingPathComponent("repo") }

    /// Creates the staging folder (never an existing one: `mkdir` fails if anything has the name) and its owner file.
    nonisolated static func createStaging(_ staging: String, token: String) throws {
        guard mkdir(staging, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let owner = (staging as NSString).appendingPathComponent(ownerFile)
        let descriptor = open(owner, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        let bytes = Array(token.utf8)
        guard write(descriptor, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
    }

    /// Whether `staging` is provably the staging folder of the clone with `token`: a staging-named folder (not a
    /// symbolic link) holding a regular owner file (not a link) whose content is exactly the token.
    nonisolated static func ownsStaging(_ staging: String, token: String) -> Bool {
        guard (staging as NSString).lastPathComponent.contains(".bellocode-clone-"), !token.isEmpty else { return false }
        var info = stat()
        guard lstat(staging, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        let owner = (staging as NSString).appendingPathComponent(ownerFile)
        let descriptor = open(owner, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == off_t(token.utf8.count) else { return false }
        var buffer = [UInt8](repeating: 0, count: token.utf8.count)
        guard read(descriptor, &buffer, buffer.count) == buffer.count else { return false }
        return buffer == Array(token.utf8)
    }

    /// Removes `staging` when it is provably this clone's (`ownsStaging`); anything else is left untouched. Returns
    /// whether it was removed.
    @discardableResult
    nonisolated static func removeOwnedStaging(_ staging: String, token: String) -> Bool {
        guard ownsStaging(staging, token: token) else { return false }
        return (try? FileManager.default.removeItem(atPath: staging)) != nil
    }

    /// Removes a clone's private staging folder after it ended (only one it provably created).
    nonisolated static func discardStaging(_ staging: String, token: String) {
        removeOwnedStaging(staging, token: token)
    }

    /// Why a send must not start work in `directory`, or nil when it may. A clone still running there is waited for
    /// first; afterwards only a finished clone (or no clone at all) lets the send go ahead. A clone that failed, was
    /// cancelled or was cut short by a quit refuses, whenever it ended (A13): its folder is not the project. The
    /// authority is the durable record, so neither a relaunch, a refused retry nor the display cap lets a send through.
    /// A folder the person made a repository themselves (it has `.git`) is theirs and may be sent to.
    public func sendRefusal(for directory: String) async -> String? {
        _ = await loading?.value
        if let job = job(for: directory) { await job.waitUntilDone() }
        let isRepository = FileManager.default.fileExists(atPath: (directory as NSString).appendingPathComponent(".git"))
        guard let record = unfinished[Self.key(directory)] else {
            // The records could not be read (R2): an empty folder may be a clone that did not finish. Fail closed.
            if ledgerUnreadable, !isRepository {
                return "BelloCode could not read its record of unfinished clones, so it cannot tell whether this folder is a clone that did not finish. Nothing was sent. Quit and reopen BelloCode, then send again."
            }
            return nil
        }
        guard let message = record.failure else { return "The clone has not finished, so nothing was sent." }
        if FileManager.default.fileExists(atPath: (record.destination as NSString).appendingPathComponent(".git")) { return nil }
        if message == Self.cancelledReason { return "The clone was cancelled, so nothing was sent. Choose Git ▸ Retry Clone, then send again." }
        // A conflict message already names Retry Clone; say it once.
        let next = message.contains("Retry Clone") ? "" : " Choose Git ▸ Retry Clone, then send again."
        return "The clone failed, so nothing was sent: \(message)\(next)"
    }

    /// Starts the same clone again after a failure or cancel. The new clone replaces the old job only once it has
    /// started; a refused retry throws and leaves the failed job and its record as they were (V02).
    @discardableResult
    public func retry(_ job: GitCloneJob) throws -> GitCloneJob {
        let again = try clone(url: job.url, into: job.destination)
        clones.removeAll { $0 === job }
        return again
    }

    /// Creates a private project on `instance`, adds it as `origin` (HTTPS) and pushes the current branch when there
    /// are commits. Refuses when the repository already has `origin`.
    public func publish(directory: String, instance: GitLabInstance, name: String, path: String, namespaceID: Int?) async throws -> GitLabProjectSummary {
        guard let provider = provider() else { throw ForgeError.noInstance(instance.baseURL) }
        let repository = GitRepository(directory: directory, runner: git.runner)
        if try await repository.remoteURL() != nil {
            throw GitError.failed(command: "publish", status: 1, message: "This repository already has an origin remote.")
        }
        let created = try await provider.createProject(instance, name: name, path: path, namespaceID: namespaceID)
        try await repository.addRemote("origin", url: created.httpURL)
        let status = try await repository.status(limit: 1)
        if status.head != nil, let branch = status.branch {
            try await repository.push(branch: branch, setUpstream: true)
        }
        git.refreshAll(under: directory)
        return created
    }

    /// A new folder `parent/<slug>` with `git init`, a README and a first commit (when an identity is configured),
    /// added as a project. Returns the folder.
    public func createProject(named name: String, in parent: String) async throws -> String {
        let slug = WorktreeService.slug(name, prefix: "")
        let directory = (parent as NSString).appendingPathComponent(slug)
        if FileManager.default.fileExists(atPath: directory) {
            throw GitError.failed(command: "init", status: 1, message: "A folder named \(slug) already exists there.")
        }
        var runner = git.runner
        runner.writableRoots.append(parent)
        _ = try await GitRepository.initialise(at: directory, readme: "# \(name)\n", runner: runner)
        await addProject(directory)
        return directory
    }
}

/// One clone that has not finished (`GitProjectService.unfinished`): its record in the store.
struct CloneRecord: Codable, Sendable, Equatable {
    var url: String
    var destination: String
    /// The staging folder the app created (and the only one launch cleanup may remove), while it may exist.
    var staging: String?
    /// Written into the staging folder's owner file: proof the folder is this clone's.
    var token: String
    /// The process (`GitProjectService.owner`) that runs or ran it.
    var owner: String
    var started: Date
    /// Why it did not finish; nil while it runs.
    var failure: String?
}

/// Sole ownership of one database's clone ledger and launch cleanup (R1): `flock` on a private file beside the database,
/// held for the engine's life. A second launch on the same data does not get it, so it never removes a live clone's
/// staging folder or rewrites its record. The kernel releases it when the process exits, so a crash never leaves it held.
final class CloneLedgerLease {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    /// The lease, or nil when another holder has it or the file cannot be opened as a private regular file.
    static func acquire(_ path: String) -> CloneLedgerLease? {
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return CloneLedgerLease(fd: fd)
    }

    deinit { close(fd) }
}
