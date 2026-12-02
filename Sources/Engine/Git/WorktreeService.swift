import Darwin
import Foundation

/// What to create: a new branch from a base (or an existing branch) checked out in its own folder.
public struct WorktreeCreation: Sendable, Hashable {
    /// The project's main checkout.
    public var projectDirectory: String
    /// The branch to create (or check out, with `useExistingBranch`).
    public var branch: String
    /// The base branch or ref the new branch starts from (`main`).
    public var base: String
    /// Fetch the base from `origin` first and start from `origin/<base>`.
    public var startFromOrigin: Bool
    /// The folder that receives the worktree (a subfolder named after the branch is created in it).
    public var parentDirectory: String
    /// Clone unchanged files with APFS copy-on-write when the base is the main checkout's HEAD.
    public var copyOnWrite: Bool
    /// Runs in the new worktree after checkout (`zsh -lc`), for example "npm install".
    public var setupScript: String?
    public var useExistingBranch: Bool

    public init(
        projectDirectory: String, branch: String, base: String, startFromOrigin: Bool = false, parentDirectory: String,
        copyOnWrite: Bool = true, setupScript: String? = nil, useExistingBranch: Bool = false
    ) {
        self.projectDirectory = projectDirectory
        self.branch = branch
        self.base = base
        self.startFromOrigin = startFromOrigin
        self.parentDirectory = parentDirectory
        self.copyOnWrite = copyOnWrite
        self.setupScript = setupScript
        self.useExistingBranch = useExistingBranch
    }
}

/// The outcome of a setup script.
public struct WorktreeSetupResult: Sendable, Hashable {
    public var exitCode: Int32
    /// Combined output, at most about 8 KB: the beginning and the end, with a marked cut between them when longer.
    public var output: String
    public var duration: Duration
    /// Bytes left out of `output` (0 when it is complete). Shown with the result, never silent.
    public var omittedBytes: Int = 0
    public var succeeded: Bool { exitCode == 0 }

    public init(exitCode: Int32, output: String, duration: Duration, omittedBytes: Int = 0) {
        self.exitCode = exitCode
        self.output = output
        self.duration = duration
        self.omittedBytes = omittedBytes
    }

    /// Keeps the first and last `limit / 2` bytes of `text` (at line-safe UTF-8 boundaries), marking the cut. An early
    /// failure survives later noise (M6 in docs/reviews/M3-M6-review.md).
    public static func headAndTail(_ text: String, limit: Int = 8_192, alreadyOmitted: Int = 0) -> (text: String, omitted: Int) {
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return (text, alreadyOmitted) }
        let half = limit / 2
        let head = String(decoding: bytes.prefix(half), as: UTF8.self)
        let tail = String(decoding: bytes.suffix(half), as: UTF8.self)
        let omitted = bytes.count - 2 * half + alreadyOmitted
        return (head + "\n[… \(omitted) bytes of output omitted …]\n" + tail, omitted)
    }
}

public struct CreatedWorktree: Sendable, Hashable {
    public var directory: String
    public var branch: String
    /// The ref the branch started from (`main` or `origin/main`).
    public var baseRef: String
    public var baseCommit: String
    /// Files cloned copy-on-write (0 when a normal checkout was used).
    public var clonedFiles: Int
    public var setup: WorktreeSetupResult?
    public var duration: Duration
}

/// A removed worktree, with what is needed to bring it back (Undo).
public struct RemovedWorktree: Sendable, Hashable {
    public var directory: String
    public var projectDirectory: String
    public var branch: String?
    public var head: String
    public var branchDeleted: Bool
    /// Where the worktree's own files (uncommitted, untracked and ignored) were moved on removal, normally a folder in
    /// the Trash; `restore` moves them back. Nil when the worktree held nothing beyond its commits.
    public var heldContents: String? = nil
}

/// Files in a worktree that exist nowhere else: uncommitted changes (including untracked files) and ignored files
/// such as `.env`, local databases or build output.
public struct WorktreeContents: Sendable, Hashable {
    public var uncommitted: Int
    /// Ignored entries; an ignored folder counts once.
    public var ignored: Int
    /// A few of the paths, for the confirmation.
    public var examples: [String]
    public var isEmpty: Bool { uncommitted == 0 && ignored == 0 }

    /// "2 uncommitted files and 1 ignored item".
    public var summary: String {
        var parts: [String] = []
        if uncommitted > 0 { parts.append("\(uncommitted) uncommitted file\(uncommitted == 1 ? "" : "s")") }
        if ignored > 0 { parts.append("\(ignored) ignored item\(ignored == 1 ? "" : "s")") }
        return parts.isEmpty ? "no files of its own" : parts.joined(separator: " and ")
    }
}

