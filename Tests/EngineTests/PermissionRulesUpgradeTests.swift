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
