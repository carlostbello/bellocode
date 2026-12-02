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
        await engine.core.putAppRequest(stays)
        await engine.core.putAppRequest(answeredLater)
        await engine.core.flush()
        #expect(Set(try await engine.store.pendingRequests().map(\.id)) == [stays.id, answeredLater.id])

        await engine.store.setWriteHook { _ in throw DiskFull() }
        let count = 4 * EngineCore.appRequestWriteLimit
        for index in 0..<count {
            let card = Self.card("burst\(index)")
            await engine.core.putAppRequest(card)
            await engine.core.resolveAppRequest(card.id)
        }
        await engine.core.resolveAppRequest(answeredLater.id)
        let opened = Self.card("opened")
        await engine.core.putAppRequest(opened)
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
