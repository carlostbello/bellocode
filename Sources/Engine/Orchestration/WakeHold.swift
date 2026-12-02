import BelloCore
import Foundation

/// Why one of the app's own wakes (a merge-request event, a scheduled message, a push, secret, service or Chrome result)
/// must not start a run in a thread now (F04). A wake into a held thread is still posted, without `resume`: the text
/// waits in the transcript and the model reads it when the person resumes the thread or sends a message. Nothing the app
/// does on its own releases opencode's parked queue.
public enum WakeHold: Sendable, Equatable {
    /// Another thread's agent stopped it (`thread_interrupt`): its work is held until the person resumes it.
    case interrupted(InterruptRecord)
    /// Its last run was stopped (the person's Stop, or a cascade) and nothing has run since.
    case stopped
    /// Its permission rules are not confirmed (an outdated thread whose upgrade could not be established, B4): nothing
    /// may start work there until a read shows current rules or the person chooses the mode again.
    case rulesUnconfirmed

    /// The hold `session` is under, if any.
    public static func of(_ session: Session) -> WakeHold? {
        if let record = InterruptRecord.from(metadata: session.metadata), record.held { return .interrupted(record) }
        if !session.isRunning, session.outcome == .interrupted { return .stopped }
        return nil
    }

    /// One clause for logs and refusals: "it was stopped by “Caller”".
    public var reason: String {
        switch self {
        case .interrupted(let record): "it was stopped by \(record.byTitle.map { "“\($0)”" } ?? record.by)"
        case .stopped: "it was stopped"
        case .rulesUnconfirmed: "its permission rules are not confirmed; choose the permission mode again"
        }
    }
}
