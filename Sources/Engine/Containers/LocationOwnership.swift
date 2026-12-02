import Foundation

/// Which project a location belongs to: for its project MCP servers (V09), its container and the commands run for it
/// (1.0.3 W10).
///
/// A location inside a project folder belongs to that project (the deepest one when projects nest), unless another
/// project's worktree root inside that folder contains it at least as deeply: two projects then claim it, and it is
/// nobody's (R3), as the helper also decides (`ExecHelperConfig.conflictedRoots`). A location under
/// a worktree folder (the worktree parent, opencode's worktree folder, a legacy folder) belongs to a project only when
/// the checkout there is one of that project's repository: two projects may share a custom worktree parent, and a path
/// prefix cannot tell their worktrees apart. A location no single project owns is nobody's: callers refuse, never
/// guess. Read from files (`.git` and `commondir`); no git process.
enum LocationOwnership {
    /// A location and the projects whose folders or worktree folders contain it.
    struct Claim: Sendable, Equatable {
        struct Candidate: Sendable, Equatable {
            var project: String
            /// The project's workspace root that contains the location (a bound for the repository search).
            var root: String
        }
        var location: String
        var candidates: [Candidate]
    }

    /// Location → owning project folder, for each claim with an owner. Off the main actor (file reads).
    @concurrent
    static func owners(_ claims: [Claim]) async -> [String: String] {
        var owners: [String: String] = [:]
        var projectRepositories: [String: String?] = [:]
        for claim in claims {
            if let owner = owner(claim, repositories: &projectRepositories) { owners[claim.location] = owner }
        }
        return owners
    }

    /// The one project that owns the claimed location, or nil: none can, or more than one could (ambiguous). A few
    /// small file reads, and none for a location inside a project folder.
    static func owner(_ claim: Claim) -> String? {
        var projectRepositories: [String: String?] = [:]
        return owner(claim, repositories: &projectRepositories)
    }

    private static func owner(_ claim: Claim, repositories projectRepositories: inout [String: String?]) -> String? {
        let location = standardized(claim.location)
        let direct = claim.candidates.filter { location == $0.project || location.hasPrefix($0.project + "/") }
        if let owner = direct.max(by: { $0.project.count < $1.project.count }) {
            // Another project's worktree root as deep as the folder's own deepest root (R3: a custom worktree parent
            // inside this project's folder). The helper picks by the longest root, so a direct answer here would
            // disagree with it: neither project owns it.
            let ownRoot = standardized(owner.root)
            let rivals = claim.candidates.filter { $0.project != owner.project && standardized($0.root).count >= ownRoot.count }
            return rivals.isEmpty ? owner.project : nil
        }
        var verified: Set<String> = []
        var identified = false
        for candidate in claim.candidates {
            guard let checkout = repository(containing: location, within: candidate.root) else { continue }
            identified = true
            let own = projectRepositories[candidate.project] ?? {
                // The project's own repository may be above its folder (a project opened at `repo/sample`, R4).
                let value = projectRepository(candidate.project)
                projectRepositories[candidate.project] = .some(value)
                return value
            }()
            if own == checkout { verified.insert(candidate.project) }
        }
        // Exactly one project's repository: that project. Two projects of one repository (a project folder that is a
        // worktree of another's) cannot be told apart: nobody's.
        if verified.count == 1 { return verified.first }
        // Nothing to verify (not a checkout yet) and only one project could own it: that project, as before.
        if verified.isEmpty, !identified, Set(claim.candidates.map(\.project)).count == 1 { return claim.candidates[0].project }
        return nil
    }

    /// The git common directory of the checkout containing `path`: the nearest `.git` at or above `path`, not above
    /// `root`. A `.git` folder is its own common directory; a `.git` file (a linked worktree) names its git directory,
    /// whose `commondir` names the shared one. nil when no checkout is found.
    static func repository(containing path: String, within root: String) -> String? {
        let fileManager = FileManager.default
        let bound = standardized(root)
        var current = standardized(path)
        while current == bound || current.hasPrefix(bound == "/" ? "/" : bound + "/") {
            let dotGit = current + "/.git"
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: dotGit, isDirectory: &isDirectory) {
                if isDirectory.boolValue { return resolved(dotGit) }
                guard let link = try? String(contentsOfFile: dotGit, encoding: .utf8), link.hasPrefix("gitdir:") else { return nil }
                let named = link.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
                let gitDirectory = resolved(named.hasPrefix("/") ? named : current + "/" + named)
                guard let common = try? String(contentsOfFile: gitDirectory + "/commondir", encoding: .utf8) else { return gitDirectory }
                let relative = common.trimmingCharacters(in: .whitespacesAndNewlines)
                return resolved(relative.hasPrefix("/") ? relative : gitDirectory + "/" + relative)
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { return nil }
            current = parent
        }
        return nil
    }

    /// The git common directory of the repository a project folder is in: its own `.git`, or the nearest one above it
    /// (a project opened at a subfolder of its repository, R4). nil when it is in no repository.
    static func projectRepository(_ project: String) -> String? { repository(containing: project, within: "/") }

    private static func standardized(_ path: String) -> String { (path as NSString).standardizingPath }

    private static func resolved(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
