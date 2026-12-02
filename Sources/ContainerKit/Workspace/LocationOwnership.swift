import Foundation

/// Which project a location belongs to: for its project MCP servers (V09), its container and the commands run for it
/// (1.0.3 W10). The one decision the app (`EnvironmentService`) and `bellocode-exec` both make, from the same project
/// roots (`ExecHelperConfig.projects`), so the two never pick different projects for one folder (1.0.3 W16).
///
/// Every root and the location are compared canonically (`canonical`: symbolic links resolved, `/var` →
/// `/private/var`), so any spelling of a folder gets the same answer. A location inside a project folder belongs to
/// that project (the deepest one when projects nest), unless another project's worktree root inside that folder
/// contains it at least as deeply: two projects then claim it, and it is nobody's (R3). A location under a worktree
/// folder (the worktree parent, opencode's worktree folder, a legacy folder) belongs to a project only when the checkout
/// there is one of that project's repository: two projects may share a custom worktree parent, and a path prefix cannot
/// tell their worktrees apart. A location no single project owns is nobody's: callers refuse, never guess. Read from
/// files (`.git` and `commondir`); no git process.
public enum LocationOwnership {
    /// A project and the roots that claim locations for it: its folder first, then its worktree folders.
    public struct Project: Codable, Sendable, Equatable {
        public var directory: String
        public var roots: [String]
        public init(directory: String, roots: [String]) {
            self.directory = directory
            self.roots = roots
        }
    }

    /// A location (as the caller spelled it, and canonical) and the projects whose folders or worktree folders contain
    /// it (paths canonical except `Candidate.project`, the project's directory as it is known).
    public struct Claim: Sendable, Equatable {
        public struct Candidate: Sendable, Equatable {
            public var project: String
            /// The project's folder, canonical.
            public var folder: String
            /// The project's deepest root that contains the location, canonical (a bound for the repository search).
            public var root: String
            public init(project: String, folder: String, root: String) {
                self.project = project
                self.folder = folder
                self.root = root
            }
        }
        public var location: String
        public var canonicalLocation: String
        public var candidates: [Candidate]
    }

    /// Every project whose roots contain `location` (canonically), each with its deepest such root. nil: none.
    public static func claim(_ location: String, projects: [Project]) -> Claim? {
        let path = canonical(location)
        let candidates = projects.compactMap { project -> Claim.Candidate? in
            let root = project.roots.map(canonical).filter { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }
                .max { $0.count < $1.count }
            return root.map { Claim.Candidate(project: project.directory, folder: canonical(project.directory), root: $0) }
        }
        return candidates.isEmpty ? nil : Claim(location: location, canonicalLocation: path, candidates: candidates)
    }

    /// Location → owning project folder, for each claim with an owner. Off the main actor (file reads).
    @concurrent
    public static func owners(_ claims: [Claim]) async -> [String: String] {
        var owners: [String: String] = [:]
        var projectRepositories: [String: String?] = [:]
        for claim in claims {
            if let owner = owner(claim, repositories: &projectRepositories) { owners[claim.location] = owner }
        }
        return owners
    }

    /// The one project that owns the claimed location, or nil: none can, or more than one could (ambiguous). A few
    /// small file reads, and none for a location inside a project folder.
    public static func owner(_ claim: Claim) -> String? {
        var projectRepositories: [String: String?] = [:]
        return owner(claim, repositories: &projectRepositories)
    }

    private static func owner(_ claim: Claim, repositories projectRepositories: inout [String: String?]) -> String? {
        let location = claim.canonicalLocation
        // A project's own folder is that project's (one project at that folder).
        let exact = claim.candidates.filter { $0.folder == location }
        if exact.count == 1 { return exact[0].project }
        let direct = claim.candidates.filter { location == $0.folder || location.hasPrefix($0.folder + "/") }
        if let owner = direct.max(by: { $0.folder.count < $1.folder.count }) {
            // Another project's worktree root as deep as the folder's own deepest root (R3: a custom worktree parent
            // inside this project's folder): neither project owns it.
            let rivals = claim.candidates.filter { $0.project != owner.project && $0.root.count >= owner.root.count }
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
    public static func repository(containing path: String, within root: String) -> String? {
        let fileManager = FileManager.default
        // Both canonical: `standardizingPath` drops `/private` only from a path that exists, so a folder not made yet
        // and its existing root would otherwise be spelled differently.
        let bound = canonical(root)
        var current = canonical(path)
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
    public static func projectRepository(_ project: String) -> String? { repository(containing: project, within: "/") }

    /// `path` standardized, with every symbolic link in its longest existing prefix resolved (`realpath`: `/var` →
    /// `/private/var`) and the rest appended: one spelling per folder, existing or not yet.
    public static func canonical(_ path: String) -> String {
        var existing = standardized(path)
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing), existing != "/" {
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        var result = existing
        if let real = realpath(existing, nil) {
            result = String(cString: real)
            free(real)
        }
        for component in rest { result = (result as NSString).appendingPathComponent(component) }
        return result
    }

    private static func standardized(_ path: String) -> String { (path as NSString).standardizingPath }

    private static func resolved(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
