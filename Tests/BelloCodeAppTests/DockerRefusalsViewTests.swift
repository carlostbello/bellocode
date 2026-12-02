import ContainerKit
import Foundation
import Testing

@testable import BelloCodeApp

/// A23: the Environment pane's refused Docker requests are identified by the refusal's own ID, so a new refusal shown
/// above them does not hand row zero's identity (VoiceOver focus, selection) to a different request.
@MainActor
@Suite("Docker refusals view")
struct DockerRefusalsViewTests {
    static func refusal(_ id: UInt64, _ path: String) -> DockerFilterProxy.Refusal {
        DockerFilterProxy.Refusal(id: id, scope: "s", method: "POST", path: path, message: "refused", date: Date(timeIntervalSince1970: Double(id)))
    }

    @Test func aNewRefusalKeepsTheIdentityOfTheOnesBelowIt() {
        let older = [Self.refusal(1, "/containers/create"), Self.refusal(2, "/build")]
        let before = DockerRefusalsView.rows(older)
        let after = DockerRefusalsView.rows(older + [Self.refusal(3, "/volumes/create")])
        #expect(before.map(\.refusal.id) == [2, 1], "newest first")
        #expect(after.map(\.refusal.id) == [3, 2, 1])
        // Each request keeps its identity; only positions (dividers) change.
        for row in before {
            let moved = after.first { $0.refusal.id == row.refusal.id }
            #expect(moved?.refusal.path == row.refusal.path)
            #expect(moved?.position == row.position + 1)
        }
        #expect(DockerRefusalsView.rows((1...9).map { Self.refusal($0, "/p\($0)") }).map(\.refusal.id) == [9, 8, 7, 6, 5])
    }
}
