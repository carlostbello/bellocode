import BelloCore
import Foundation
import MockOpenCode
import OpenCodeKit
import Testing

@testable import Engine

/// 1.0.3: GitLab extras after a dropped change batch (A14, docs/reviews/v1.0.2-astra-review-and-parity.md) and an
/// unlinked merge request staying unlinked (F10, docs/reviews/v1.0.2-fable-review-and-parity.md).
@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct ExtrasResyncTests {
    typealias Fixture = ExtrasToolTests.Fixture
    static let directory = "/tmp/mock-extras"

    static func pushStep(_ iid: Int) -> TurnStep {
        TurnStep.tool(
            "bash", input: ["command": "git push -u origin feat/checklist"],
            output: "remote: View merge request for feat/checklist:\nremote:   \(GitLabFixtures.instance.baseURL)/platform/rocket/-/merge_requests/\(iid)\n",
            duration: 10)
    }

    static func ref(_ iid: Int) -> MergeRequestRef { MergeRequestRef(instance: GitLabFixtures.instance.baseURL, projectPath: "platform/rocket", iid: iid) }

    /// A completed `bash` push whose output names an MR, in a thread nobody has.
    static func junk(_ index: Int) -> ProjectionChange {
        let id = MessageID("msg_junk\(index)")
        let call = ToolCall(
            callID: "c", name: "bash", status: .completed, input: RawJSON(#"{"command":"echo"}"#),
            output: [.text("https://elsewhere.test/a/b/-/merge_requests/\(index)")])
        return .message(Message(
            id: id, sessionID: SessionID("ses_junk"), kind: .assistant(AssistantInfo(isOpen: false)), created: Timestamp(milliseconds: 1),
            parts: [Part(id: Part.makeID(message: id, .tool(callID: "c")), index: 0, content: .tool(call))]))
    }

    // MARK: A14

    /// A dropped lineage batch (overflow, or the store's reload signal) rebuilds archive state, links and watches from
    /// the engine's session index: a removal and an archive the hub never saw still take effect.
    @Test func aDroppedLineageBatchIsRebuiltFromTheSessionIndex() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let extras = engine.extras!
        _ = try await extras.mergeRequests.saveInstance(baseURL: GitLabFixtures.instance.baseURL, token: nil)
        let kept = try await engine.createThread(in: Self.directory, title: "kept")
        let gone = try await engine.createThread(in: Self.directory, title: "gone")
        try await waitUntil("graph") { engine.orchestration.node(kept.id) != nil && engine.orchestration.node(gone.id) != nil }
        try await extras.mergeRequests.setWatching(GitLabFixtures.ref, for: kept.id, true)
        try await extras.mergeRequests.setWatching(GitLabFixtures.ref, for: gone.id, true)
        let keptBefore = try #require(await engine.core.knownSession(kept.id))
        let goneBefore = try #require(await engine.core.knownSession(gone.id))

        try await engine.setArchived(kept.id, true)
        try await engine.deleteThread(gone.id)
        try await waitUntil("the hub saw both") { extras.pause(kept.id) == .archived && extras.mergeRequests.watch(gone.id, GitLabFixtures.ref.url) == nil }
        // Those changes are lost to the hub: it still has the earlier view of both threads.
        var stale = ChangeSet()
        stale.sessions = [kept.id: keptBefore, gone.id: goneBefore]
        await extras.applyLineage(stale)
        #expect(extras.pause(kept.id) == .none)
        #expect(extras.mergeRequests.watch(gone.id, GitLabFixtures.ref.url) != nil)

        var dropped = ChangeSet()
        dropped.overflowed = true
        await extras.applyLineage(dropped)
        #expect(extras.pause(kept.id) == .archived, "the archive is restored from the index")
        #expect(extras.mergeRequests.watch(gone.id, GitLabFixtures.ref.url) == nil, "the removed thread's watch is gone")
        #expect(extras.mergeRequests.links(for: gone.id).isEmpty)
        #expect(extras.mergeRequests.watch(kept.id, GitLabFixtures.ref.url) != nil, "a present thread keeps its watch")
    }

    /// A push output whose change was in a dropped batch is still auto-linked: the hub rescans the engine's cached
    /// messages when its batch overflowed.
    @Test func aPushOutputInADroppedBatchIsStillLinked() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let harness = fixture.harness
        let extras = engine.extras!
        _ = try await extras.mergeRequests.saveInstance(baseURL: GitLabFixtures.instance.baseURL, token: nil)
        let first = try await engine.createThread(in: Self.directory, title: "first")
        let second = try await engine.createThread(in: Self.directory, title: "second")
        try await waitUntil("graph") { engine.orchestration.node(first.id) != nil && engine.orchestration.node(second.id) != nil }

        // The hub's output consumer is busy linking the first push (its metadata write is held at the server).
        await harness.server.injectHTTPFault(
            HTTPFault(method: "PATCH", pathPrefix: "/api/session/\(first.id.rawValue)", action: .holdRequest(gate: "links")))
        await harness.server.enqueueScript(TurnScript { Self.pushStep(41) }, for: first.id.rawValue)
        _ = try await engine.send("push", to: first.id)
        try #require(await waitUntilAsync(timeout: .seconds(30)) { await harness.server.heldResponseCount(gate: "links") > 0 })

        // Meanwhile the second push lands in the engine (published, waiting for the busy consumer)…
        await harness.server.enqueueScript(TurnScript { Self.pushStep(43) }, for: second.id.rawValue)
        _ = try await engine.send("push", to: second.id)
        try #require(await waitUntilAsync(timeout: .seconds(30)) {
            await engine.core.cachedMessages(where: MergeRequestHints.mayContain).contains { $0.sessionID == second.id }
        })
        // …and more than the consumer's limit of other outputs pile up behind it: the batch is dropped.
        engine.store.changes.publish((0...engine.store.changes.subscriberLimit).map(Self.junk))
        await harness.server.releaseResponses(gate: "links")

        try await waitUntil("the first push is linked", timeout: .seconds(30)) { extras.mergeRequests.links(for: first.id).contains { $0.ref == Self.ref(41) } }
        try await waitUntil("the dropped push is linked", timeout: .seconds(30)) {
            extras.mergeRequests.links(for: second.id).contains { $0.ref == Self.ref(43) }
        }
    }

    /// The push output of a dropped batch was also evicted from the engine's message cache before the rescan (a busy
    /// consumer, a full cache): the rescan reads the store, so it is still linked.
    @Test func aPushOutputEvictedBeforeTheRescanIsStillLinked() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let harness = fixture.harness
        let extras = engine.extras!
        _ = try await extras.mergeRequests.saveInstance(baseURL: GitLabFixtures.instance.baseURL, token: nil)
        let first = try await engine.createThread(in: Self.directory, title: "first")
        let second = try await engine.createThread(in: Self.directory, title: "second")
        try await waitUntil("graph") { engine.orchestration.node(first.id) != nil && engine.orchestration.node(second.id) != nil }

        await harness.server.injectHTTPFault(
            HTTPFault(method: "PATCH", pathPrefix: "/api/session/\(first.id.rawValue)", action: .holdRequest(gate: "links")))
        await harness.server.enqueueScript(TurnScript { Self.pushStep(41) }, for: first.id.rawValue)
        _ = try await engine.send("push", to: first.id)
        try #require(await waitUntilAsync(timeout: .seconds(30)) { await harness.server.heldResponseCount(gate: "links") > 0 })

        await harness.server.enqueueScript(TurnScript { Self.pushStep(43) }, for: second.id.rawValue)
        _ = try await engine.send("push", to: second.id)
        try #require(await waitUntilAsync(timeout: .seconds(30)) {
            await engine.core.cachedMessages(where: MergeRequestHints.mayContain).contains { $0.sessionID == second.id }
        })
        // The second push is written, then leaves the cache (as eviction does under load)…
        await engine.core.flush()
        await engine.core.evictCachedMessagesForTesting(in: second.id)
        #expect(await !engine.core.cachedMessages(where: MergeRequestHints.mayContain).contains { $0.sessionID == second.id })
        // …and its batch is dropped.
        engine.store.changes.publish((0...engine.store.changes.subscriberLimit).map(Self.junk))
        await harness.server.releaseResponses(gate: "links")

        try await waitUntil("the first push is linked", timeout: .seconds(30)) { extras.mergeRequests.links(for: first.id).contains { $0.ref == Self.ref(41) } }
        try await waitUntil("the evicted push is linked", timeout: .seconds(30)) {
            extras.mergeRequests.links(for: second.id).contains { $0.ref == Self.ref(43) }
        }
    }

    // MARK: F10

    /// An MR linked from push output and then unlinked stays unlinked when the output is seen again: after a relaunch
    /// (a fresh service reading the thread's metadata) and when the message comes back into the cache.
    @Test func anUnlinkedMergeRequestStaysUnlinked() async throws {
        let fixture = try await Fixture.start()
        defer { Task { await fixture.stop() } }
        let engine = fixture.engine
        let extras = engine.extras!
        _ = try await extras.mergeRequests.saveInstance(baseURL: GitLabFixtures.instance.baseURL, token: nil)
        let thread = try await engine.createThread(in: Self.directory, title: "push")
        try await waitUntil("graph") { engine.orchestration.node(thread.id) != nil }
        let output = "remote:   \(GitLabFixtures.ref.url)\n"
        await extras.mergeRequests.noticeCommand(partID: "prt_push", sessionID: thread.id, command: "git push", output: output)
        #expect(extras.mergeRequests.links(for: thread.id).map(\.ref) == [GitLabFixtures.ref])
        try await extras.mergeRequests.unlink([GitLabFixtures.ref], from: thread.id)
        #expect(extras.mergeRequests.links(for: thread.id).isEmpty)

        // The same output seen again in this run (the part was forgotten, or it is a copy in another part).
        await extras.mergeRequests.noticeCommand(partID: "prt_push_again", sessionID: thread.id, command: "git push", output: output)
        #expect(extras.mergeRequests.links(for: thread.id).isEmpty)

        // A relaunch: a new service whose only memory is the thread's metadata.
        let relaunched = MergeRequestService(
            store: engine.store, clock: ManualWallClock(Date(timeIntervalSince1970: 1_800_000_000)), transport: fixture.gitLab,
            tokens: GitLabFixtures.tokens(), baseInterval: 120, maxBackoff: 1_800, autoPoll: false)
        relaunched.host = extras
        await relaunched.start()
        #expect(relaunched.instances.map(\.baseURL) == [GitLabFixtures.instance.baseURL])
        await relaunched.noticeCommand(partID: "prt_push", sessionID: thread.id, command: "git push", output: output)
        #expect(relaunched.links(for: thread.id).isEmpty, "the push output does not bring it back")
        let metadata = await engine.core.knownSession(thread.id)?.metadata
        #expect(LinkedMergeRequest.decode(fromMetadata: metadata).isEmpty)
        #expect(UnlinkedMergeRequests.decode(fromMetadata: metadata) == [GitLabFixtures.ref.url])

        // Linking it on purpose works, and takes it off the unlinked list.
        try await relaunched.link([GitLabFixtures.ref], to: thread.id, source: .user)
        #expect(relaunched.links(for: thread.id).map(\.ref) == [GitLabFixtures.ref])
        #expect(UnlinkedMergeRequests.decode(fromMetadata: await engine.core.knownSession(thread.id)?.metadata).isEmpty)
        relaunched.shutdown()
    }

    @Test func theUnlinkedListIsBoundedNewestLast() {
        var list: [String] = []
        for index in 0..<(UnlinkedMergeRequests.limit + 5) { list = UnlinkedMergeRequests.adding(["u\(index)"], to: list) }
        #expect(list.count == UnlinkedMergeRequests.limit)
        #expect(list.last == "u\(UnlinkedMergeRequests.limit + 4)")
        list = UnlinkedMergeRequests.adding(["u10"], to: list)
        #expect(list.last == "u10" && list.filter { $0 == "u10" }.count == 1)
    }
}

