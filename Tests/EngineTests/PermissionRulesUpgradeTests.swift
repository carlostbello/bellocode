import BelloCore
import Darwin
import Foundation
import MockOpenCode
import OpenCodeKit
import Testing

@testable import Engine

// 1.0.3 W6: opencode keeps each thread's permission rules, so threads created before the Ask and Auto-edit rules named
// the plugin approvals (W1, F05/F11) kept rules under which `bellocode_other_project` never asked. Every rebuild now
// brings a thread's stored rules up to its mode's current ones, keeping the mode and the agent's restrictions.

@Suite("Permission rules upgrade")
struct PermissionRulesUpgradeRuleTests {
    let planDeny = [
        PermissionRule(action: "edit", resource: "*", effect: .deny),
        PermissionRule(action: "edit", resource: "~/.opencode/plan/*", effect: .allow),
    ]

    @Test func oldAskAndAutoEditRulesGainTheApprovalsAndKeepTheirRestrictions() {
        for mode in [PermissionMode.ask, .autoEdit] {
            let old = PermissionModeRules.rules(for: mode) + planDeny
            let upgraded = PermissionModeRules.upgraded(old)
            #expect(upgraded == PermissionModeRules.rules(for: mode, agentRules: planDeny), "\(mode)")
            #expect(upgraded.flatMap(PermissionModeRules.mode(from:)) == mode, "the mode is unchanged")
        }
    }

    /// V11: a session's own later rule for a plugin approval action (an explicit deny) survives the upgrade, after the
    /// inserted defaults, so it still wins.
    @Test func aSessionsOwnDenyForAPluginActionSurvivesTheUpgrade() {
        let deny = PermissionRule(action: "bellocode_other_project", resource: "*", effect: .deny)
        let old = PermissionModeRules.rules(for: .ask) + planDeny + [deny]
        let upgraded = try? #require(PermissionModeRules.upgraded(old))
        #expect(upgraded?.last == deny, "the deny is still the last rule for its action")
        #expect(upgraded.flatMap(PermissionModeRules.mode(from:)) == .ask)
        #expect(upgraded.map { PermissionModeRules.upgraded($0) == nil } == true, "upgrading again changes nothing")
    }

    @Test func currentRulesAndRulesOfNoModeAreLeftAlone() {
        for mode in PermissionMode.allCases {
            #expect(PermissionModeRules.upgraded(PermissionModeRules.rules(for: mode, agentRules: planDeny)) == nil, "\(mode)")
        }
        #expect(PermissionModeRules.upgraded([]) == nil)
        #expect(PermissionModeRules.upgraded([PermissionRule(action: "edit", resource: "*", effect: .allow)]) == nil)
    }
}

