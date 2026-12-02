import AppKit
import BelloCore
import ComposerKit
import Engine
import Foundation
import MockOpenCode
import OpenCodeKit
import Testing

@testable import BelloCodeApp

/// A13 (1.0.3): a clone that failed before the person pressed Send must not let the draft's first send create a
/// thread in the clone's empty folder. The send refuses and the draft stays for Retry.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct CloneFirstSendTests {
    @Test func aSendAfterACloneFailedRefusesAndCreatesNoThread() async throws {
        _ = NSApplication.shared
        let server = MockOpenCodeServer(scenario: .empty(), options: .testing)
        let endpoint = try await server.start()
        let connection = ServerConnection(baseURL: endpoint.url, credentials: ServerCredentials(password: endpoint.password ?? ""))
        let engine = try Engine(configuration: EngineConfiguration(server: .fixed(connection), store: .inMemory))
        await engine.start()
        let base = FileManager.default.temporaryDirectory.appending(path: "bellocode-clone-send-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(await waitUntil(timeout: .seconds(20)) { engine.root.connection == .live })

        let destination = base.appending(path: "clones/project").path
        let job = try engine.gitProjects.clone(url: base.appending(path: "no-such-origin").path, into: destination)
        await job.waitUntilDone()
        guard case .failed = job.state else {
            Issue.record("expected the clone to fail, got \(job.state)")
            return
        }
        let context = ThreadSurfaceContext(engine: engine, directory: destination, projectName: "project", thread: nil)
        // Records every thread the send creates (the old path created one in the empty folder, then sent to it).
        var created: [SessionID] = []
        context.openThread = { id in
            created.append(id)
            return engine.openThread(id)
        }
        let files = AttachmentFileStore(directory: base.appending(path: "attachments", directoryHint: .isDirectory))
        let host = DraftComposerHost(context: context, source: DraftAgentSource(directory: destination, engine: engine), fileStore: files)
        let outcome = await host.send(ComposerSubmission(text: "Explain the README", tokens: [], attachments: [], delivery: .now))
        guard case .failed(let message) = outcome else {
            Issue.record("the send went ahead: \(outcome)")
            for id in created { engine.openThread(id).close() }
            await engine.stop()
            await server.stop()
            return
        }
        #expect(created.isEmpty, "no thread was created in the clone's folder")
        for id in created { engine.openThread(id).close() }
        #expect(message.contains("clone failed"), "\(message)")
        await engine.stop()
        await server.stop()
    }
}
