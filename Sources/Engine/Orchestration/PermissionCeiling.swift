import BelloCore
import Foundation
import OpenCodeKit

/// What a thread's (or a scheduled run's) session rules let it do, for the ceiling (FV02).
enum PermissionBreadth: Sendable, Equatable {
    /// One of BelloCode's modes (its rules begin with the mode's own).
    case mode(PermissionMode)
    /// No session rules: opencode 2.3.2 then allows every action (the thread Move Changes to New Worktree creates, a
    /// scheduled run left at "Project default", anything those threads start). As broad as Full access; BelloCode's
    /// opencode configuration sets no default rules of its own.
    case unrestricted
    /// Rules that are not a mode's (written by another client): their breadth is unknown.
    case custom

    init(rules: [PermissionRule]?) {
        guard let rules, !rules.isEmpty else {
            self = .unrestricted
            return
        }
        self = PermissionModeRules.mode(from: rules).map(PermissionBreadth.mode) ?? .custom
    }

    /// The breadth of a run or thread created with `mode` (nil: created without rules).
    init(created mode: PermissionMode?) {
        self = mode.map(PermissionBreadth.mode) ?? .unrestricted
    }

    var label: String {
        switch self {
        case .mode(let mode): mode.rawValue
        case .unrestricted: "no permission mode (everything allowed, like fullAccess)"
        case .custom: "custom permission rules"
        }
    }
}

/// The permission-mode ceiling on what an agent does to other threads and schedules (F05, F09; T3 Code's rule: a thread
/// may not drive one that runs with broader permissions). The plugin applies the same order to `thread_send` and
/// `thread_interrupt` (`Plugin/src/auto.ts`, `ceilingMode`).
enum PermissionCeiling {
    /// Narrowest first.
    static let order: [PermissionMode] = [.ask, .autoEdit, .auto, .fullAccess]

    /// `target` may do more without asking than `caller`. Ranked by what opencode allows (FV02): no rules is Full
    /// access on either side. Unknown breadth fails closed: a target with custom rules (or whose rules could not be
    /// read, nil) counts as the broadest, a caller with them as the narrowest.
    static func isBroader(_ target: PermissionBreadth?, than caller: PermissionBreadth?) -> Bool {
        targetRank(target) > callerRank(caller)
    }

    static func targetRank(_ breadth: PermissionBreadth?) -> Int {
        switch breadth {
        case .mode(let mode): rank(mode)
        case .unrestricted, .custom, nil: rank(.fullAccess)
        }
    }

    static func callerRank(_ breadth: PermissionBreadth?) -> Int {
        switch breadth {
        case .mode(let mode): rank(mode)
        case .unrestricted: rank(.fullAccess)
        case .custom, nil: rank(.ask)
        }
    }

    static func rank(_ mode: PermissionMode) -> Int { order.firstIndex(of: mode) ?? 0 }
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
