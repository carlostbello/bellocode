import BelloCore
import Foundation
import OpenCodeKit
import Synchronization
import Testing

@testable import Engine

/// The person's approvals for the shared Chrome at the service level: Allow Once advertises the tools (R19), a card
/// restored after relaunch is still answered (R20), and a revocation survives a failed write (R21).
@Suite("Shared browser approvals", .timeLimit(.minutes(3)))
@MainActor
struct SharedBrowserApprovalTests {
    static let directory = "/p/atlas"

    struct Fixture {
        let store: ProjectionStore
        let defaults: UserDefaults
        let suite: String

        static func make(subscriberLimit: Int = 4096) throws -> Fixture {
            let suite = "bellocode.tests.browser.\(UUID().uuidString)"
            return Fixture(store: try ProjectionStore(location: .inMemory, changes: ChangeBus(subscriberLimit: subscriberLimit)),
                           defaults: UserDefaults(suiteName: suite)!, suite: suite)
        }

        /// A fresh service on the same store and defaults: what a relaunch sees.
        @MainActor func service() async -> SharedBrowserService {
            let service = SharedBrowserService(store: store, configuration: nil, defaults: defaults)
            service.forceAvailableForSnapshots = true
            await service.start()
            return service
        }

        func cleanup() { defaults.removePersistentDomain(forName: suite) }
    }

    /// The card exactly as `requestAccess` makes it (durable: only this survives a relaunch).
    static func card(_ directory: String = directory) -> AppApproval {
        AppApproval(action: .browserMCP, title: "Let agents use the shared Chrome", detail: "", scope: directory,
                    subjectID: AppRequest.makeID("chrome"), allowsAlways: true, digest: SHA256Hex.of("browserMCP\n" + directory))
    }

    static let navigate = ClientMCPTool(name: "navigate", description: "Go", inputSchema: .object(["type": .string("object")]))

