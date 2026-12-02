import BelloCore
import Foundation
import OpenCodeKit
import Testing

@testable import Engine

/// 1.0.3 W13 (Astra R6): at the open-request limit a card is admitted together with its payload or not at all. A tool
/// never says a card is shown when it is not, a scheduled task whose card was refused gets it when a slot frees, and a
/// refused card never evicts or leaves behind earlier accepted work.
@Suite("Card admission at the limit", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct CardAdmissionTests {
    static func filler(_ tag: String) -> AppRequest {
        AppRequest(id: AppRequest.makeID(tag), sessionID: SessionID("ses_fill"), kind: .secret(SecretPrompt(label: tag, reason: "r")), received: .now)
    }

    /// Fills the open set up to `count` with unrelated cards; returns their IDs.
    static func fill(_ engine: Engine, to count: Int) async throws -> [String] {
        var ids: [String] = []
        while await engine.core.appRequests().count < count {
            let card = filler("fill\(ids.count)")
            try await engine.core.putAppRequest(card)
            ids.append(card.id)
        }
        return ids
    }

    static func scheduleCard(_ engine: Engine, task: String) async -> AppRequest? {
        await engine.core.appRequests().first { request in
            if case .approval(let approval) = request.kind { approval.action == .schedule && approval.subjectID == task } else { false }
        }
    }

    /// Astra's case: all 128 slots are taken and an agent calls schedule_task. The tool must not say a card is shown;
    /// the task waits for approval, and its card appears once a slot frees.
    @Test func aScheduleWhoseCardIsRefusedSaysSoAndGetsItsCardWhenASlotFrees() async throws {
        let fixture = try await ExtrasToolTests.Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let session = try await engine.createThread(in: "/tmp/mock-extras", title: "scheduler")
        try await waitUntil("graph") { engine.orchestration.node(session.id) != nil }
        let fillers = try await Self.fill(engine, to: EngineCore.openAppRequestLimit)

        let result = await fixture.call("schedule_task", ["name": "Nightly", "prompt": "Triage", "everyMinutes": 60], session: session.id)
        #expect(!result.isError, "\(result.text)")
        #expect(!result.text.contains("a card is shown"), "\(result.text)")
        #expect(result.text.contains("no card could be shown yet"), "\(result.text)")
        let task = try #require(engine.extras.schedules.tasks.first { $0.name == "Nightly" })
        #expect(task.approval == .pending && !task.isActive)
        #expect(await Self.scheduleCard(engine, task: task.id) == nil)
        #expect(await engine.core.appRequests().count == EngineCore.openAppRequestLimit)

        await engine.core.resolveAppRequest(fillers[0])
        #expect(await waitUntilAsync(timeout: .seconds(20)) { await Self.scheduleCard(engine, task: task.id) != nil }, "the missing card is raised")
        #expect(await engine.core.appRequests().count == EngineCore.openAppRequestLimit)
    }

    /// Astra's audit: with the GitLab payload map full (16) and the open set full, a refused insertion used to evict an
    /// earlier admitted payload, so that card could no longer be approved. Now the refused one is simply not kept.
    @Test func aRefusedGitLabCardEvictsNoEarlierPayload() async throws {
        let fixture = try await ExtrasToolTests.Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let hub = try #require(engine.extras)
        let ref = MergeRequestRef(instance: "https://gitlab.example.com", projectPath: "team/app", iid: 1)
        func write(_ index: Int) -> PendingGitLabWrite {
            PendingGitLabWrite(sessionID: SessionID("ses_gl"), action: .retry(ref, jobID: index), sha: nil, summary: "retry \(index)", digest: "d\(index)")
        }
        for index in 0..<ExtrasHub.maxPendingGitLabWrites {
            try await hub.raiseGitLabCard(write(index), title: "Retry", detail: "job \(index)", scope: "s")
        }
        let admitted = Set(hub.pendingGitLabWrites.keys)
        #expect(admitted.count == ExtrasHub.maxPendingGitLabWrites)
        _ = try await Self.fill(engine, to: EngineCore.openAppRequestLimit)

        await #expect(throws: ExtrasError.self) { try await hub.raiseGitLabCard(write(99), title: "Retry", detail: "job 99", scope: "s") }
        #expect(Set(hub.pendingGitLabWrites.keys) == admitted, "every earlier card can still be approved")
    }

    /// A babysit request for several MRs is one request: when a later card is refused, the cards it raised are taken
    /// back, so the agent's error ("nothing was done") is true.
    @Test func aRefusedBabysitRequestLeavesNoCardsBehind() async throws {
        let fixture = try await ExtrasToolTests.Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        _ = try await Self.fill(engine, to: EngineCore.openAppRequestLimit - 1)
        let caller = ExtrasCaller(sessionID: SessionID("ses_bs"), projectID: ProjectID("prj"), directory: "/tmp/mock-extras", projectDirectory: "/tmp/mock-extras")
        let refs = (1...2).map { MergeRequestRef(instance: "https://gitlab.example.com", projectPath: "team/app", iid: $0) }
        await #expect(throws: ExtrasError.self) { _ = try await engine.extras!.requestBabysit(refs, caller) }
        #expect(await engine.core.appRequests().count == EngineCore.openAppRequestLimit - 1, "the first MR's card was taken back")
    }
}
