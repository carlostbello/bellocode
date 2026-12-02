import BelloCore
import Foundation
import Observation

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

    init(url: String, destination: String, name: String) {
        self.url = url
        self.destination = destination
        self.name = name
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
    /// Staging folders of clones running in this process: never removed as leftovers.
    @ObservationIgnored private var activeStaging: Set<String> = []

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
    /// most recent failed or cancelled clone; nil when there is none.
    public func retryableJob(preferring directory: String?) -> GitCloneJob? {
        func retryable(_ job: GitCloneJob) -> Bool { job.state != .cloning && job.state != .finished }
        if let directory, let job = job(for: directory) { return retryable(job) ? job : nil }
        return clones.last(where: retryable)
    }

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
    @discardableResult
    public func clone(url: String, into destination: String) throws -> GitCloneJob {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination), !Self.isEmptyForClone(destination) {
            throw GitError.failed(command: "clone", status: 1, message: "The folder \((destination as NSString).abbreviatingWithTildeInPath) already exists and is not empty.")
        }
        let parent = (destination as NSString).deletingLastPathComponent
        try manager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let job = GitCloneJob(url: url, destination: destination, name: GitRemoteURL(url)?.projectPath ?? (destination as NSString).lastPathComponent)
        clones.append(job)
        if clones.count > 16 { clones.removeFirst(clones.count - 16) }
        let runner = git.runner
        try manager.createDirectory(atPath: destination, withIntermediateDirectories: true)
        let staging = Self.stagingPath(for: destination)
        activeStaging.insert(staging)
        let add = addProject
        Task { await add(destination) }
        job.task = Task { [weak self, weak job] in
            let result: GitCloneJob.State
            do {
                _ = try await runner.run(["clone", "--quiet", "--", url, staging], in: parent, timeout: .seconds(1_800), writableRoots: [parent])
                try Task.checkCancellation()
                try Self.moveIntoPlace(staging, destination)
                result = .finished
            } catch is CancellationError {
                result = .cancelled
            } catch let conflict as CloneConflict {
                result = .failed(conflict.message)
            } catch {
                result = .failed((error as? GitError)?.userMessage ?? "The clone failed.")
            }
            if result != .finished { Self.discardStaging(staging) }
            self?.activeStaging.remove(staging)
            if result == .finished { self?.git.refreshAll(under: destination) }
            job?.finish(result)
        }
        return job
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

    /// Whether `entry` is exactly a staging folder name `stagingPath(for:)` makes for a destination named `name`:
    /// `.<name>.bellocode-clone-` and eight lowercase hexadecimal digits.
    nonisolated static func isStagingName(_ entry: String, forDestinationNamed name: String) -> Bool {
        let prefix = ".\(name).bellocode-clone-"
        guard entry.hasPrefix(prefix) else { return false }
        let suffix = entry.dropFirst(prefix.count)
        return suffix.count == 8 && suffix.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Removes the staging folders a clone left beside these project folders when the app died mid-clone (W6). Only
    /// folders (never a symbolic link) whose name is exactly the pattern for that project's name, and none of a clone
    /// running in this process; anything else is never touched. Returns the paths removed. Called at launch, off the
    /// main actor.
    public func removeLeftoverStaging(projectDirectories: [String]) async -> [String] {
        await Self.removeLeftoverStaging(projectDirectories, keeping: activeStaging)
    }

    @concurrent
    nonisolated static func removeLeftoverStaging(_ projectDirectories: [String], keeping active: Set<String>) async -> [String] {
        var removed: [String] = []
        for destination in Set(projectDirectories.map { ($0 as NSString).standardizingPath }) {
            let parent = (destination as NSString).deletingLastPathComponent
            let name = (destination as NSString).lastPathComponent
            guard !name.isEmpty, name != "/", let entries = try? FileManager.default.contentsOfDirectory(atPath: parent) else { continue }
            for entry in entries where isStagingName(entry, forDestinationNamed: name) {
                let path = (parent as NSString).appendingPathComponent(entry)
                var info = stat()
                guard !active.contains(path), lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
                if (try? FileManager.default.removeItem(atPath: path)) != nil { removed.append(path) }
            }
        }
        return removed.sorted()
    }

    /// Removes a clone's private staging folder (only ever a path made by `stagingPath(for:)`).
    nonisolated static func discardStaging(_ staging: String) {
        guard (staging as NSString).lastPathComponent.contains(".bellocode-clone-") else { return }
        try? FileManager.default.removeItem(atPath: staging)
    }

    /// Why a send must not start work in `directory`, or nil when it may. A clone still running there is waited for
    /// first; afterwards only a finished clone (or no clone at all) lets the send go ahead. A clone that had already
    /// failed or been cancelled before the send refuses too (A13): its folder is empty, not the project.
    public func sendRefusal(for directory: String) async -> String? {
        guard let job = job(for: directory) else { return nil }
        await job.waitUntilDone()
        switch job.state {
        case .finished: return nil
        case .failed(let message):
            // A conflict message already names Retry Clone; say it once.
            let next = message.contains("Retry Clone") ? "" : " Choose Git ▸ Retry Clone, then send again."
            return "The clone failed, so nothing was sent: \(message)\(next)"
        case .cancelled: return "The clone was cancelled, so nothing was sent. Choose Git ▸ Retry Clone, then send again."
        case .cloning: return "The clone has not finished, so nothing was sent."
        }
    }

    /// Starts the same clone again after a failure or cancel.
    @discardableResult
    public func retry(_ job: GitCloneJob) throws -> GitCloneJob {
        clones.removeAll { $0 === job }
        return try clone(url: job.url, into: job.destination)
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
