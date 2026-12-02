import BelloCore
import Observation

/// Steer Now requests sent for queued follow-ups and not yet answered by the server, per thread (V12). Owned by the
/// engine, not by a thread model: closing a thread's last model lease, or the window cache evicting it, neither loses
/// the state nor lets a reopened model show "Steering" before the server acknowledges (UX rule 5). Bounded: an entry
/// lives only while its request runs.
@MainActor
@Observable
final class SteerRequests {
    private var bySession: [SessionID: Set<MessageID>] = [:]

    func ids(_ session: SessionID) -> Set<MessageID> { bySession[session] ?? [] }

    func contains(_ id: MessageID, in session: SessionID) -> Bool { bySession[session]?.contains(id) == true }

    /// Whether `id` was newly added (false: a request for it is already running).
    @discardableResult
    func insert(_ id: MessageID, in session: SessionID) -> Bool {
        bySession[session, default: []].insert(id).inserted
    }

    func remove(_ id: MessageID, in session: SessionID) {
        bySession[session]?.remove(id)
        if bySession[session]?.isEmpty == true { bySession[session] = nil }
    }

    /// Requests still running, for tests.
    var count: Int { bySession.values.reduce(0) { $0 + $1.count } }
}
