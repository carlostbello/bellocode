import Foundation

/// A GitLab project as listed for cloning or returned by publish.
public struct GitLabProjectSummary: Sendable, Hashable, Identifiable {
    public var id: Int
    /// `group/subgroup/project`.
    public var path: String
    public var name: String
    public var description: String?
    public var httpURL: String
    public var webURL: String
    public var defaultBranch: String?
    public var lastActivity: Date?

    public init(
        id: Int, path: String, name: String, description: String?, httpURL: String, webURL: String, defaultBranch: String?, lastActivity: Date?
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.description = description
        self.httpURL = httpURL
        self.webURL = webURL
        self.defaultBranch = defaultBranch
        self.lastActivity = lastActivity
    }
}

/// A namespace a project can be created in (the person's own, or a group they can create projects in).
public struct GitLabNamespace: Sendable, Hashable, Identifiable {
    public var id: Int
    public var fullPath: String
    public var kind: String
}

// Git parity (docs/features/git-parity.md rows 19, 20, 28): clone picker, publish, protected-branch check. Endpoints:
// `GET /projects?membership=true&search=…&order_by=last_activity_at&simple=true`, `GET /namespaces?search=…`,
// `POST /projects` (private by default), `GET /projects/:P/repository/branches/:name` (`protected`, `can_push`),
// `GET /projects/:P/protected_branches` (rules, for a branch not on GitLab yet).
extension GitLabProvider {
    @concurrent
    public func searchProjects(_ instance: GitLabInstance, search: String, limit: Int = 50) async throws -> [GitLabProjectSummary] {
        var path = "projects?membership=true&simple=true&order_by=last_activity_at&per_page=\(min(100, limit))"
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { path += "&search=" + Self.encode(trimmed) }
        return try Self.array(try await get(path, instance, cached: false)).prefix(limit).compactMap(Self.project)
    }

    @concurrent
    public func namespaces(_ instance: GitLabInstance, search: String = "") async throws -> [GitLabNamespace] {
        let path = "namespaces?per_page=50" + (search.isEmpty ? "" : "&search=" + Self.encode(search))
        return try Self.array(try await get(path, instance, cached: false)).compactMap { item in
            guard let id = item["id"] as? Int, let fullPath = item["full_path"] as? String else { return nil }
            return GitLabNamespace(id: id, fullPath: fullPath, kind: item["kind"] as? String ?? "user")
        }
    }

    /// Creates a project (private unless `visibility` says otherwise). Sent once, never retried.
    @concurrent
    public func createProject(_ instance: GitLabInstance, name: String, path: String, namespaceID: Int?, visibility: String = "private")
        async throws -> GitLabProjectSummary
    {
        var body: [String: JSONLike] = ["name": .string(name), "path": .string(path), "visibility": .string(visibility)]
        if let namespaceID { body["namespace_id"] = .int(namespaceID) }
        let object = try await write("POST", "projects", instance, body: .object(body))
        guard let project = Self.project(object) else { throw ForgeError.unexpected("GitLab did not return the new project.") }
        return project
    }

    /// Whether `branch` of `project` is protected, and whether the token's user may push to it (nil: unknown). Nil
    /// when the branch is not on GitLab. A response without a `protected` flag throws: an incomplete answer is unknown,
    /// never "not protected" (V13).
    @concurrent
    public func branchProtection(_ instance: GitLabInstance, project: String, branch: String) async throws -> (protected: Bool, canPush: Bool?)? {
        do {
            let object = try Self.object(try await get("projects/\(Self.encode(project))/repository/branches/\(Self.encode(branch))", instance, cached: false))
            guard let protected = object["protected"] as? Bool else { throw ForgeError.unexpected("GitLab did not say whether the branch is protected.") }
            return (protected, object["can_push"] as? Bool)
        } catch ForgeError.notFound {
            return nil
        }
    }

    /// Whether a branch that does not exist on GitLab yet would be protected when pushed: matched against the
    /// project's protected-branch rules (`GET /projects/:P/protected_branches`; names may use `*` wildcards). Throws
    /// when the rules cannot be read completely (for example a 403 for a token without access to them): the caller
    /// then treats protection as unknown (F06). A rule without a name cannot be matched, so unless another rule
    /// matches, the answer is unknown too (it throws), never "not protected" (R15).
    @concurrent
    public func matchesProtectedBranchRule(_ instance: GitLabInstance, project: String, branch: String) async throws -> Bool {
        let page = try await getPaged("projects/\(Self.encode(project))/protected_branches?per_page=100", instance, maxPages: 5)
        if page.truncated { throw ForgeError.unexpected("Too many protected-branch rules to check.") }
        let names = page.items.map { $0["name"] as? String }
        if names.contains(where: { $0.map { Self.protectedBranchRule($0, matches: branch) } == true }) { return true }
        if names.contains(where: { $0 == nil }) { throw ForgeError.unexpected("GitLab returned a protected-branch rule without a name.") }
        return false
    }

    /// GitLab's wildcard rule match: `*` stands for any run of characters (slashes included); the rest is literal.
    static func protectedBranchRule(_ rule: String, matches branch: String) -> Bool {
        let parts = rule.components(separatedBy: "*")
        guard parts.count > 1 else { return rule == branch }
        var rest = Substring(branch)
        guard rest.hasPrefix(parts[0]) else { return false }
        rest = rest.dropFirst(parts[0].count)
        for part in parts.dropFirst().dropLast() where !part.isEmpty {
            guard let range = rest.range(of: part) else { return false }
            rest = rest[range.upperBound...]
        }
        let last = parts[parts.count - 1]
        return last.isEmpty || (rest.count >= last.count && rest.hasSuffix(last))
    }

    static func project(_ item: [String: Any]) -> GitLabProjectSummary? {
        guard let id = item["id"] as? Int, let path = item["path_with_namespace"] as? String, let http = item["http_url_to_repo"] as? String
        else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let activity = (item["last_activity_at"] as? String).flatMap { formatter.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
        return GitLabProjectSummary(
            id: id, path: path, name: item["name"] as? String ?? path, description: item["description"] as? String, httpURL: http,
            webURL: item["web_url"] as? String ?? http, defaultBranch: item["default_branch"] as? String, lastActivity: activity)
    }
}
