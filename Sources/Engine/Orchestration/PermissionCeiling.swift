import BelloCore
import Foundation

/// The permission-mode ceiling on what an agent does to other threads and schedules (F05, F09; T3 Code's rule: a thread
/// may not drive one that runs with broader permissions). The plugin applies the same order to `thread_send` and
/// `thread_interrupt` (`Plugin/src/auto.ts`, `permissionMode`).
enum PermissionCeiling {
    /// Narrowest first.
    static let order: [PermissionMode] = [.ask, .autoEdit, .auto, .fullAccess]

    /// `target` may do more without asking than `caller`. A thread without a mode counts as ask, as everywhere else the
    /// app compares modes (`ExtrasHub` schedule modes).
    static func isBroader(_ target: PermissionMode?, than caller: PermissionMode?) -> Bool {
        rank(target) > rank(caller)
    }

    static func rank(_ mode: PermissionMode?) -> Int { order.firstIndex(of: mode ?? .ask) ?? 0 }
}

/// How often agents may run scheduled tasks now (F09): each run starts a thread, so a bounded number per calling thread
/// in a window. Bounded itself: expired entries go first, then the oldest callers past `maxCallers`.
struct RunNowLimiter {
    var perCaller = 3
    var window: Duration = .seconds(600)
    var maxCallers = 512
    private var runs: [SessionID: [ContinuousClock.Instant]] = [:]

    /// Records a run for `caller` at `now`, or returns why it is refused (nothing recorded then).
    mutating func admit(_ caller: SessionID, now: ContinuousClock.Instant) -> String? {
        let recent = (runs[caller] ?? []).filter { now - $0 < window }
        guard recent.count < perCaller else {
            runs[caller] = recent
            return "this thread already ran \(perCaller) scheduled tasks in the last \(Int(window.components.seconds / 60)) minutes; ask the user or wait"
        }
        runs[caller] = recent + [now]
        if runs.count > maxCallers {
            runs = runs.filter { _, times in times.contains { now - $0 < window } }
            while runs.count > maxCallers, let oldest = runs.min(by: { ($0.value.last ?? now) < ($1.value.last ?? now) })?.key {
                runs[oldest] = nil
            }
        }
        return nil
    }

    var callerCount: Int { runs.count }
}
