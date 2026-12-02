import BelloCore
import Foundation
import MockOpenCode
import OpenCodeKit
import Testing

@testable import Engine

/// The agent push tool (docs/features/git-parity.md row 28) end to end: engine + mock opencode + fake GitLab API on
/// the same origin as a real HTTPS git server, with the app's credential helper. Cards show remote, branch and
/// commits; protected and default branches warn; a force push needs its own card; the token never reaches the agent.
@Suite(.timeLimit(.minutes(3)), .serialized)
@MainActor
struct GitPushToolTests {
    @MainActor struct Fixture {
        let harness: MockHarness
        let engine: Engine
        let setup: GitCredentialTests.Setup
        let fake: FakeGitLabServer

        static func start() async throws -> Fixture {
            let helper = try #require(HostGitIsolationTests.helper, "bellocode-exec is not built")
            let setup = try await GitCredentialTests.setup()
            try await setup.repo.git("switch", "-q", "-c", "feat/x")
            try setup.repo.write("x.txt", "x\n")
            try await setup.repo.git("add", "-A")
            try await setup.repo.git("commit", "-q", "-m", "Add x")
            let fake = FakeGitLabServer(instance: setup.instance, token: GitCredentialTests.token)
            var project = FakeGitLabServer.Project(id: 9, path: "group/project")
            project.branches = ["main", "feat/x"]
            project.protectedBranches = ["main"]
            fake.put(project)
            let harness = try await MockHarness.start(.empty(directory: setup.repo.path))
            var configuration = EngineConfiguration(server: .fixed(harness.connection), store: .inMemory)
            configuration.eventBackoff = BackoffPolicy(initial: .milliseconds(20), maximum: .milliseconds(200))
            configuration.secretVault = InMemorySecretVault()
            configuration.forgeTransport = fake
            let vault = InMemorySecretVault()
            try vault.store(account: setup.instance.baseURL, label: "t", value: SecretValue(GitCredentialTests.token))
            configuration.forgeTokens = vault
            configuration.gitCredentialHelper = URL(filePath: helper)
            let engine = try Engine(configuration: configuration)
            await engine.start()
            try await waitUntil("live") { engine.root.connection == .live }
            engine.git.replaceRunner(setup.runner)
            _ = try await engine.extras.mergeRequests.saveInstance(baseURL: setup.instance.baseURL, token: nil)
            return Fixture(harness: harness, engine: engine, setup: setup, fake: fake)
        }

        func stop() async {
            await engine.stop()
            await harness.stop()
            setup.cleanup()
        }

        func thread(_ mode: PermissionMode? = nil) async throws -> SessionID {
            let session = try await engine.createThread(in: setup.repo.path, title: "push", agent: nil, model: nil, permissionMode: mode)
            try await waitUntil("graph") { engine.orchestration.node(session.id) != nil }
            return session.id
        }

        func push(_ session: SessionID, force: Bool = false) async -> ClientMCPResult {
            await engine.orchestration.handleAppTool(ClientMCPCall(
                tool: GitPushTool.push, arguments: .object(["force": .bool(force)]), sessionID: session.rawValue, directory: setup.repo.path))
        }

        func cards(_ action: AppApproval.Action) async -> [(AppRequest, AppApproval)] {
            await engine.core.appRequests().compactMap { request in
                if case .approval(let approval) = request.kind, approval.action == action { (request, approval) } else { nil }
            }
        }
    }

