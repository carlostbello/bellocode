import BelloCore
import Foundation
import OpenCodeKit
import Testing

@testable import Engine

/// W11 (V06 follow-up): a browser approval card and the record of its applied answer stay consistent with a
/// file-backed store. The record is settled only once the card's removal is on disk, so a card a relaunch restores can
/// still be denied, and a record whose card is gone is settled at launch.
@Suite("Shared browser card durability", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct SharedBrowserCardDurabilityTests {
    static let directory = "/p/atlas"

    struct Fixture {
        let url: URL
        let suite: String

        init() {
            url = FileManager.default.temporaryDirectory.appending(path: "browser-cards-\(UUID().uuidString).sqlite")
            suite = "bellocode.tests.browser-cards.\(UUID().uuidString)"
        }

        /// One launch: the same database file and defaults suite every time.
        @MainActor func engine() throws -> Engine {
            let engine = try makeOfflineEngine(store: .file(url)) { configuration in
                configuration.sharedBrowserDefaultsSuite = suite
                configuration.writeRetryBackoff = BackoffPolicy(initial: .milliseconds(5), maximum: .milliseconds(20))
            }
            engine.sharedBrowser.forceAvailableForSnapshots = true
            return engine
        }

        func cleanup() {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
    }

    /// The card exactly as `requestAccess` raises it.
    static func card(_ session: String = "ses_a") -> AppRequest {
        AppRequest(
            id: AppRequest.makeID("chr"), sessionID: SessionID(session),
            kind: .approval(AppApproval(action: .browserMCP, title: "Let agents use the shared Chrome", detail: "", scope: directory,
                                        subjectID: AppRequest.makeID("chrome"), allowsAlways: true,
                                        digest: SHA256Hex.of("browserMCP\n" + directory))),
            received: .now)
    }

    static func subject(_ request: AppRequest) -> String {
        if case .approval(let approval) = request.kind { return approval.subjectID }
        return ""
    }

    /// Astra's probe: Always is applied and the thread told, but the card's removal never reaches SQLite. After a
    /// relaunch the card is back, and Deny on it must revoke the project access it granted.
    @Test func aRestoredCardWhoseRemovalWasNotWrittenCanStillBeDenied() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let card = Self.card()
        do {
            let engine = try fixture.engine()
            await engine.start()
            try await engine.core.putAppRequest(card)
            await engine.core.flush()
            // Every write that would remove the card fails, through to the end of this launch.
            await engine.store.setWriteHook { [id = card.id] batch in
                if batch.resolvedRequests.contains(id) || batch.replaceAllAppRequests { throw CancellationError() }
            }
            engine.sharedBrowser.wake = { _, _, _ in }
            try await engine.extras.respond(to: card.id, .approve(always: true))
            #expect(engine.sharedBrowser.access(session: "ses_x", directory: Self.directory) == .allowed)
            #expect(await engine.core.appRequests().isEmpty, "the card is gone from the screen")
            #expect(engine.sharedBrowser.cardLedger.cards.keys.contains(Self.subject(card)),
                    "its removal is not on disk, so its record must stay")
            await engine.stop()
        }

        let relaunched = try fixture.engine()
        await relaunched.start()
        #expect(await relaunched.core.appRequests().map(\.id) == [card.id], "SQLite restored the card")
        #expect(relaunched.sharedBrowser.access(session: "ses_x", directory: Self.directory) == .allowed)
        relaunched.sharedBrowser.wake = { _, _, _ in }
        try await relaunched.extras.respond(to: card.id, .decline)
        #expect(relaunched.sharedBrowser.access(session: "ses_x", directory: Self.directory) == .needsApproval,
                "Deny on the restored card revokes the access it granted")
        #expect(try await !relaunched.store.grants(.browserMCP).contains(Self.directory))
        #expect(relaunched.sharedBrowser.cardLedger == CardGrantLedger(), "the card is removed on disk now, so its record is settled")
        await relaunched.stop()
    }

    /// The other side: a card's removal is written late (after its sweep). The next launch finds the record without its
    /// card and settles it, so its Allow Once does not come back for a card that no longer exists.
    @Test func aRecordWhoseCardIsGoneIsSettledAtLaunch() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let card = Self.card()
        do {
            let engine = try fixture.engine()
            await engine.start()
            try await engine.core.putAppRequest(card)
            await engine.core.flush()
            await engine.store.setWriteHook { [id = card.id] batch in
                if batch.resolvedRequests.contains(id) || batch.replaceAllAppRequests { throw CancellationError() }
            }
            engine.sharedBrowser.wake = { _, _, _ in }
            try await engine.extras.respond(to: card.id, .approve(always: false))
            #expect(engine.sharedBrowser.cardLedger.cards.keys.contains(Self.subject(card)))
            // The disk recovers; the removal is written with no sweep after it.
            await engine.store.setWriteHook(nil)
            await engine.core.flush()
            #expect(try await engine.store.pendingRequests().isEmpty)
            await engine.stop()
        }

        let relaunched = try fixture.engine()
        await relaunched.start()
        #expect(await relaunched.core.appRequests().isEmpty)
        #expect(relaunched.sharedBrowser.cardLedger == CardGrantLedger(), "the record of a card that is gone is settled")
        #expect(relaunched.sharedBrowser.access(session: "ses_a", directory: Self.directory) == .needsApproval,
                "an Allow Once is not reinstalled for a card that no longer exists")
        await relaunched.stop()
    }
}