public enum WorktreeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The worktree holds uncommitted, untracked or ignored files; removing it needs `force` (they go to the Trash).
    case filesAtRisk(WorktreeContents)
    /// The worktree was restored, but the files moved aside at removal are gone (the Trash was emptied).
    case heldContentsMissing(String)
    case branchExists(String)
    case directoryExists(String)
    case baseNotFound(String)
    case fetchFailed(String)
    case notAWorktree(String)
    /// No container runner: setup scripts never run on the host (S1). The script was not run.
    case setupNeedsContainer
    /// Undo restored the checkout and its files, but the staged versions saved at removal are neither in the
    /// repository nor in the hold's pack (a hold from an earlier release, or a damaged one); the index was reset to the
    /// branch's commit.
    case stagedVersionsLost(String)
    /// The worktree has initialized submodules whose repositories Git keeps inside the worktree's own admin folder
    /// (`.git/worktrees/<name>/modules`). Removing the worktree deletes that folder, and with it any submodule commits
    /// that exist nowhere else, which the hold cannot bring back (B1). Nothing was moved or removed.
    case submoduleRepositories([String])
    /// The worktree's admin folder (`<common git dir>/worktrees/<id>`), which `git worktree remove` deletes, could not
    /// be identified, so whether it holds submodule repositories is unknown (B1). Nothing was moved or removed.
    case adminFolderUnknown(String)

    public var description: String { userMessage }

    public var userMessage: String {
        switch self {
        case .filesAtRisk(let contents): "The worktree has \(contents.summary)."
        case .heldContentsMissing(let path):
            "The checkout was restored, but its own files are no longer at \((path as NSString).abbreviatingWithTildeInPath)."
        case .branchExists(let name): "A branch named “\(name)” already exists."
        case .directoryExists(let path): "A folder already exists at \((path as NSString).abbreviatingWithTildeInPath)."
        case .baseNotFound(let ref): "The base “\(ref)” was not found."
        case .fetchFailed(let message): "Could not fetch from origin: \(message)"
        case .notAWorktree: "This folder is not a worktree of the project."
        case .stagedVersionsLost:
            "The checkout and its files were restored, but what was staged could not be: git no longer has those versions. The index now matches the branch's last commit."
        case .submoduleRepositories(let names):
            "The worktree has \(names.count == 1 ? "an initialized submodule" : "initialized submodules") (\(names.map { "“\($0)”" }.joined(separator: ", "))) whose repository Git keeps inside the worktree's own Git folder. Removing the worktree would delete \(names.count == 1 ? "that repository" : "those repositories"), including commits that exist nowhere else, and Undo could not bring them back. Nothing was removed. Push or copy the submodule's commits first, then remove the worktree with Git (git worktree remove --force)."
        case .adminFolderUnknown:
            "BelloCode could not find which of the repository's Git folders belongs to this worktree, so it cannot tell whether removing it would delete submodule commits. Nothing was removed. Run git worktree repair in the project, or remove the worktree with Git."
        case .setupNeedsContainer:
            "Setup scripts run only in the project's container, and container execution is not available in this build. The script was not run."
        }
    }
}

/// Creates and removes worktrees with git directly (not opencode's worktree API, which always checks out a detached
/// HEAD in a randomly named folder and cannot start a new branch from a chosen base or from origin; see
/// docs/features/diff-git.md). Callers ask opencode to `refreshWorktrees` afterwards so it adopts the folder.
public struct WorktreeService: Sendable {
    public internal(set) var runner: GitRunner
    /// Moves a folder somewhere recoverable and returns its new location. Defaults to the Trash; tests use a holding
    /// folder of their own.
    let recycle: @Sendable (URL) throws -> URL
    /// Runs setup scripts somewhere other than the host: the engine routes them into the project's container
    /// (docs/features/containers.md). Nil without container execution (mock mode, development attach, tests): setup
    /// scripts are then refused, never run on the host.
    public var setupRunner: (@Sendable (_ script: String, _ worktree: String, _ project: String) async throws -> WorktreeSetupResult)?

    public init(runner: GitRunner = GitRunner()) {
        self.init(runner: runner, recycle: WorktreeService.moveToTrash)
    }

    init(runner: GitRunner, recycle: @escaping @Sendable (URL) throws -> URL) {
        self.runner = runner
        self.recycle = recycle
    }

    static func moveToTrash(_ url: URL) throws -> URL {
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return (resulting as URL?) ?? url
    }