    @Test func pushNeedsACardShowingRemoteBranchAndCommitsThenPushesWithTheToken() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let session = try await fixture.thread()
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"))
        let (request, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("Remote: \(fixture.setup.remote)") && approval.detail.contains("Branch: feat/x → origin/feat/x"))
        #expect(approval.detail.contains("Add x") && approval.detail.contains("Force: no") && !approval.allowsAlways)
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") })
        try await fixture.engine.extras.respond(to: request.id, .approve(always: false))
        let wake = await fixture.harness.server.syntheticTexts.last ?? ""
        #expect(wake.contains("Pushed feat/x"), "\(wake)")
        #expect(fixture.setup.server.recorded().contains { $0.authorized && $0.path.hasSuffix("git-receive-pack") })
        // The token appears in no tool result, card or wake.
        let texts = [result.text, approval.detail] + (await fixture.harness.server.syntheticTexts)
        #expect(!texts.joined().contains(GitCredentialTests.token))
    }

    @Test func protectedDefaultBranchWarnsEvenInFullAccessAndDeclineSendsNothing() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        try await fixture.setup.repo.git("switch", "-q", "main")
        try fixture.setup.repo.write("m.txt", "m\n")
        try await fixture.setup.repo.git("add", "-A")
        try await fixture.setup.repo.git("commit", "-q", "-m", "On main")
        let session = try await fixture.thread(.fullAccess)
        _ = await fixture.push(session)
        let (request, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("protected branch on GitLab"))
        try await fixture.engine.extras.respond(to: request.id, .decline)
        let wake = await fixture.harness.server.syntheticTexts.last ?? ""
        #expect(wake.contains("declined"), "\(wake)")
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") && $0.authorized })
    }

    @Test func fullAccessPushesAFeatureBranchAtOnceButForceAlwaysNeedsItsOwnCard() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let session = try await fixture.thread(.fullAccess)
        let first = await fixture.push(session)
        #expect(first.text.contains("Pushed feat/x"), "\(first.text)")
        // Rewrite history: an ordinary push is refused with an explanation, never forced silently.
        try await fixture.setup.repo.git("commit", "-q", "--amend", "-m", "Add x, amended")
        let refused = await fixture.push(session)
        #expect(refused.text.contains("force: true"))
        #expect(await fixture.cards(.gitForcePush).isEmpty)
        let asked = await fixture.push(session, force: true)
        #expect(asked.text.contains("Asked the user"))
        let (request, approval) = try #require(await fixture.cards(.gitForcePush).first)
        #expect(approval.title.contains("Force push") && approval.detail.contains("Force: YES"))
        try await fixture.engine.extras.respond(to: request.id, .approve(always: false))
        let wake = await fixture.harness.server.syntheticTexts.last ?? ""
        #expect(wake.contains("force-with-lease"), "\(wake)")
    }

    // MARK: F06: fail closed in Full access

    /// GitLab cannot say whether the branch is protected (a 403 for a token with repository scopes only): the card
    /// shows, says so, and nothing is pushed.
    @Test func fullAccessShowsTheCardWhenProtectionCannotBeChecked() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        fixture.fake.fail("repository/branches/feat", status: 403)
        let session = try await fixture.thread(.fullAccess)
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"), "\(result.text)")
        let (_, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("Could not check whether feat/x is a protected branch"))
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") && $0.authorized })
    }

    /// The default branch is `develop` on GitLab, `origin/HEAD` was never recorded (a project made with `git init`
    /// and published from BelloCode), and the branch is not protected: Full access still asks.
    @Test func fullAccessShowsTheCardForADefaultBranchOtherThanMain() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        fixture.fake.edit("group/project") { $0.defaultBranch = "develop"; $0.branches.append("develop") }
        try await fixture.setup.repo.git("switch", "-q", "-c", "develop")
        let session = try await fixture.thread(.fullAccess)
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"), "\(result.text)")
        let (_, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("develop is the repository's default branch"))
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") && $0.authorized })
    }

    /// Neither GitLab (no default branch reported) nor `origin/HEAD` (never recorded) names the default branch:
    /// unknown, so the card shows.
    @Test func fullAccessShowsTheCardWhenTheDefaultBranchIsUnknown() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        fixture.fake.edit("group/project") { $0.defaultBranch = "" }
        let session = try await fixture.thread(.fullAccess)
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"), "\(result.text)")
        let (_, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("Could not tell whether feat/x is the repository's default branch"), "\(approval.detail)")
    }

    /// V13: a branch response without the `protected` flag is not a "no": the card shows and nothing is pushed.
    @Test func fullAccessShowsTheCardWhenTheProtectionFlagIsMissing() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        fixture.fake.fail("repository/branches/feat", ForgeResponse(status: 200, headers: ["content-type": "application/json"], body: Data(#"{"name":"feat/x","can_push":true}"#.utf8)))
        let session = try await fixture.thread(.fullAccess)
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"), "\(result.text)")
        let (_, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("Could not check whether feat/x is a protected branch"), "\(approval.detail)")
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") && $0.authorized })
    }

    /// V13: GitLab's project lookup fails and the local `origin/HEAD` still names the old default (`main`). That
    /// record cannot prove `feat/x` is not the default now: the card shows and nothing is pushed.
    @Test func fullAccessShowsTheCardWhenOnlyAStaleOriginHeadAnswers() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        fixture.fake.edit("group/project") { $0.defaultBranch = "feat/x" }
        try await fixture.setup.repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
        // The branch answers normally (unprotected); the project lookup after it fails.
        fixture.fake.fail(
            "repository/branches/feat",
            ForgeResponse(status: 200, headers: ["content-type": "application/json"], body: Data(#"{"name":"feat/x","protected":false,"can_push":true}"#.utf8)))
        fixture.fake.fail("GET projects/group%2Fproject", status: 500)
        let session = try await fixture.thread(.fullAccess)
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"), "\(result.text)")
        let (_, approval) = try #require(await fixture.cards(.gitPush).first)
        #expect(approval.detail.contains("Could not tell whether feat/x is the repository's default branch"), "\(approval.detail)")
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") && $0.authorized })
    }

    /// A branch not on GitLab yet is checked against the protected-branch rules: a wildcard match asks, an
    /// unreadable rule list asks, and no match pushes at once.
    @Test func aNewBranchIsCheckedAgainstProtectedBranchRules() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        fixture.fake.edit("group/project") { $0.protectedBranches.insert("release/*") }
        try await fixture.setup.repo.git("switch", "-q", "-c", "release/1.0")
        let session = try await fixture.thread(.fullAccess)
        #expect(await fixture.push(session).text.contains("Asked the user"))
        #expect(try #require(await fixture.cards(.gitPush).first).1.detail.contains("matches a protected-branch rule"))

        try await fixture.setup.repo.git("switch", "-q", "-c", "feat/unlisted")
        fixture.fake.fail("protected_branches", status: 403)
        let denied = await fixture.push(session)
        #expect(denied.text.contains("Asked the user"), "\(denied.text)")
        #expect(await fixture.cards(.gitPush).contains { $0.1.detail.contains("Could not check whether feat/unlisted is a protected branch") })

        let pushed = await fixture.push(session)
        #expect(pushed.text.contains("Pushed feat/unlisted"), "\(pushed.text)")
    }

    /// 1.0.3 W13 (Astra R15): a successful rules page with an entry that has no string name cannot say the new branch is
    /// unprotected (that entry may be the rule that matches it). Full access shows the card instead of pushing; a
    /// complete matching rule beside the incomplete one is still a yes.
    @Test func anIncompleteProtectedBranchRuleIsUnknownNotUnprotected() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        try await fixture.setup.repo.git("switch", "-q", "-c", "feat/incomplete")
        let session = try await fixture.thread(.fullAccess)
        func rules(_ json: String) {
            fixture.fake.fail("protected_branches", ForgeResponse(status: 200, headers: ["content-type": "application/json"], body: Data(json.utf8)))
        }
        rules(#"[{"id":1,"name":"main"},{"id":2,"name":null},{"id":3}]"#)
        let result = await fixture.push(session)
        #expect(result.text.contains("Asked the user"), "\(result.text)")
        #expect(await fixture.cards(.gitPush).contains { $0.1.detail.contains("Could not check whether feat/incomplete is a protected branch") })
        #expect(!fixture.setup.server.recorded().contains { $0.path.hasSuffix("git-receive-pack") && $0.authorized }, "nothing was pushed")

        rules(#"[{"id":1,"name":"feat/*"},{"id":2}]"#)
        #expect(await fixture.push(session).text.contains("Asked the user"))
        #expect(await fixture.cards(.gitPush).contains { $0.1.detail.contains("feat/incomplete matches a protected-branch rule") })
    }

    @Test func protectedBranchRulesMatchLikeGitLab() {
        #expect(GitLabProvider.protectedBranchRule("main", matches: "main"))
        #expect(!GitLabProvider.protectedBranchRule("main", matches: "main2"))
        #expect(GitLabProvider.protectedBranchRule("release/*", matches: "release/1.0"))
        #expect(GitLabProvider.protectedBranchRule("release/*", matches: "release/a/b"))
        #expect(!GitLabProvider.protectedBranchRule("release/*", matches: "hotfix/release/1"))
        #expect(GitLabProvider.protectedBranchRule("*-stable", matches: "1-0-stable"))
        #expect(GitLabProvider.protectedBranchRule("*", matches: "anything"))
        #expect(GitLabProvider.protectedBranchRule("a*b*c", matches: "aXbYc") && !GitLabProvider.protectedBranchRule("a*b*c", matches: "aXcYb"))
        #expect(!GitLabProvider.protectedBranchRule("ab*ba", matches: "aba"))
    }
}
