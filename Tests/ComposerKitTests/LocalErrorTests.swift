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

    /// NV4-01: the error belongs to the draft it was raised on; switching threads (a replaced draft) clears it.
    @Test func aReplacedDraftDropsTheLocalError() {
        _ = NSApplication.shared
        var configuration = ComposerConfiguration()
        configuration.attachmentLimits.maxCount = 1
        let composer = ComposerViewController(configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = composer
        composer.controller.attach(FakeComposerHost("a"))
        _ = composer.add(attachments: [.text("a", name: "a.txt"), .text("b", name: "b.txt")])
        #expect(composer.visibleError == AttachmentList.Rejection.tooMany(limit: 1).message)
        composer.controller.attach(FakeComposerHost("b"))
        #expect(composer.visibleError == nil, "another thread's composer does not show the first thread's error")
        window.close()
    }
}

/// NEON-16: the message field's VoiceOver help names the send key the person chose.
@MainActor
@Suite struct ComposerAccessibilityHelpTests {
    @Test func helpFollowsTheSendKey() {
        _ = NSApplication.shared
        let composer = ComposerViewController(configuration: ComposerConfiguration())
        _ = composer.view
        #expect(composer.textView.accessibilityHelp()?.hasPrefix("Return sends.") == true)
        var configuration = composer.configuration
        configuration.sendKey = .commandReturn
        composer.configuration = configuration
        #expect(composer.textView.accessibilityHelp()?.hasPrefix("Command-Return sends. Return adds a line.") == true)
    }
}
