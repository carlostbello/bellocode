import Foundation

/// Which project a served thread location belongs to, for its project MCP servers (V09).
///
/// A location inside a project folder belongs to that project (the deepest one when projects nest). A location under
/// a worktree folder (the worktree parent, opencode's worktree folder, a legacy folder) belongs to a project only when
/// the checkout there is one of that project's repository: two projects may share a custom worktree parent, and a path
/// prefix cannot tell their worktrees apart. Read from files (`.git` and `commondir`); no git process.
enum LocationOwnership {
    /// A served location and the projects whose folders or worktree folders contain it.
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
            let location = standardized(claim.location)
            let direct = claim.candidates.filter { location == $0.project || location.hasPrefix($0.project + "/") }
            if let owner = direct.max(by: { $0.project.count < $1.project.count }) {
                owners[claim.location] = owner.project
                continue
            }
            var verified: [String] = []
            var identified = false
            for candidate in claim.candidates {
                guard let checkout = repository(containing: location, within: candidate.root) else { continue }
                identified = true
                let own = projectRepositories[candidate.project] ?? {
                    let value = repository(containing: candidate.project, within: candidate.project)
                    projectRepositories[candidate.project] = .some(value)
                    return value
                }()
                if own == checkout { verified.append(candidate.project) }
            }
            if let owner = verified.max(by: { $0.count < $1.count }) {
                owners[claim.location] = owner
            } else if !identified, claim.candidates.count == 1 {
                // Nothing to verify (not a checkout yet) and only one project could own it: that project, as before.
                owners[claim.location] = claim.candidates[0].project
            }
        }
        return owners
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

    private static func standardized(_ path: String) -> String { (path as NSString).standardizingPath }

    private static func resolved(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