@Suite("Permission rules upgrade against the mock", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct PermissionRulesUpgradeMockTests {
    /// A thread created with the 1.0.2 Ask rules gets the current ones when the engine connects; its mode stays Ask.
    @Test func aThreadWithOldRulesIsUpgradedWhenTheEngineConnects() async throws {
        let harness = try await MockHarness.start()
        let old = PermissionModeRules.rules(for: .ask)
        let created = try await harness.client.createSession(
            SessionCreateRequest(directory: "/tmp/mock-project", title: "old ask", agent: "build", permissions: old))
        let current = try await harness.client.createSession(
            SessionCreateRequest(
                directory: "/tmp/mock-project", title: "current", agent: "build",
                permissions: PermissionModeRules.rules(for: .autoEdit, agentRules: [])))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        let expected = PermissionModeRules.rules(for: .ask, agentRules: [])
        let upgraded = await waitUntilAsync(timeout: .seconds(15)) {
            (try? await harness.client.session(created.id).permissions) == expected
        }
        #expect(upgraded, "the old Ask thread has the current Ask rules")
        #expect(await engine.core.knownSession(SessionID(created.id))?.permissionMode == .ask)
        #expect(try await harness.client.session(current.id).permissions == PermissionModeRules.rules(for: .autoEdit, agentRules: []))
        #expect(await engine.core.statistics.rulesUpgraded == 1, "only the outdated thread is rewritten")
        await engine.stop()
        await harness.stop()
    }
}

/// FV06: an upgrade whose confirmation read fails no longer leaves the thread refusing every send. The read is retried;
/// only a read that shows other rules blocks sending; with no read at all the thread is not blocked and the next rebuild
/// settles it.
@Suite("Permission rules upgrade confirmation", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct PermissionRulesUpgradeConfirmationTests {
    private func oldAskThread(_ harness: MockHarness) async throws -> SessionInfo {
        try await harness.client.createSession(
            SessionCreateRequest(directory: "/tmp/mock-project", title: "old ask", agent: "build", permissions: PermissionModeRules.rules(for: .ask)))
    }

    @Test func anUpgradeWhoseReadBackFailsDoesNotBlockSending() async throws {
        let harness = try await MockHarness.start()
        let created = try await oldAskThread(harness)
        let id = SessionID(created.id)
        let expected = PermissionModeRules.rules(for: .ask, agentRules: [])
        // The write lands but its answer is held; meanwhile every read of the thread fails.
        await harness.server.injectHTTPFault(HTTPFault(method: "PATCH", pathPrefix: "/api/session/\(created.id)", action: .holdResponse(gate: "patch")))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        #expect(await waitUntilAsync(timeout: .seconds(15)) { (try? await harness.client.session(created.id).permissions) == expected })
        await harness.server.injectHTTPFault(.status(503, method: "GET", pathPrefix: "/api/session/\(created.id)", count: nil))
        await harness.server.releaseResponses(gate: "patch")
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await engine.core.isRulesUpgradeUnconfirmed(id) }, "shown as unconfirmed")
        await harness.server.clearHTTPFaults()
        // Not blocked: its rules are its mode's, old or new.
        let sent = try await engine.send("hello", to: id)
        #expect(sent != MessageID(""))
        // The next rebuild reads the current rules and settles it.
        await harness.server.dropEventStreams()
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await !engine.core.isRulesUpgradeUnconfirmed(id) })
        await engine.stop()
        await harness.stop()
    }

    /// R12 (1.0.3 Astra re-verification): the write is refused and then no read of the thread succeeds. Its old rules
    /// may still be in force, so sending is blocked until a read confirms its rules; the next rebuild upgrades it and
    /// sending works again.
    @Test func aRefusedUpgradeThatCannotBeReadBackBlocksSendingUntilConfirmed() async throws {
        let harness = try await MockHarness.start()
        let created = try await oldAskThread(harness)
        let id = SessionID(created.id)
        let expected = PermissionModeRules.rules(for: .ask, agentRules: [])
        // The write waits before it is routed; meanwhile it is set to be refused and every read of the thread to fail.
        await harness.server.injectHTTPFault(HTTPFault(method: "PATCH", pathPrefix: "/api/session/\(created.id)", action: .holdRequest(gate: "patch")))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        let thread = engine.openThread(id)
        try await waitUntil("known") { thread.session != nil }
        await harness.server.injectHTTPFault(.status(500, method: "PATCH", pathPrefix: "/api/session/\(created.id)", count: nil))
        await harness.server.injectHTTPFault(.status(503, method: "GET", pathPrefix: "/api/session/\(created.id)", count: nil))
        await harness.server.releaseResponses(gate: "patch")
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await engine.core.isRulesUpgradeUnconfirmed(id) }, "the read back failed")
        await harness.server.clearHTTPFaults()
        #expect(try await harness.client.session(created.id).permissions != expected, "the old rules are still in force")
        await #expect(throws: (any Error).self, "blocked: the refused upgrade is not confirmed") { _ = try await engine.send("hello", to: id) }
        // The next rebuild reads the rules, upgrades them and confirms it: sending works again.
        await harness.server.dropEventStreams()
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await !engine.core.isRulesUpgradeUnconfirmed(id) })
        #expect(try await harness.client.session(created.id).permissions == expected)
        let sent = try await engine.send("hello", to: id)
        #expect(sent != MessageID(""))
        thread.close()
        await engine.stop()
        await harness.stop()
    }

    /// B4 (Astra): the rebuild listed the thread with outdated rules, then every read of it fails, so the upgrade cannot
    /// even start. The thread stays gated: a send is refused, an app wake (a merge request update) is posted without
    /// starting a run, the person's Resume is refused, and the state is shown. The next rebuild upgrades it and
    /// releases it.
    @Test func anOutdatedThreadWhoseUpgradeReadFailsStaysGatedForSendsAndWakes() async throws {
        let harness = try await MockHarness.start()
        let created = try await oldAskThread(harness)
        let id = SessionID(created.id)
        let old = PermissionModeRules.rules(for: .ask)
        let expected = PermissionModeRules.rules(for: .ask, agentRules: [])
        // Every read of the thread fails; the session list (the rebuild) still works.
        await harness.server.injectHTTPFault(.status(503, method: "GET", pathPrefix: "/api/session/\(created.id)", count: nil))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await engine.core.isPolicyUnconfirmed(id) }, "the failed read keeps it gated")
        try await waitUntil("shown") { engine.root.unconfirmedPolicies.contains(id) }
        // A send is refused.
        await #expect(throws: (any Error).self, "blocked: the outdated rules are not established") { _ = try await engine.send("hello", to: id) }
        // An app wake that can start work is posted without starting a run.
        let hold = try await engine.extras.wake(id, text: "[merge request] pipeline failed", url: "https://gitlab.example/mr/1")
        #expect(hold == .rulesUnconfirmed)
        let posted = await harness.server.syntheticDeliveries.last
        #expect(posted.map { $0.text.contains("pipeline failed") && $0.held } == true, "posted, not started")
        let metadata = await harness.server.syntheticMetadata(containing: "pipeline failed")
        #expect(metadata?[EngineCore.heldWakeMetadataKey]?.stringValue == WakeHold.rulesUnconfirmed.reason)
        // The person's own Resume (no hold check) is refused like a send.
        await #expect(throws: (any Error).self) {
            try await engine.core.postSynthetic(id, text: "[BelloCode resume] continue", resume: true, honoursHold: false)
        }
        #expect(await !harness.server.syntheticTexts.contains { $0.contains("continue") })
        // The next rebuild reads, upgrades and confirms the rules: sending and wakes work again.
        await harness.server.clearHTTPFaults()
        #expect(try await harness.client.session(created.id).permissions == old, "nothing was written: the old rules were in force")
        await harness.server.dropEventStreams()
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await !engine.core.isPolicyUnconfirmed(id) })
        #expect(try await harness.client.session(created.id).permissions == expected)
        try await waitUntil("no longer shown") { !engine.root.unconfirmedPolicies.contains(id) }
        let sent = try await engine.send("hello", to: id)
        #expect(sent != MessageID(""))
        await engine.stop()
        await harness.stop()
    }

    /// B4: a wake into a thread whose rules upgrade is still running waits for it, so it never starts work under the
    /// outdated rules; once the upgrade is confirmed the wake starts the run.
    @Test func aWakeDuringARulesUpgradeWaitsForIt() async throws {
        let harness = try await MockHarness.start()
        let created = try await oldAskThread(harness)
        let id = SessionID(created.id)
        let expected = PermissionModeRules.rules(for: .ask, agentRules: [])
        await harness.server.injectHTTPFault(HTTPFault(method: "PATCH", pathPrefix: "/api/session/\(created.id)", action: .holdRequest(gate: "patch")))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        #expect(await waitUntilAsync(timeout: .seconds(15)) { await engine.core.policyChainCount > 0 }, "the upgrade is running")
        let wake = Task { try await engine.extras.wake(id, text: "[merge request] approved", url: "https://gitlab.example/mr/2") }
        // The wake is not posted while the upgrade holds the thread's policy chain (an absence: checked for a short while,
        // with the upgrade's write held at the server the whole time).
        #expect(await waitUntilAsync(timeout: .milliseconds(500)) { await harness.server.syntheticTexts.contains { $0.contains("approved") } } == false)
        #expect(await engine.core.policyChainCount > 0, "the upgrade still holds the chain")
        await harness.server.releaseResponses(gate: "patch")
        let hold = try await wake.value
        #expect(hold == nil, "started once the rules were confirmed")
        #expect(try await harness.client.session(created.id).permissions == expected)
        let delivered = await harness.server.syntheticDeliveries.last
        #expect(delivered.map { $0.text.contains("approved") && !$0.held } == true)
        await engine.stop()
        await harness.stop()
    }

    @Test func anUpgradeTheServerShowsWasNotAppliedBlocksSendingWithAClearReason() async throws {
        let harness = try await MockHarness.start()
        let created = try await oldAskThread(harness)
        let id = SessionID(created.id)
        // The write is refused; the read back shows the old rules.
        await harness.server.injectHTTPFault(.status(500, method: "PATCH", pathPrefix: "/api/session/\(created.id)", count: nil))
        let engine = try makeEngine(harness)
        await engine.start()
        try await waitUntil("live") { engine.root.connection == .live }
        let thread = engine.openThread(id)
        try await waitUntil("known") { thread.session != nil }
        var refusal: (any Error)?
        let refused = await waitUntilAsync(timeout: .seconds(15)) {
            do {
                _ = try await engine.send("hello", to: id)
                return false
            } catch {
                refusal = error
                return true
            }
        }
        #expect(refused, "blocked: the server shows the rules were not applied")
        #expect(EngineError.from(refusal!).userMessage.contains("Choose the permission mode again"))
        #expect(await !engine.core.isRulesUpgradeUnconfirmed(id))
        thread.close()
        await harness.server.clearHTTPFaults()
        await engine.stop()
        await harness.stop()
    }
}