    @Test func allowOnceAdvertisesTheToolsAndStillChecksTheExactThread() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        try #require(service.settings.enabled, "a fresh defaults suite has the shared Chrome on")
        let broker = SharedBrowserBroker(host: ServiceHost(service: service), cachedTools: [Self.navigate])
        #expect(await broker.tools(directory: Self.directory).map(\.name) == [SharedBrowserBroker.requestAccessTool])
        try await service.answerApproval(Self.card(), session: SessionID("ses_a"), approved: true, always: false)
        let tools = await broker.tools(directory: Self.directory).map(\.name)
        #expect(tools.contains("navigate"), "Allow Once must advertise the chrome_* tools in the thread's directory: \(tools)")
        #expect(tools.contains(SharedBrowserBroker.requestAccessTool), "other threads there can still ask")
        // Enforced per call on the exact session and directory.
        #expect(service.access(session: "ses_a", directory: Self.directory) == .allowed)
        #expect(service.access(session: "ses_b", directory: Self.directory) == .needsApproval)
        #expect(service.access(session: "ses_a", directory: "/p/other") == .needsApproval)
        #expect(await broker.tools(directory: "/p/other").map(\.name) == [SharedBrowserBroker.requestAccessTool])
        let refused = await broker.call(ClientMCPCall(tool: "navigate", arguments: .object([:]), sessionID: "ses_b", directory: Self.directory))
        #expect(refused.isError && refused.text.contains("approval"))
    }

    @Test func aCardAnsweredAfterRelaunchIsStillApplied() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let card = Self.card()
        _ = await fixture.service()  // the launch that raised the card
        let relaunched = await fixture.service()
        try await relaunched.answerApproval(card, session: SessionID("ses_a"), approved: true, always: true)
        #expect(relaunched.approvedProjects.contains(Self.directory))
        #expect(try await fixture.store.grants(.browserMCP).contains(Self.directory))
        // Allow Once after a relaunch: the thread from the durable request.
        let other = Self.card("/p/beta")
        try await relaunched.answerApproval(other, session: SessionID("ses_b"), approved: true, always: false)
        #expect(relaunched.approvedSessions["ses_b"] == ["/p/beta"])
    }

    @Test func anAlwaysThatCannotBeStoredKeepsTheCard() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        await fixture.store.setWriteHook { _ in throw CancellationError() }
        await #expect(throws: (any Error).self) {
            try await service.answerApproval(Self.card(), session: SessionID("ses_a"), approved: true, always: true)
        }
        #expect(!service.approvedProjects.contains(Self.directory))
        // A forged or stale card (digest for another scope) applies nothing.
        await fixture.store.setWriteHook(nil)
        var forged = Self.card()
        forged.scope = "/p/elsewhere"
        await #expect(throws: (any Error).self) {
            try await service.answerApproval(forged, session: SessionID("ses_a"), approved: true, always: true)
        }
        #expect(service.approvedProjects.isEmpty)
    }

    /// N24: the decision is recorded but the thread cannot be woken (opencode offline): the answer throws so the
    /// card stays, and answering it again once opencode is back wakes the thread.
    @Test func aFailedWakeKeepsTheCardAndCanBeAnsweredAgain() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        struct Offline: Error {}
        service.wake = { _, _, _ in throw Offline() }
        await #expect(throws: Offline.self) {
            try await service.answerApproval(Self.card(), session: SessionID("ses_a"), approved: true, always: false)
        }
        let woken = Mutex<[String]>([])
        service.wake = { session, _, _ in woken.withLock { $0.append(session.rawValue) } }
        try await service.answerApproval(Self.card(), session: SessionID("ses_a"), approved: true, always: false)
        #expect(woken.withLock { $0 } == ["ses_a"])
        #expect(service.approvedSessions["ses_a"] == [Self.directory])
    }

    /// A05: Allow Once is applied, the wake fails so the card stays, and the person then answers Deny: the session
    /// grant the first answer applied is gone, and the thread is told it was declined.
    @Test func denyAfterAFailedAllowOnceWakeRevokesTheSessionGrant() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        try #require(service.settings.enabled)
        struct Offline: Error {}
        let card = Self.card()
        service.wake = { _, _, _ in throw Offline() }
        await #expect(throws: Offline.self) {
            try await service.answerApproval(card, session: SessionID("ses_a"), approved: true, always: false)
        }
        #expect(service.access(session: "ses_a", directory: Self.directory) == .allowed, "applied before the wake")
        let told = Mutex<[String]>([])
        service.wake = { _, text, _ in told.withLock { $0.append(text) } }
        try await service.answerApproval(card, session: SessionID("ses_a"), approved: false, always: false)
        #expect(service.approvedSessions["ses_a"] == nil)
        #expect(service.access(session: "ses_a", directory: Self.directory) == .needsApproval)
        #expect(told.withLock { $0 }.first?.contains("did not allow") == true)
    }

    /// A05: Always is stored, the wake fails, BelloCode relaunches with the card still pinned, and the person answers
    /// Deny: the project grant that card stored is revoked, in memory and in the store.
    @Test func denyAfterAFailedAlwaysWakeRevokesTheProjectGrantEvenAfterRelaunch() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let card = Self.card()
        struct Offline: Error {}
        let first = await fixture.service()
        try #require(first.settings.enabled)
        first.wake = { _, _, _ in throw Offline() }
        await #expect(throws: Offline.self) {
            try await first.answerApproval(card, session: SessionID("ses_a"), approved: true, always: true)
        }
        #expect(try await fixture.store.grants(.browserMCP).contains(Self.directory))

        let relaunched = await fixture.service()
        #expect(relaunched.access(session: "ses_x", directory: Self.directory) == .allowed)
        relaunched.wake = { _, _, _ in }
        try await relaunched.answerApproval(card, session: SessionID("ses_a"), approved: false, always: false)
        #expect(!relaunched.approvedProjects.contains(Self.directory))
        #expect(relaunched.access(session: "ses_x", directory: Self.directory) == .needsApproval)
        #expect(try await !fixture.store.grants(.browserMCP).contains(Self.directory))
        #expect(relaunched.pendingRevocations.isEmpty)
    }

    /// A05: answering a retained card Allow Once after a failed Always narrows the grant to the thread.
    @Test func allowOnceAfterAFailedAlwaysWakeNarrowsTheGrant() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        try #require(service.settings.enabled)
        struct Offline: Error {}
        let card = Self.card()
        service.wake = { _, _, _ in throw Offline() }
        await #expect(throws: Offline.self) {
            try await service.answerApproval(card, session: SessionID("ses_a"), approved: true, always: true)
        }
        service.wake = { _, _, _ in }
        try await service.answerApproval(card, session: SessionID("ses_a"), approved: true, always: false)
        #expect(service.access(session: "ses_a", directory: Self.directory) == .allowed)
        #expect(service.access(session: "ses_x", directory: Self.directory) == .needsApproval)
        #expect(try await !fixture.store.grants(.browserMCP).contains(Self.directory))
    }

    /// V06: card A's Always is suspended in its store write while card B is answered Allow Once and its wake fails.
    /// A finishing must not overwrite B's record: B's later Deny removes B's thread grant, and A's grant stays.
    @Test func concurrentCardsKeepEachCardsRecord() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        try #require(service.settings.enabled)
        struct Offline: Error {}
        let cardA = Self.card(), cardB = Self.card("/p/beta")
        service.wake = { session, _, _ in if session.rawValue == "ses_b" { throw Offline() } }
        let (entered, enteredNow) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseNow) = AsyncStream.makeStream(of: Void.self)
        await fixture.store.setWriteHook { _ in
            enteredNow.yield()
            var waiting = release.makeAsyncIterator()
            _ = await waiting.next()
        }
        let answerA = Task { try await service.answerApproval(cardA, session: SessionID("ses_a"), approved: true, always: true) }
        var enteredEvents = entered.makeAsyncIterator()
        _ = await enteredEvents.next()  // A is inside its store write
        let bDone = Mutex(false)
        let answerB = Task {
            defer { bDone.withLock { $0 = true } }
            try await service.answerApproval(cardB, session: SessionID("ses_b"), approved: true, always: false)
        }
        // B may run to its failed wake now, or wait for A's grant change to finish: both orders must keep B's record.
        for _ in 0..<10_000 where !bDone.withLock({ $0 }) { await Task.yield() }
        releaseNow.yield()
        releaseNow.finish()
        try await answerA.value
        await #expect(throws: Offline.self) { try await answerB.value }
        await fixture.store.setWriteHook(nil)
        #expect(service.access(session: "ses_b", directory: "/p/beta") == .allowed, "B's Allow Once applied before its wake")

        service.wake = { _, _, _ in }
        try await service.answerApproval(cardB, session: SessionID("ses_b"), approved: false, always: false)
        #expect(service.approvedSessions["ses_b"] == nil, "B's Deny reverses what B granted")
        #expect(service.access(session: "ses_b", directory: "/p/beta") == .needsApproval)
        #expect(service.approvedProjects.contains(Self.directory), "A's grant is untouched")
        #expect(try await fixture.store.grants(.browserMCP).contains(Self.directory))
    }

    /// V06: two pinned cards for one project both answered Always (wakes failed): a Deny on one keeps the project
    /// grant the other still holds; a Deny on the last reverses it. A grant already in force from a resolved card is
    /// not reversed by a Deny on a card that added nothing.
    @Test func aDenyReversesOnlyWhatItsCardGranted() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        try #require(service.settings.enabled)
        struct Offline: Error {}
        let cardA = Self.card(), cardB = Self.card()
        service.wake = { _, _, _ in throw Offline() }
        await #expect(throws: Offline.self) {
            try await service.answerApproval(cardA, session: SessionID("ses_a"), approved: true, always: true)
        }
        await #expect(throws: Offline.self) {
            try await service.answerApproval(cardB, session: SessionID("ses_b"), approved: true, always: true)
        }
        service.wake = { _, _, _ in }
        try await service.answerApproval(cardA, session: SessionID("ses_a"), approved: false, always: false)
        #expect(service.approvedProjects.contains(Self.directory), "card B still holds the project grant")
        #expect(service.access(session: "ses_x", directory: Self.directory) == .allowed)
        #expect(try await fixture.store.grants(.browserMCP).contains(Self.directory))
        try await service.answerApproval(cardB, session: SessionID("ses_b"), approved: false, always: false)
        #expect(!service.approvedProjects.contains(Self.directory), "no card holds it any more")
        #expect(try await !fixture.store.grants(.browserMCP).contains(Self.directory))

        // C is answered Always and removed (final); D, answered Always while that grant is in force, adds nothing.
        let cardC = Self.card(), cardD = Self.card()
        try await service.answerApproval(cardC, session: SessionID("ses_c"), approved: true, always: true)
        await service.cardResolved(cardC.subjectID)
        service.wake = { _, _, _ in throw Offline() }
        await #expect(throws: Offline.self) {
            try await service.answerApproval(cardD, session: SessionID("ses_d"), approved: true, always: true)
        }
        service.wake = { _, _, _ in }
        try await service.answerApproval(cardD, session: SessionID("ses_d"), approved: false, always: false)
        #expect(service.approvedProjects.contains(Self.directory), "the resolved card's grant stays")
        #expect(try await fixture.store.grants(.browserMCP).contains(Self.directory))
        await service.cardResolved(cardD.subjectID)
        #expect(service.cardLedger == CardGrantLedger(), "resolved cards leave no records")
    }

    /// V06: the wake succeeds but BelloCode stops before the card is removed. After relaunch the card is still pinned
    /// and its record is still there, so Deny reverses both an Allow Once and an Always.
    @Test func aCardNotYetRemovedAfterItsWakeCanStillBeReversed() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let once = Self.card("/p/beta"), always = Self.card()
        let first = await fixture.service()
        try #require(first.settings.enabled)
        first.wake = { _, _, _ in }
        try await first.answerApproval(once, session: SessionID("ses_a"), approved: true, always: false)
        try await first.answerApproval(always, session: SessionID("ses_b"), approved: true, always: true)
        // No `cardResolved`: the process ended between the wake and the card's removal.

        let relaunched = await fixture.service()
        #expect(relaunched.access(session: "ses_a", directory: "/p/beta") == .allowed, "the pinned card's Allow Once stays in force")
        #expect(relaunched.access(session: "ses_x", directory: Self.directory) == .allowed)
        relaunched.wake = { _, _, _ in }
        try await relaunched.answerApproval(once, session: SessionID("ses_a"), approved: false, always: false)
        try await relaunched.answerApproval(always, session: SessionID("ses_b"), approved: false, always: false)
        #expect(relaunched.access(session: "ses_a", directory: "/p/beta") == .needsApproval)
        #expect(relaunched.access(session: "ses_x", directory: Self.directory) == .needsApproval)
        #expect(try await !fixture.store.grants(.browserMCP).contains(Self.directory))
    }

    @Test func aRevocationThatCannotBeSavedStaysInForceAcrossRelaunch() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        try await service.answerApproval(Self.card(), session: SessionID("ses_a"), approved: true, always: true)
        try #require(service.settings.enabled, "a fresh defaults suite has the shared Chrome on")
        #expect(service.access(session: "ses_x", directory: Self.directory) == .allowed)
        await fixture.store.setWriteHook { _ in throw CancellationError() }
        let saved = await service.revokeProject(Self.directory)
        #expect(!saved, "the failure is reported")
        #expect(service.lastError != nil)
        #expect(service.pendingRevocations.contains(Self.directory))
        #expect(!service.approvedProjects.contains(Self.directory))
        #expect(service.access(session: "ses_x", directory: Self.directory) == .needsApproval)
        #expect(try await fixture.store.grants(.browserMCP).contains(Self.directory), "the stored grant is still there")
        // Relaunch with a still-failing store: the grant is not reloaded.
        let stillFailing = await fixture.service()
        #expect(!stillFailing.approvedProjects.contains(Self.directory))
        #expect(stillFailing.pendingRevocations.contains(Self.directory))
        // Relaunch once writes work again: the delete is retried and the pending record cleared.
        await fixture.store.setWriteHook(nil)
        let healed = await fixture.service()
        #expect(!healed.approvedProjects.contains(Self.directory))
        #expect(healed.pendingRevocations.isEmpty)
        #expect(try await fixture.store.grants(.browserMCP).isEmpty)
    }

    /// NF10: settings and the tools cache live in the injected defaults, never `UserDefaults.standard`.
    @Test func settingsAndToolsCacheUseTheInjectedDefaults() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        var off = SharedBrowserSettings()
        off.enabled = false
        off.idleMinutes = 37
        off.save(fixture.defaults)
        let service = await fixture.service()
        #expect(service.settings == off, "read from the injected suite")
        var changed = off
        changed.idleMinutes = 41
        await service.update(changed)
        #expect(SharedBrowserSettings.load(fixture.defaults).idleMinutes == 41, "written to the injected suite")
        SharedBrowserService.saveCachedTools([Self.navigate], to: fixture.defaults)
        #expect(SharedBrowserService.loadCachedTools(from: fixture.defaults).map(\.name) == ["navigate"])
    }

    /// NF11: archiving a thread closes the tabs it opened (not the one it shares) when the setting is on; off, nothing.
    @Test func archivingAThreadClosesItsTabs() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        let service = await fixture.service()
        let closing = Mutex<[[String]]>([])
        let (closed, closedNow) = AsyncStream.makeStream(of: Void.self)
        service.closeThreadTabs = { tabs, _, _ in
            closing.withLock { $0.append(tabs) }
            closedNow.yield()
            return tabs
        }
        var binding = BrowserBinding(sessionID: "ses_a", project: Self.directory, group: BrowserNaming.group(sessionID: "ses_a"))
        binding.remember("\(binding.group)-2")
        binding.remember("\(binding.group)-3")
        binding.selectedTab = "\(binding.group)-2"
        await service.save(binding)
        await service.share(tab: "\(binding.group)-3", from: "ses_a", to: "ses_b")
        func session(_ id: String, archived: Bool) -> Session {
            Session(id: SessionID(id), projectID: ProjectID("p"), directory: Self.directory, created: Timestamp(milliseconds: 0),
                    updated: Timestamp(milliseconds: archived ? 2 : 1), archivedAt: archived ? Timestamp(milliseconds: 2) : nil)
        }
        var batch = StoreBatch()
        batch.sessions = [session("ses_a", archived: false)]
        try await fixture.store.apply(batch)
        batch.sessions = [session("ses_a", archived: true)]
        try await fixture.store.apply(batch)
        var events = closed.makeAsyncIterator()
        _ = await events.next()  // archived: the tabs are being closed
        #expect(closing.withLock { $0 } == [[binding.mainTab, "\(binding.group)-2"]])
        // The binding is saved right after (the same main-actor step once the close returns).
        for _ in 0..<1_000 where service.bindings["ses_a"]?.tabs.count == 3 { await Task.yield() }
        #expect(service.bindings["ses_a"]?.tabs == [binding.mainTab, "\(binding.group)-3"])
        #expect(service.bindings["ses_a"]?.selectedTab == binding.mainTab)
        // Turned off: an archived thread keeps its tabs.
        var settings = service.settings
        settings.closeTabsWhenDone = false
        await service.update(settings)
        batch.sessions = [session("ses_c", archived: false)]
        try await fixture.store.apply(batch)
        await service.save(BrowserBinding(sessionID: "ses_c", project: Self.directory, group: BrowserNaming.group(sessionID: "ses_c")))
        batch.sessions = [session("ses_c", archived: true)]
        try await fixture.store.apply(batch)
        await service.threadEnded("ses_c")
        #expect(closing.withLock { $0.count } == 1)
    }

    // MARK: NF11 residuals (v1.0.1 verification)

    static func session(_ id: String, archived: Bool, updated: Double = 1) -> Session {
        Session(id: SessionID(id), projectID: ProjectID("p"), directory: directory, created: Timestamp(milliseconds: 0),
                updated: Timestamp(milliseconds: archived ? updated + 1 : updated), archivedAt: archived ? Timestamp(milliseconds: updated + 1) : nil)
    }

    /// Records closes and lets the test wait for each one.
    final class CloseRecorder: Sendable {
        let closing = Mutex<[String: [String]]>([:])
        let stream: AsyncStream<String>
        let continuation: AsyncStream<String>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream(of: String.self) }
        @MainActor func install(on service: SharedBrowserService) {
            service.closeThreadTabs = { [self] tabs, session, _ in
                closing.withLock { $0[session] = tabs }
                continuation.yield(session)
                return tabs
            }
        }
    }

    @MainActor func boundService(_ fixture: Fixture, sessions: [String]) async -> (SharedBrowserService, CloseRecorder) {
        let service = await fixture.service()
        let recorder = CloseRecorder()
        recorder.install(on: service)
        for id in sessions {
            await service.save(BrowserBinding(sessionID: id, project: Self.directory, group: BrowserNaming.group(sessionID: id)))
        }
        // The tracker is seeded from the store before it follows changes.
        for _ in 0..<20_000 where service.threadEnds.isEmpty { await Task.yield() }
        return (service, recorder)
    }

    /// NF11: threads already in the store at launch (loaded from the cache, so they emit no change until they change)
    /// close their tabs when archived or deleted afterwards.
    @Test func threadsThatExistedBeforeLaunchCloseTheirTabsWhenArchivedOrDeleted() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        var batch = StoreBatch()
        batch.sessions = [Self.session("ses_a", archived: false), Self.session("ses_b", archived: false)]
        try await fixture.store.apply(batch)
        let (service, recorder) = await boundService(fixture, sessions: ["ses_a", "ses_b"])
        #expect(!service.threadEnds.isEmpty, "seeded")
        var events = recorder.stream.makeAsyncIterator()
        batch = StoreBatch()
        batch.sessions = [Self.session("ses_a", archived: true)]
        try await fixture.store.apply(batch)
        #expect(await events.next() == "ses_a")
        batch = StoreBatch()
        batch.removedSessions = [SessionID("ses_b")]
        try await fixture.store.apply(batch)
        #expect(await events.next() == "ses_b")
        #expect(recorder.closing.withLock { $0["ses_b"] } == [BrowserNaming.mainTab(group: BrowserNaming.group(sessionID: "ses_b"))])
    }

    /// NF11: an archive lost in a change-stream overflow is found by reconciling with every thread.
    @Test func anArchiveLostInAnOverflowStillClosesTheTabs() async throws {
        let fixture = try Fixture.make(subscriberLimit: 4)
        defer { fixture.cleanup() }
        var batch = StoreBatch()
        batch.sessions = [Self.session("ses_a", archived: false)]
        try await fixture.store.apply(batch)
        let (service, recorder) = await boundService(fixture, sessions: ["ses_a"])
        var events = recorder.stream.makeAsyncIterator()
        // More distinct threads in one change than a subscriber holds: the change set is replaced by "overflowed".
        batch = StoreBatch()
        batch.sessions = [Self.session("ses_a", archived: true)]
            + (0..<(fixture.store.changes.subscriberLimit + 1)).map { Self.session("ses_fill\($0)", archived: false) }
        try await fixture.store.apply(batch)
        #expect(await events.next() == "ses_a")
        withExtendedLifetime(service) {}
    }

    /// NF11: after shutdown, a new start follows thread ends again (the follower flag is reset).
    @Test func aRestartedServiceFollowsThreadEndsAgain() async throws {
        let fixture = try Fixture.make()
        defer { fixture.cleanup() }
        var batch = StoreBatch()
        batch.sessions = [Self.session("ses_a", archived: false)]
        try await fixture.store.apply(batch)
        let (service, recorder) = await boundService(fixture, sessions: ["ses_a"])
        await service.shutdown()
        #expect(service.threadEnds.isEmpty)
        await service.start()
        for _ in 0..<20_000 where service.threadEnds.isEmpty { await Task.yield() }
        var events = recorder.stream.makeAsyncIterator()
        batch = StoreBatch()
        batch.sessions = [Self.session("ses_a", archived: true)]
        try await fixture.store.apply(batch)
        #expect(await events.next() == "ses_a")
    }
}
