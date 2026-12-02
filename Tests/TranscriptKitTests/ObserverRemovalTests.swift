import AppKit
import Testing

@testable import TranscriptKit

/// Holds an object weakly (to check that nothing else keeps it).
final class WeakObject {
    weak var value: AnyObject?
    init(_ value: AnyObject) { self.value = value }
}

/// NEON-03: every notification token goes back to the centre it came from. NSWorkspace's centre is not
/// `NotificationCenter.default`, and removing its token from the default centre left it registered (a leak per
/// thread switch).
@MainActor
@Suite struct ObserverRemovalTests {
    @Test func closeRemovesEachObserverFromItsOwnCentre() {
        _ = NSApplication.shared
        var tokens: [WeakObject] = []
        autoreleasepool {
            let controller = TranscriptController()
            #expect(controller.observers.contains { $0.center === NSWorkspace.shared.notificationCenter })
            tokens = controller.observers.map { WeakObject($0.token as AnyObject) }
            controller.close()
            #expect(controller.observers.isEmpty)
        }
        #expect(!tokens.isEmpty)
        #expect(tokens.allSatisfy { $0.value == nil }, "no centre still holds a token after close")
    }
}
