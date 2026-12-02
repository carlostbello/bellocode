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

    /// Holds the card's removal until `open()` (a slow or stalled projection writer).
    actor WriteGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var held = 0
        func wait() async {
            if opened { return }
            held += 1
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    /// Astra's exact V06/A05 probe (1.0.3 W13 re-check): two connections to one file-backed store, the first launch's
    /// projection writer delayed. Always is applied, the thread told and the card gone from memory, but its removal has
    /// not reached SQLite when a fresh service opens the same data. That service restores the card, and Deny on it
    /// revokes the project grant: the record of the answer was kept, because it is settled only once the removal is on
    /// disk.
    @Test func aFreshServiceCanDenyACardWhoseRemovalIsStillDelayed() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let card = Self.card()
        let gate = WriteGate()
        let first = try fixture.engine()
        await first.start()
        try await first.core.putAppRequest(card)
        await first.core.flush()
        await first.store.setWriteHook { [id = card.id] batch in
            if batch.resolvedRequests.contains(id) || batch.replaceAllAppRequests { await gate.wait() }
        }
        first.sharedBrowser.wake = { _, _, _ in }
        let answer = Task { try await first.extras.respond(to: card.id, .approve(always: true)) }
        #expect(await waitUntilAsync(timeout: .seconds(20)) {
            await gate.held > 0 && first.sharedBrowser.access(session: "ses_x", directory: Self.directory) == .allowed
        }, "Always is applied and the card's removal is held")
        #expect(await first.core.appRequests().isEmpty, "no in-memory card")
        #expect(try await first.store.grants(.browserMCP).contains(Self.directory), "the project grant is on disk")

        let fresh = try fixture.engine()
        await fresh.start()
        #expect(await fresh.core.appRequests().map(\.id) == [card.id], "one durable card")
        fresh.sharedBrowser.wake = { _, _, _ in }
        try await fresh.extras.respond(to: card.id, .decline)
        #expect(fresh.sharedBrowser.access(session: "ses_x", directory: Self.directory) == .needsApproval,
                "Deny in the fresh service revokes what the card granted")
        #expect(try await !fresh.store.grants(.browserMCP).contains(Self.directory), "the project grant is gone")

        await gate.open()
        try await answer.value
        await fresh.stop()
        await first.stop()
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
