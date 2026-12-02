import AppKit
import BelloCore
import DiffKit
import Foundation
import Synchronization
import Testing

@testable import BelloCodeApp
@testable import Engine

/// v1.0.1 final-check findings in the shell's git wiring: a failed rewind Undo is shown with its path (NF12), and the
/// Git Actions popover keeps one watch on the commit form however often it opens (NF19).
@Suite("Final check: shell git wiring", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct GitShellFinalCheckTests {
    /// NF12: Undo of a rewind's file restore that fails (a restored file changed since) says so, naming the path.
    @Test func aFailedRewindUndoIsShownWithThePath() async {
        let plan = RewindPlan(sessionID: SessionID(rawValue: "ses_1"), messageID: MessageID(rawValue: "msg_1"), directory: "/r/sub")
        let applied = AppliedRewind(plan: plan, written: [], root: "/r")
        var notices: [String] = []
        await MainWindowController.undoRewindFiles(applied, undo: { _ in throw WorkingCopyError.changedOnDisk("sub/f.txt") }, notice: { notices.append($0) })
        #expect(notices.count == 1)
        #expect(notices.first?.contains("Could not undo the file restore") == true)
        #expect(notices.first?.contains("sub/f.txt") == true)
        notices = []
        await MainWindowController.undoRewindFiles(applied, undo: { _ in }, notice: { notices.append($0) })
        #expect(notices.isEmpty, "a successful Undo needs no notice")
    }

    /// NV15: Thread ▸ Mark Risk Notices Reviewed is keyed by the thread's ID, so an offline or not yet hydrated thread
    /// (no loaded session) with cached notices still offers it.
    @Test func riskNoticeCommandsFollowAnUnhydratedThread() async throws {
        let engine = TestWindows.engine
        let id = SessionID(rawValue: "ses_nv15_\(UUID().uuidString.prefix(8))")
        let thread = engine.openThread(id)
        defer { thread.close() }
        #expect(thread.session == nil)
        let auto = try #require(engine.auto)
        #expect(!MainWindowController.autoCommandState(for: thread, auto: auto).noticesPending)
        auto.recordNoticesForTesting([
            RiskNoticeEvent(sessionID: id, messageID: MessageID("msg_1"), callID: "c1", tool: "read", findings: [RiskFinding(.secretRead, ".env")], stage: .completed),
        ])
        #expect(MainWindowController.autoCommandState(for: thread, auto: auto).noticesPending)
    }

    /// NF19: opening the Git Actions popover N times leaves one live watch: the commit form is shown once.
    @Test func reopeningThePopoverWatchesTheCommitFormOnce() async throws {
        let service = GitService(client: { throw CancellationError() }, store: nil)
        let repository = service.repository(for: FileManager.default.temporaryDirectory.appending(path: "bellocode-nf19-\(UUID().uuidString)").path)
        let host = GitActionHost(
            createMergeRequest: {}, openMergeRequest: {}, generate: nil, confirm: { _, _, _ in false }, notice: { _ in }, publish: {})
        let model = GitActionsModel(repository: repository, host: host)
        let watch = CommitFormWatch()
        var shown = 0
        for _ in 0..<3 { watch.watch(model) { _ in shown += 1 } }
        model.commit = GitCommitModel(repository: repository, generate: nil)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while shown == 0, clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        // Let any stale watch run too.
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(shown == 1)
        // Cancelled: a later form is not shown by this watch.
        watch.watch(model) { _ in shown += 1 }
        watch.cancel()
        model.commit = nil
        model.commit = GitCommitModel(repository: repository, generate: nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(shown == 1)
    }
}

/// NEON-15: New Project opens a non-modal panel (it never blocks the app) whose folder defaults to the first configured
/// code root; a failure shows in the panel and keeps what was typed.
@Suite("New Project", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct NewProjectPanelTests {
    @Test func theDefaultFolderIsTheFirstCodeRoot() {
        #expect(NewProjectModel.defaultParent(codeRoots: [], home: "/Users/a") == "/Users/a/BelloCode/Projects")
        #expect(NewProjectModel.defaultParent(codeRoots: ["~/Code", "/srv"], home: "/Users/a") == "/Users/a/Code")
        #expect(NewProjectModel.defaultParent(codeRoots: ["/srv/repos"], home: "/Users/a") == "/srv/repos")
    }

    /// NV4-02: a typed `~/…` folder (with stray spaces) is a valid parent, passed on expanded.
    @Test func aTypedHomeRelativeFolderIsExpanded() async {
        #expect(NewProjectModel.resolve("  ~/Code ", home: "/Users/a") == "/Users/a/Code")
        #expect(NewProjectModel.resolve("~", home: "/Users/a") == "/Users/a")
        #expect(NewProjectModel.resolve("Code", home: "/Users/a") == "Code")
        var received: String?
        let model = NewProjectModel(parent: " ~/Code") { name, parent in
            received = parent
            return parent + "/" + name
        }
        model.name = "demo"
        #expect(model.canCreate)
        _ = await model.submit()
        #expect(received == (NSHomeDirectory() as NSString).appendingPathComponent("Code"))
    }

    @Test func aFailureStaysInThePanel() async {
        var calls: [(String, String)] = []
        let model = NewProjectModel(parent: "/tmp/roots") { name, parent in
            calls.append((name, parent))
            if calls.count == 1 { throw NewProjectError(message: "A folder named demo already exists there.") }
            return parent + "/demo"
        }
        #expect(!model.canCreate, "a name is needed")
        model.name = "  demo "
        #expect(await model.submit() == nil)
        #expect(model.error == "A folder named demo already exists there.")
        #expect(model.name == "  demo ", "what was typed stays")
        #expect(await model.submit() == "/tmp/roots/demo")
        #expect(model.error == nil)
        #expect(calls.map(\.0) == ["demo", "demo"])
    }

    @Test func newProjectIsANonModalPanelInTheCodeRoot() async throws {
        let shell = try await IntegratedShellTests.Shell.start()
        defer { Task { await shell.stop() } }
        let controller = shell.controller
        shell.engine.codeRoots = CodeRoots(["/tmp/bellocode-roots-test"])
        controller.presentNewProject()
        // runModal would not return here until the alert closed.
        #expect(NSApp.modalWindow == nil)
        #expect(controller.gitUI.panel?.title == "New Project")
        #expect(controller.gitUI.newProject?.parent == "/tmp/bellocode-roots-test")
        controller.closeGitPanel()
    }
}
