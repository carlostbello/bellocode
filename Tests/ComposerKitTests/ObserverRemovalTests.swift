import AppKit
import Testing

@testable import ComposerKit

/// NEON-03: the composer removes each notification token from the centre it was added to (NSWorkspace's centre for
/// accessibility display options), so a thread switch leaks none.
@MainActor
@Suite struct ComposerObserverRemovalTests {
    final class WeakObject {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }

    @Test func releasingTheComposerRemovesEveryObserver() {
        _ = NSApplication.shared
        var tokens: [WeakObject] = []
        weak var released: ComposerViewController?
        autoreleasepool {
            let composer = ComposerViewController(configuration: ComposerConfiguration())
            _ = composer.view
            #expect(composer.observers.contains { $0.center === NSWorkspace.shared.notificationCenter })
            tokens = composer.observers.map { WeakObject($0.token as AnyObject) }
            released = composer
        }
        #expect(released == nil, "the composer was released")
        #expect(!tokens.isEmpty)
        #expect(tokens.allSatisfy { $0.value == nil }, "no centre still holds a token")
    }
}
