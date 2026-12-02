import AppKit
import Testing

@testable import ComposerKit

/// NEON-11: an error the composer found itself (a refused attachment, a prompt over the limit) stays through control
/// refreshes until the person edits, attaches or dismisses it.
@MainActor
@Suite struct ComposerLocalErrorTests {
    @Test func aRefusedAttachmentErrorSurvivesRefreshesUntilTheNextEdit() {
        _ = NSApplication.shared
        var configuration = ComposerConfiguration()
        configuration.attachmentLimits.maxCount = 1
        let composer = ComposerViewController(configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = composer
        let rejected = composer.add(attachments: [.text("a", name: "a.txt"), .text("b", name: "b.txt")])
        #expect(rejected == [.tooMany(limit: 1)])
        let message = AttachmentList.Rejection.tooMany(limit: 1).message
        #expect(composer.visibleError == message)
        // Any state change refreshes the controls (a modifier key, a status update): the error stays.
        composer.controller.onStateChange()
        #expect(composer.visibleError == message, "a refresh does not erase the error")
        // Typing clears it.
        composer.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        composer.controller.onStateChange()
        #expect(composer.visibleError == nil)
        window.close()
    }
}