    // MARK: Names

    /// A branch-name slug from free text: lowercase ASCII letters, digits and dashes, at most 48 characters, with an
    /// optional prefix ("bellocode/fix-login-bug"). Empty text gives "<prefix>work".
    public static func slug(_ text: String, prefix: String = "bellocode/") -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var slug = ""
        var pendingDash = false
        for scalar in folded.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                if pendingDash, !slug.isEmpty { slug.append("-") }
                pendingDash = false
                slug.unicodeScalars.append(scalar)
                if slug.count >= 48 { break }
            } else {
                pendingDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return prefix + (slug.isEmpty ? "work" : slug)
    }

    /// `name`, or `name-2`, `name-3`… when a local branch with that name exists.
    public func uniqueBranchName(_ name: String, in projectDirectory: String) async throws -> String {
        let repository = GitRepository(directory: projectDirectory, runner: runner)
        var candidate = name
        var suffix = 2
        while try await repository.resolves("refs/heads/\(candidate)") {
            candidate = "\(name)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// The folder for a branch's worktree: `<parent>/<branch with / replaced by ->`.
    public static func folder(for branch: String, in parent: String) -> String {
        (parent as NSString).appendingPathComponent(branch.replacingOccurrences(of: "/", with: "-"))
    }

    // MARK: Create

    public func create(_ request: WorktreeCreation) async throws -> CreatedWorktree {
        let start = ContinuousClock.now
        // A setup script needs the container runner: refuse before creating anything rather than half-create.
        if request.setupScript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false, setupRunner == nil {
            throw WorktreeError.setupNeedsContainer
        }
        let project = GitRepository(directory: request.projectDirectory, runner: runner, writableRoots: [request.parentDirectory])
        let directory = Self.folder(for: request.branch, in: request.parentDirectory)
        if FileManager.default.fileExists(atPath: directory) { throw WorktreeError.directoryExists(directory) }
        if !request.useExistingBranch, try await project.resolves("refs/heads/\(request.branch)") {
            throw WorktreeError.branchExists(request.branch)
        }
        var baseRef = request.useExistingBranch ? request.branch : request.base
        if request.startFromOrigin, !request.useExistingBranch {
            do {
                _ = try await project.git(["fetch", "--quiet", "origin", request.base], timeout: .seconds(90))
            } catch let error as GitError {
                throw WorktreeError.fetchFailed(error.userMessage)
            }
            baseRef = "origin/\(request.base)"
        }
        guard let baseCommit = try await project.revParse(baseRef) else { throw WorktreeError.baseNotFound(baseRef) }
        try FileManager.default.createDirectory(atPath: request.parentDirectory, withIntermediateDirectories: true)

        // Copy-on-write applies when the main checkout's HEAD is the base commit: its clean files are byte-identical.
        let sourceHead = try await project.revParse("HEAD")
        let cloneable = request.copyOnWrite && sourceHead == baseCommit
        var arguments = ["worktree", "add", "--quiet"]
        if cloneable { arguments.append("--no-checkout") }
        if request.useExistingBranch {
            arguments += [directory, request.branch]
        } else {
            arguments += ["-b", request.branch, directory, baseCommit]
        }
        _ = try await project.git(arguments, timeout: .seconds(300))
        var cloned = 0
        if cloneable {
            do {
                // From the working-tree root, not the project folder: the project may be a subdirectory of the
                // repository, and the new worktree's root is the repository's root (A08).
                let root = try await project.git(["rev-parse", "--show-toplevel"]).text.trimmingCharacters(in: .newlines)
                cloned = try await cloneCheckout(from: root, to: directory)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Not APFS, a cross-volume path or a clone error: fall back to a normal checkout of the files.
                cloned = 0
            }
            let worktree = GitRepository(directory: directory, runner: runner)
            _ = try await worktree.git(["reset", "--quiet"], timeout: .seconds(300))
            _ = try await worktree.git(["update-index", "-q", "--refresh"], timeout: .seconds(300), allowFailure: true)
            let stale = try await worktree.git(["ls-files", "-z", "--deleted", "--modified"]).stdout
            if !stale.isEmpty {
                _ = try await worktree.git(["checkout", "--pathspec-from-file=-", "--pathspec-file-nul", "--"], input: stale, timeout: .seconds(300))
            }
        }
        var setup: WorktreeSetupResult?
        if let script = request.setupScript?.trimmingCharacters(in: .whitespacesAndNewlines), !script.isEmpty {
            setup = try await runSetup(script, in: directory, projectDirectory: request.projectDirectory)
        }
        return CreatedWorktree(
            directory: directory, branch: request.branch, baseRef: baseRef, baseCommit: baseCommit, clonedFiles: cloned, setup: setup,
            duration: ContinuousClock.now - start)
    }

    /// Clones every clean tracked file of `source` into `destination` with `clonefile(2)`. Throws on the first clone
    /// failure (for example `ENOTSUP` off APFS); the caller then checks out what is missing. `source` must be a
    /// working-tree root: listed paths are taken relative to it and placed at the same paths under `destination`.
    @concurrent
    func cloneCheckout(from source: String, to destination: String) async throws -> Int {
        let repository = GitRepository(directory: source, runner: runner)
        let listing = try await repository.git(["ls-files", "-z", "--stage"]).stdout
        let dirty = try await repository.git(["diff", "--name-only", "-z", "HEAD"], allowFailure: true).stdout
        let dirtySet = Set(GitStatusParser.split(dirty))
        var count = 0
        var createdDirectories: Set<String> = []
        for entry in GitStatusParser.split(listing) {
            // "<mode> <object> <stage>\t<path>"; gitlinks (160000) are submodules: skipped.
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let mode = entry.prefix(6)
            let path = String(entry[entry.index(after: tab)...])
            guard mode != "160000", !dirtySet.contains(path) else { continue }
            if count % 256 == 0 { try Task.checkCancellation() }
            let target = (destination as NSString).appendingPathComponent(path)
            let parent = (target as NSString).deletingLastPathComponent
            if !createdDirectories.contains(parent) {
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                createdDirectories.insert(parent)
            }
            let from = (source as NSString).appendingPathComponent(path)
            if clonefile(from, target, UInt32(CLONE_NOFOLLOW)) != 0 {
                let code = errno
                if code == ENOENT { continue }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            count += 1
        }
        return count
    }

    /// Runs a setup script in the project's container (`setupRunner`). Without a container runner it fails closed
    /// (`WorktreeError.setupNeedsContainer`): a setup script never runs on the host.
    public func runSetup(_ script: String, in directory: String, projectDirectory: String) async throws -> WorktreeSetupResult {
        guard let setupRunner else { throw WorktreeError.setupNeedsContainer }
        return try await setupRunner(script, directory, projectDirectory)
    }

    // MARK: Remove and restore

    /// What removing the worktree would take away besides its commits (uncommitted, untracked and ignored files).
    public func contents(of directory: String) async throws -> WorktreeContents {
        let worktree = GitRepository(directory: directory, runner: runner)
        let dirty = GitStatusParser.split(try await worktree.git(["status", "--porcelain", "-z", "--untracked-files=all"]).stdout)
            .filter { $0.count > 3 && $0.dropFirst(2).first == " " }
        // Ignored folders are listed once ("build/"), which keeps the listing small for node_modules and friends.
        let ignored = GitStatusParser.split(
            try await worktree.git(["status", "--porcelain", "-z", "--ignored=traditional", "--untracked-files=normal"]).stdout
        ).filter { $0.hasPrefix("!! ") }
        let examples = (dirty + ignored).prefix(5).map { String($0.dropFirst(3)) }
        return WorktreeContents(uncommitted: dirty.count, ignored: ignored.count, examples: examples)
    }

    /// Removes a worktree folder (and optionally its branch). A worktree holding uncommitted, untracked or ignored files
    /// is refused without `force` (`WorktreeError.filesAtRisk`, nothing touched); with `force` those files are moved
    /// to the Trash first (`RemovedWorktree.heldContents`), so `restore` can put them back. A worktree whose initialized
    /// submodules keep their repositories in its admin folder is always refused, `force` or not
    /// (`WorktreeError.submoduleRepositories`, nothing touched): `git worktree remove` deletes that folder (B1). That is
    /// decided from the admin folder, never from the checkout, so a missing or moved checkout is refused the same way;
    /// when the admin folder cannot be identified, removal is refused (`WorktreeError.adminFolderUnknown`). A checkout
    /// that is clean now is removed without `--force` even when `force` is set, so Git refuses it as it refuses an
    /// unforced Remove (for example one holding an embedded submodule repository); `--force` follows a hold only.
    public func remove(directory: String, projectDirectory: String, deleteBranch: Bool, force: Bool) async throws -> RemovedWorktree {
        let project = GitRepository(directory: projectDirectory, runner: runner)
        let known = try await project.worktrees()
        let standardized = (directory as NSString).standardizingPath
        let canonical = Self.canonical(directory)
        guard let entry = known.first(where: {
            ($0.path as NSString).standardizingPath == standardized || realPath($0.path) == realPath(directory) || Self.canonical($0.path) == canonical
        }),
              !entry.isMain
        else { throw WorktreeError.notAWorktree(directory) }
        let admins = try await adminDirectories(of: entry.path, projectDirectory: projectDirectory)
        guard !admins.isEmpty else { throw WorktreeError.adminFolderUnknown(entry.path) }
        let submodules = admins.flatMap(submoduleRepositories(inAdmin:))
        guard submodules.isEmpty else { throw WorktreeError.submoduleRepositories(submodules) }
        var held: URL?
        if FileManager.default.fileExists(atPath: entry.path) {
            let contents = try await contents(of: entry.path)
            if !contents.isEmpty {
                guard force else { throw WorktreeError.filesAtRisk(contents) }
                let index = try await indexPath(of: entry.path)
                let hasIndex = FileManager.default.fileExists(atPath: index)
                var stagedPack: [URL] = []
                if hasIndex {
                    try await makeIndexSelfContained(entry.path)
                    stagedPack = try await packStagedObjects(entry.path, into: (index as NSString).deletingLastPathComponent)
                }
                do {
                    held = try holdContents(of: entry.path, index: hasIndex ? index : nil, stagedPack: stagedPack)
                } catch {
                    for file in stagedPack { try? FileManager.default.removeItem(at: file) }
                    throw error
                }
            }
        }
        let head = entry.head ?? ""
        do {
            // The worktree's folder lies outside the project: name it as a place git may write (delete) in.
            let remover = GitRepository(directory: projectDirectory, runner: runner, writableRoots: [entry.path])
            // `--force` only once the working tree is held: then nothing but the `.git` link is left for Git to delete.
            // A caller's `force` is consent to hold files, never to let Git delete what the hold does not contain: a
            // clean checkout keeps Git's own refusal (a populated submodule whose `.git` is a folder in the checkout,
            // with commits of its own), whatever `force` says. Redo passes the original `force`, so it gets exactly
            // the checks and the hold of Remove (1.0.3 W17).
            _ = try await remover.git(["worktree", "remove"] + (held != nil ? ["--force"] : []) + [entry.path], timeout: .seconds(120))
        } catch {
            if let held { try? putBack(held, into: entry.path) }
            throw error
        }
        var deleted = false
        if deleteBranch, let branch = entry.branch {
            _ = try await project.git(["branch", "-D", branch])
            deleted = true
        }
        return RemovedWorktree(
            directory: entry.path, projectDirectory: projectDirectory, branch: entry.branch, head: head, branchDeleted: deleted,
            heldContents: held?.path)
    }

    /// The submodule repositories kept in an admin folder (`<admin>/modules/<name>`, where `git submodule update
    /// --init` puts them in a linked worktree), by name; `worktree remove` and `worktree prune` delete them with that
    /// folder (B1). Nested submodules live inside their parent's repository, so the top-level name covers them. Any
    /// non-empty `modules` folder counts: when no repository is recognised in it, its entries are named.
    func submoduleRepositories(inAdmin admin: String) -> [String] {
        let modules = URL(filePath: admin, directoryHint: .isDirectory).appending(path: "modules", directoryHint: .isDirectory)
        let fileManager = FileManager.default
        var found: [String] = []
        var pending: [(URL, String)] = [(modules, "")]
        while let (folder, prefix) = pending.popLast() {
            guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names.sorted() {
                let child = folder.appending(path: name, directoryHint: .isDirectory)
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: child.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                let label = prefix.isEmpty ? name : prefix + "/" + name
                // A repository folder has HEAD and objects; a submodule named "libs/x" nests as plain folders.
                if fileManager.fileExists(atPath: child.appending(path: "HEAD").path),
                   fileManager.fileExists(atPath: child.appending(path: "objects").path)
                {
                    found.append(label)
                } else {
                    pending.append((child, label))
                }
            }
        }
        if found.isEmpty, let top = try? fileManager.contentsOfDirectory(atPath: modules.path), !top.isEmpty { return top.sorted() }
        return found.sorted()
    }

    /// The repository's admin folders (`<common git dir>/worktrees/<id>`), each with the checkout its `gitdir` file
    /// points back at (resolved the way Git does: a relative path against the admin folder), canonical; nil when the
    /// file is missing or unreadable.
    private func adminFolders(projectDirectory: String) async throws -> [(admin: String, checkout: String?)] {
        let common = try await GitRepository(directory: projectDirectory, runner: runner).git(["rev-parse", "--git-common-dir"]).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let commonPath = common.hasPrefix("/") ? common : (projectDirectory as NSString).appendingPathComponent(common)
        let worktrees = (commonPath as NSString).appendingPathComponent("worktrees")
        return ((try? FileManager.default.contentsOfDirectory(atPath: worktrees)) ?? []).sorted().map { id in
            let admin = (worktrees as NSString).appendingPathComponent(id)
            guard let data = FileManager.default.contents(atPath: (admin as NSString).appendingPathComponent("gitdir")),
                  let text = String(data: data, encoding: .utf8)
            else { return (admin, nil) }
            let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return (admin, nil) }
            let link = target.hasPrefix("/") ? target : (admin as NSString).appendingPathComponent(target)
            return (admin, Self.canonical((link as NSString).deletingLastPathComponent))
        }
    }

    /// The admin folders of the worktree at `directory` (normally one): those whose `gitdir` points back at it. Found
    /// from the admin side only, so the checkout's own state (missing, moved, relative links) does not matter (B1).
    func adminDirectories(of directory: String, projectDirectory: String) async throws -> [String] {
        let checkout = Self.canonical(directory)
        return try await adminFolders(projectDirectory: projectDirectory).filter { $0.checkout == checkout }.map(\.admin)
    }

    /// `git worktree prune`, unless any admin folder holds submodule repositories: prune deletes the admin folder of a
    /// worktree whose checkout is missing, and with it those repositories (B1). Skipping it only leaves stale entries.
    private func pruneKeepingSubmoduleRepositories(_ project: GitRepository, projectDirectory: String) async throws {
        let folders = try await adminFolders(projectDirectory: projectDirectory)
        guard !folders.contains(where: { !submoduleRepositories(inAdmin: $0.admin).isEmpty }) else { return }
        _ = try await project.git(["worktree", "prune"], allowFailure: true)
    }

    /// `path` with every symbolic link in its longest existing prefix resolved (`realpath`: `/var` → `/private/var`) and
    /// the rest appended, so a missing checkout compares equal however it is spelled.
    static func canonical(_ path: String) -> String {
        var existing = (path as NSString).standardizingPath
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing), existing != "/" {
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var resolved = existing
        if let real = realpath(existing, nil) {
            resolved = String(cString: real)
            free(real)
        }
        for component in rest { resolved = (resolved as NSString).appendingPathComponent(component) }
        return resolved
    }

    /// Moves everything in the worktree except its `.git` link into a sibling folder (a rename on the same volume),
    /// then recycles that folder. The worktree's index (what was staged) is copied in beside the files as
    /// `.git/index`, and the pack of the staged objects it needs (`stagedPack`) is moved to `.git/staged-objects`: the
    /// names are free there, because the worktree's own `.git` link is never moved. Because the whole tree moves, the
    /// held folder also records what was absent (a tracked file the person deleted). Any failure puts the files back
    /// and throws.
    private func holdContents(of directory: String, index: String?, stagedPack: [URL]) throws -> URL {
        let fileManager = FileManager.default
        let root = URL(filePath: directory, directoryHint: .isDirectory)
        // Named after the worktree, so it is recognisable in the Trash.
        let staging = root.deletingLastPathComponent().appending(
            path: "\(root.lastPathComponent) (removed worktree \(UUID().uuidString.prefix(8)))", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            if let index {
                let saved = staging.appending(path: Self.heldIndex)
                try fileManager.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: false)
                try fileManager.copyItem(atPath: index, toPath: saved.path)
            }
            if !stagedPack.isEmpty {
                let objects = staging.appending(path: Self.heldObjects, directoryHint: .isDirectory)
                try fileManager.createDirectory(at: objects, withIntermediateDirectories: true)
                for file in stagedPack { try fileManager.moveItem(at: file, to: objects.appending(path: file.lastPathComponent)) }
            }
            for name in try fileManager.contentsOfDirectory(atPath: directory) where name != ".git" {
                try fileManager.moveItem(at: root.appending(path: name), to: staging.appending(path: name))
            }
            return try recycle(staging)
        } catch {
            try? putBack(staging, into: directory)
            throw error
        }
    }

    /// Rewrites the worktree's index as one self-contained file before it is copied (V03). With a split index
    /// (`core.splitIndex`, `update-index --split-index`) the index names a `sharedindex.<hash>` file in the worktree's
    /// git folder that `worktree remove` deletes; a copy of the index alone would then be unreadable. The content is
    /// unchanged, and git splits it again on a later write if so configured. The other index extensions carry no
    /// outside file: the cache tree, resolve-undo and sparse entries name objects; the untracked cache and the
    /// file-system monitor token are only hints git re-checks. A failure throws before anything is moved.
    private func makeIndexSelfContained(_ directory: String) async throws {
        _ = try await GitRepository(directory: directory, runner: runner).git(
            ["-c", "core.splitIndex=false", "update-index", "--no-split-index", "--force-write-index"], timeout: .seconds(300))
    }

    /// Where a held folder keeps the worktree's index (beside the files; `putBack` never moves `.git`).
    static let heldIndex = ".git/index"
    /// Where a held folder keeps the pack of the staged objects (W11): a pack and its index, named as git names them.
    static let heldObjects = ".git/staged-objects"

    /// Packs the objects the worktree's index names that HEAD does not (what was staged, including conflict stages),
    /// into `folder` (the worktree's own git folder, where git may write). Nothing in the repository refers to them once
    /// the worktree's index is removed, so `git gc` would prune them while the worktree is held (W11); the held folder
    /// keeps them instead, and they go with it when it is consumed or deleted from the Trash. Returns the pack and its
    /// index (empty when nothing is staged); throws before anything is moved when the index cannot be read or packed.
    private func packStagedObjects(_ directory: String, into folder: String) async throws -> [URL] {
        let worktree = GitRepository(directory: directory, runner: runner)
        guard let staged = try await indexObjects(worktree) else { throw WorktreeError.notAWorktree(directory) }
        var committed = Set<String>()
        let tree = try await worktree.git(["ls-tree", "-r", "-z", "--full-tree", "HEAD"], timeout: .seconds(300), allowFailure: true)
        if tree.status == 0 {
            // "<mode> <type> <object>\t<path>"; an unborn branch has no HEAD, so everything staged is packed.
            for entry in GitStatusParser.split(tree.stdout) {
                let fields = entry.prefix(while: { $0 != "\t" }).split(separator: " ")
                if fields.count == 3 { committed.insert(String(fields[2])) }
            }
        }
        let objects = staged.subtracting(committed)
        guard !objects.isEmpty else { return [] }
        let base = (folder as NSString).appendingPathComponent("pack")
        let input = Data(objects.sorted().map { $0 + "\n" }.joined().utf8)
        let name = try await worktree.git(["pack-objects", "-q", base], input: input, timeout: .seconds(600)).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.allSatisfy(\.isHexDigit) else { throw WorktreeError.notAWorktree(directory) }
        return ["pack", "idx"].map { URL(filePath: "\(base)-\(name).\($0)") }
    }

    /// Puts the held pack of staged objects back in the repository's object store (`objects/pack`), unless a pack of
    /// the same name (the same objects) is already there. The pack's index goes in last, so git never sees half of it.
    private func restoreStagedObjects(from held: URL, worktree: GitRepository) async throws {
        let folder = held.appending(path: Self.heldObjects, directoryHint: .isDirectory)
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return }
        let output = try await worktree.git(["rev-parse", "--git-path", "objects/pack"]).text.trimmingCharacters(in: .newlines)
        let destination = output.hasPrefix("/") ? output : (worktree.directory as NSString).appendingPathComponent(output)
        try fileManager.createDirectory(atPath: destination, withIntermediateDirectories: true)
        for name in names.filter({ $0.hasSuffix(".pack") }) + names.filter({ $0.hasSuffix(".idx") }) {
            let target = (destination as NSString).appendingPathComponent(name)
            guard !fileManager.fileExists(atPath: target) else { continue }
            try fileManager.copyItem(atPath: folder.appending(path: name).path, toPath: target)
        }
    }

    /// The worktree's own index file (`.git/worktrees/<name>/index`; it may not exist yet).
    private func indexPath(of directory: String) async throws -> String {
        let output = try await GitRepository(directory: directory, runner: runner).git(["rev-parse", "--git-path", "index"]).text
        let path = output.trimmingCharacters(in: .newlines)
        return path.hasPrefix("/") ? path : (directory as NSString).appendingPathComponent(path)
    }

    /// Whether the restored index is readable and every object it names (staged blobs) is still in the repository.
    /// An unreadable index (for example one saved before V03 that still names a shared index) is false, never an
    /// error, so the files are put back either way.
    private func indexObjectsPresent(_ worktree: GitRepository) async throws -> Bool {
        guard let objects = try await indexObjects(worktree) else { return false }
        guard !objects.isEmpty else { return true }
        let input = Data(objects.sorted().map { $0 + "\n" }.joined().utf8)
        let check = try await worktree.git(["cat-file", "--batch-check=%(objectname)"], input: input, timeout: .seconds(300), allowFailure: true)
        return check.status == 0 && !check.text.contains(" missing")
    }

    /// The objects the worktree's index names (every stage), or nil when the index cannot be read.
    private func indexObjects(_ worktree: GitRepository) async throws -> Set<String>? {
        let listing = try await worktree.git(["ls-files", "-z", "--stage"], timeout: .seconds(300), allowFailure: true)
        guard listing.status == 0 else { return nil }
        var objects = Set<String>()
        for entry in GitStatusParser.split(listing.stdout) {
            // "<mode> <object> <stage>\t<path>"; gitlinks (160000) name commits of another repository.
            let fields = entry.split(separator: " ", maxSplits: 2)
            guard fields.count == 3, fields[0] != "160000" else { continue }
            objects.insert(String(fields[1]))
        }
        return objects
    }

    /// Moves every item of `held` into `directory`, replacing what is there, then removes the emptied `held`.
    private func putBack(_ held: URL, into directory: String) throws {
        let fileManager = FileManager.default
        let root = URL(filePath: directory, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        for name in try fileManager.contentsOfDirectory(atPath: held.path) where name != ".git" {
            let destination = root.appending(path: name)
            if (try? fileManager.attributesOfItem(atPath: destination.path)) != nil { try fileManager.removeItem(at: destination) }
            try fileManager.moveItem(at: held.appending(path: name), to: destination)
        }
        try? fileManager.removeItem(at: held)
    }

    /// Undo of `remove`: recreates the branch at its old commit if it was deleted, registers the worktree again in
    /// the same folder, then puts back exactly what was held (A03): the index as it was (staged versions distinct from
    /// the working files) and the working tree as it was, including the absence of files the person deleted. The
    /// held tree is complete, so nothing is checked out under it. Throws `heldContentsMissing` (after a normal
    /// checkout) when those files were deleted from the Trash, and `stagedVersionsLost` (after restoring the working
    /// files) when the saved index names objects that neither the repository nor the held pack has (a removal from an
    /// earlier release, or a damaged hold).
    public func restore(_ removed: RemovedWorktree) async throws {
        let project = GitRepository(
            directory: removed.projectDirectory, runner: runner, writableRoots: [(removed.directory as NSString).deletingLastPathComponent])
        if removed.branchDeleted, let branch = removed.branch {
            _ = try await project.git(["branch", branch, removed.head])
        }
        try await pruneKeepingSubmoduleRepositories(project, projectDirectory: removed.projectDirectory)
        let held = removed.heldContents.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let heldExists = held.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        var arguments = ["worktree", "add", "--quiet"]
        if heldExists { arguments.append("--no-checkout") }
        if let branch = removed.branch {
            arguments += [removed.directory, branch]
        } else {
            arguments += ["--detach", removed.directory, removed.head]
        }
        _ = try await project.git(arguments, timeout: .seconds(300))
        guard let held else { return }
        guard heldExists else { throw WorktreeError.heldContentsMissing(held.path) }
        let worktree = GitRepository(directory: removed.directory, runner: runner)
        let savedIndex = held.appending(path: Self.heldIndex)
        let hadSavedIndex = FileManager.default.fileExists(atPath: savedIndex.path)
        var indexRestored = false
        if hadSavedIndex {
            let target = try await indexPath(of: removed.directory)
            if FileManager.default.fileExists(atPath: target) { try FileManager.default.removeItem(atPath: target) }
            try FileManager.default.copyItem(atPath: savedIndex.path, toPath: target)
            // The staged objects come back from the held pack first: `git gc` may have pruned them meanwhile (W11).
            try await restoreStagedObjects(from: held, worktree: worktree)
            indexRestored = try await indexObjectsPresent(worktree)
        }
        // Without a usable saved index, the index matches HEAD (what a normal checkout gives); the files still come
        // back exactly. An unreadable copied index is removed first, so read-tree does not try to load it.
        if !indexRestored {
            if hadSavedIndex {
                let target = try await indexPath(of: removed.directory)
                if FileManager.default.fileExists(atPath: target) { try FileManager.default.removeItem(atPath: target) }
            }
            _ = try await worktree.git(["read-tree", "HEAD"], timeout: .seconds(300))
        }
        try putBack(held, into: removed.directory)
        // The moved files keep their bytes but not their change times: refresh the index's stat data.
        _ = try await worktree.git(["update-index", "-q", "--refresh"], timeout: .seconds(300), allowFailure: true)
        if hadSavedIndex, !indexRestored { throw WorktreeError.stagedVersionsLost(removed.directory) }
    }

    private func realPath(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
