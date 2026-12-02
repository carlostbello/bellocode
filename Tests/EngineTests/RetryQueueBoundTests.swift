import BelloCore
import Foundation
import OpenCodeKit
import GRDB
import Testing

@testable import Engine

/// A16 (docs/reviews/v1.0.2-astra-review-and-parity.md): while the database cannot be written, the app-owned rows
/// waiting to be retried stay bounded, and nothing accepted is lost when writing works again.
@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct RetryQueueBoundTests {
    struct DiskFull: Error {}

    static func card(_ tag: String) -> AppRequest {
        AppRequest(
            id: AppRequest.makeID(tag), sessionID: SessionID("ses_app"), kind: .secret(SecretPrompt(label: tag, reason: "r")), received: .now)
    }

    @Test func answeredAppRequestsDoNotGrowTheRetryBatchWithoutBound() async throws {
        let engine = try makeOfflineEngine { configuration in
            configuration.writeInterval = .milliseconds(5)
            configuration.writeRetryBackoff = BackoffPolicy(initial: .milliseconds(5), maximum: .milliseconds(20))
        }
        await engine.start()
        let stays = Self.card("stays")
        let answeredLater = Self.card("answered")
        try await engine.core.putAppRequest(stays)
        try await engine.core.putAppRequest(answeredLater)
        await engine.core.flush()
        #expect(Set(try await engine.store.pendingRequests().map(\.id)) == [stays.id, answeredLater.id])

        await engine.store.setWriteHook { _ in throw DiskFull() }
        let count = 4 * EngineCore.appRequestWriteLimit
        for index in 0..<count {
            let card = Self.card("burst\(index)")
            try await engine.core.putAppRequest(card)
            await engine.core.resolveAppRequest(card.id)
        }
        await engine.core.resolveAppRequest(answeredLater.id)
        let opened = Self.card("opened")
        try await engine.core.putAppRequest(opened)
        await engine.core.flush()
        try await waitUntil("the write failure is shown") { engine.root.storage == .writeFailing }
        let retained = await engine.core.pendingWriteRows
        #expect(retained <= EngineCore.appRequestWriteLimit + 1, "retained \(retained) rows for \(count) answered requests")
        #expect(await engine.core.statistics.appRequestWritesCompacted > 0)

        // Writing works again: the table is exactly the open requests.
        await engine.store.setWriteHook(nil)
        await engine.core.flush()
        try await waitUntil("saved") { engine.root.storage == .ok }
        #expect(Set(try await engine.store.pendingRequests().map(\.id)) == [stays.id, opened.id])
        #expect(await engine.core.pendingWriteRows == 0)
        await engine.stop()
    }

    /// A16: the open set itself is bounded at admission. Past `openAppRequestLimit` a new card is refused with a
    /// reason (an existing one may still be replaced, and answering one frees a slot). While writes fail with the open
    /// set full, compaction leaves room below its threshold, so it runs once per many changes, not on each.
    @Test func openAppRequestsAreBoundedAtAdmission() async throws {
        #expect(EngineCore.openAppRequestLimit < EngineCore.appRequestWriteLimit)
        let engine = try makeOfflineEngine { configuration in
            configuration.writeInterval = .milliseconds(5)
            configuration.writeRetryBackoff = BackoffPolicy(initial: .milliseconds(5), maximum: .milliseconds(20))
        }
        await engine.start()
        var open: [AppRequest] = []
        for index in 0..<EngineCore.openAppRequestLimit {
            let card = Self.card("open\(index)")
            try await engine.core.putAppRequest(card)
            open.append(card)
        }
        let refused = Self.card("refused")
        await #expect(throws: ExtrasError.self) { try await engine.core.putAppRequest(refused) }
        #expect(await engine.core.appRequest(refused.id) == nil, "the refused card is not shown")
        try await engine.core.putAppRequest(open[0])
        await engine.core.resolveAppRequest(open[1].id)
        try await engine.core.putAppRequest(refused)
        #expect(await engine.core.appRequests().count == EngineCore.openAppRequestLimit)

        await engine.store.setWriteHook { _ in throw DiskFull() }
        let changes = 2_000
        // Each step answers the oldest open card and admits a new one: the set stays full, the rows keep coming.
        var queue = await engine.core.appRequests().map(\.id)
        for index in 0..<(changes / 2) {
            await engine.core.resolveAppRequest(queue.removeFirst())
            let card = Self.card("next\(index)")
            try await engine.core.putAppRequest(card)
            queue.append(card.id)
        }
        await engine.core.flush()
        let retained = await engine.core.pendingWriteRows
        #expect(retained <= EngineCore.appRequestWriteLimit + 1, "retained \(retained) rows")
        let compactions = await engine.core.statistics.appRequestWritesCompacted
        #expect(compactions > 0)
        #expect(compactions <= changes / (EngineCore.appRequestWriteLimit - EngineCore.openAppRequestLimit) + 1, "\(compactions) compactions for \(changes) changes")
        await engine.store.setWriteHook(nil)
        await engine.core.flush()
        try await waitUntil("saved") { engine.root.storage == .ok }
        #expect(Set(try await engine.store.pendingRequests().map(\.id)) == Set(await engine.core.appRequests().map(\.id)))
        await engine.stop()
    }

    @Test func aSnapshotMergedBeforeLaterWritesKeepsThem() {
        let open = PendingRequest.app(Self.card("open"))
        let later = Self.card("later")
        var batch = StoreBatch()
        batch.resolvedRequests = (0..<10).map { "\(AppRequest.idPrefix)gone\($0)" }
        batch.compactAppRequests(open: [open])
        #expect(batch.replaceAllAppRequests)
        #expect(batch.appRequestRowCount == 1)
        var newer = StoreBatch()
        newer.pending = [.app(later)]
        newer.resolvedRequests = [open.id]
        batch.merge(newer)
        #expect(batch.pending.map(\.id) == [later.id])
        #expect(batch.resolvedRequests == [open.id])
        #expect(batch.appOwned.replaceAllAppRequests && !batch.cacheOnly.replaceAllAppRequests)
    }
}