/// 1.0.3 W13 (Astra R8): the rescan after a dropped batch reads the store in pages until none are left, so an evicted
/// push output stays discoverable behind any number of newer messages that merely mention merge requests.
@Suite("Merge request rescan paging", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct MergeRequestRescanPagingTests {
    static func message(_ id: String, session: String, created: Double, output: String) -> Message {
        let messageID = MessageID(id)
        let call = ToolCall(
            callID: "c", name: "bash", status: .completed, input: RawJSON(#"{"command":"git push"}"#), output: [.text(output)])
        return Message(
            id: messageID, sessionID: SessionID(session), kind: .assistant(AssistantInfo(isOpen: false)), created: Timestamp(milliseconds: created),
            parts: [Part(id: Part.makeID(message: messageID, .tool(callID: "c")), index: 0, content: .tool(call))])
    }

    /// Astra's case: one persisted actionable push, then 512 newer messages containing `merge_requests`, none cached.
    @Test func anOlderPushBehindAFullPageOfNewerMatchesIsStillFound() async throws {
        let engine = try makeOfflineEngine()
        await engine.start()
        defer { Task { await engine.stop() } }
        let push = Self.message(
            "msg_push", session: "ses_push", created: 1_000,
            output: "remote:   \(GitLabFixtures.instance.baseURL)/platform/rocket/-/merge_requests/41\n")
        var batch = StoreBatch()
        batch.messages = [push] + (0..<ExtrasHub.rescanLimit).map { index in
            Self.message("msg_newer\(index)", session: "ses_noise", created: 2_000 + Double(index), output: "see merge_requests in the docs")
        }
        try await engine.store.apply(batch)
        #expect(await !engine.core.cachedMessages(where: MergeRequestHints.mayContain).contains { $0.id == push.id })

        let found = await engine.core.rescanMessages(containing: "merge_requests", limit: ExtrasHub.rescanLimit, where: MergeRequestHints.mayContain)
        #expect(found.map(\.id) == [push.id], "the push is found; the newer messages name no merge request")
        // The paging also works at a page boundary and with several pages.
        let small = await engine.core.rescanMessages(containing: "merge_requests", limit: 7, where: { _ in true })
        #expect(small.count == ExtrasHub.rescanLimit + 1)
        #expect(small.first?.id == push.id)
    }
}