/// On the pinned opencode with the bundled plugin, no model prompt: a thread created with the 1.0.2 Ask rules lets an
/// agent act on another project without asking; after BelloCode relaunches against the same data it asks, its mode is
/// still Ask, and the person's saved "always" for a project still applies.
@Suite("Permission rules upgrade real binary", .serialized, .enabled(if: EngineRepo.vendoredOpencode != nil, "run Scripts/fetch-opencode.sh"),
       .timeLimit(.minutes(10)))
@MainActor
struct PermissionRulesUpgradeRealBinaryTests {
    func makeEngine(_ executable: URL, repo: TempRepo) throws -> (Engine, ServerSupervisor) {
        let supervisor = ServerSupervisor(
            configuration: ServerConfiguration(
                executableURL: executable, dataRoot: repo.base.appending(path: "server", directoryHint: .isDirectory),
                expectedVersion: EngineRepo.pinnedVersion, pluginDirectory: OrchestrationRealBinaryTests.pluginDirectory))
        var configuration = EngineConfiguration(server: .supervised(supervisor), store: .inMemory)
        configuration.defaultDirectory = repo.path
        return (try Engine(configuration: configuration), supervisor)
    }

    func stop(_ engine: Engine, _ supervisor: ServerSupervisor) async {
        let pid = await supervisor.childPID
        await engine.stop()
        if let pid { #expect(kill(pid, 0) != 0, "server child \(pid) still running") }
    }

    @Test func anOldAskThreadAsksForAnotherProjectAfterRelaunch() async throws {
        let executable = try #require(EngineRepo.vendoredOpencode)
        let repo = try await TempRepo.make("project")
        defer { repo.remove() }

        // Before: a thread with the rules 1.0.2 wrote for Ask (the mode's rules and the agent's restrictions).
        var (engine, supervisor) = try makeEngine(executable, repo: repo)
        await engine.start()
        await engine.addProject(directory: repo.path)
        try await waitUntil("live", timeout: .seconds(30)) { engine.root.connection == .live }
        var client = try await engine.core.currentClient()
        _ = try await client.orchestrationInfo(directory: repo.path)
        let agentRules = try await client.agent("build", directory: repo.path).permissions
        let old = PermissionModeRules.rules(for: .ask) + PermissionModeRules.restrictions(of: agentRules)
        let thread = try await client.createSession(
            SessionCreateRequest(directory: repo.path, title: "1.0.2 ask thread", agent: "build", permissions: old))
        func evaluate(_ directory: String) async throws -> PermissionEvaluation {
            try await client.evaluatePermission(
                sessionID: thread.id,
                PermissionCreateRequest(action: "bellocode_other_project", resources: [directory], save: [directory]))
        }
        #expect(try await evaluate("/elsewhere/before").effect == .allow, "the 1.0.2 rules let it act without asking")
        // The person's saved "always" for one other project (from a thread that asked).
        let asking = try await engine.createThread(in: repo.path, title: "current ask", permissionMode: .ask)
        let request = PermissionCreateRequest(action: "bellocode_other_project", resources: ["/elsewhere/saved"], save: ["/elsewhere/saved"])
        let first = try await client.evaluatePermission(sessionID: asking.id.rawValue, request)
        #expect(first.effect == .ask)
        try await client.replyPermission(sessionID: asking.id.rawValue, requestID: first.id, decision: .always)
        await stop(engine, supervisor)

        // Relaunch against the same data: the launch rebuild upgrades the thread.
        (engine, supervisor) = try makeEngine(executable, repo: repo)
        await engine.start()
        await engine.addProject(directory: repo.path)
        try await waitUntil("live after relaunch", timeout: .seconds(30)) { engine.root.connection == .live }
        client = try await engine.core.currentClient()
        let expected = PermissionModeRules.rules(for: .ask, agentRules: agentRules)
        let upgraded = await waitUntilAsync(timeout: .seconds(30)) { (try? await client.session(thread.id).permissions) == expected }
        #expect(upgraded, "the stored rules are the current Ask rules")
        #expect(await engine.core.knownSession(SessionID(thread.id))?.permissionMode == .ask, "the mode is unchanged")
        #expect(try await evaluate("/elsewhere/after").effect == .ask, "another project now asks")
        #expect(try await evaluate("/elsewhere/saved").effect == .allow, "the saved always for that project still applies")
        await stop(engine, supervisor)
    }
}
