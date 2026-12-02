import ContainerKit
import Foundation
import Testing

@testable import ContainerKit
@testable import Engine

/// A12: whether commands still run in a container is known only when every inspection answered. A failed inspection,
/// or more exec records than are inspected, is "unknown" (nil), which an idle stop treats as busy, never as zero.
@Suite("Container activity", .timeLimit(.minutes(3)))
struct ContainerActivityTests {
    /// Exec IDs answer by name: `done-*` finished, `busy-*` running, `gone-*` 404, `broken-*` 500. Container `c-ok`
    /// lists `execs`; `c-broken` fails to inspect; `c-gone` does not exist.
    static func daemon(execs: [String]) throws -> FakeEngineServer {
        try FakeEngineServer { request, stream in
            let segments = request.path.split(separator: "/").map(String.init)
            guard request.method == "GET", segments.count >= 3, segments.last == "json" else {
                return try await stream.respond(404, json: #"{"message":"no route"}"#)
            }
            let id = segments[segments.count - 2]
            if segments[segments.count - 3] == "containers" {
                switch id {
                case "c-ok":
                    let list = execs.map { "\"\($0)\"" }.joined(separator: ",")
                    return try await stream.respond(200, json: #"{"Id":"c-ok","Name":"/c-ok","Image":"sha256:x","State":{"Status":"running","Running":true},"Config":{"Labels":{}},"ExecIDs":[\#(list)]}"#)
                case "c-broken": return try await stream.respond(500, json: #"{"message":"daemon busy"}"#)
                default: return try await stream.respond(404, json: #"{"message":"No such container"}"#)
                }
            }
            if id.hasPrefix("gone") { return try await stream.respond(404, json: #"{"message":"No such exec instance"}"#) }
            if id.hasPrefix("broken") { return try await stream.respond(500, json: #"{"message":"daemon busy"}"#) }
            try await stream.respond(200, json: #"{"ID":"\#(id)","Running":\#(id.hasPrefix("busy")),"ExitCode":0}"#)
        }
    }

    func execs(_ ids: [String]) async throws -> Int? {
        let server = try Self.daemon(execs: ids)
        defer { server.stop() }
        return await WorkspaceManager(client: server.client)
            .runningExecs(WorkspaceStatus(phase: .running, containerID: "c-ok", execIDs: ids))
    }

    @Test func everyInspectionAnsweredGivesACount() async throws {
        #expect(try await execs([]) == 0)
        #expect(try await execs(["done-1", "gone-1"]) == 0, "a cleaned-up exec is not running")
        #expect(try await execs(["done-1", "busy-1", "busy-2"]) == 2)
    }

    @Test func aFailedInspectionIsUnknownUnlessSomethingIsKnownToRun() async throws {
        #expect(try await execs(["done-1", "broken-1"]) == nil)
        #expect(try await execs(["busy-1", "broken-1"]) == 1, "busy is known either way")
    }

    @Test func moreExecsThanAreInspectedWithNoneRunningIsUnknown() async throws {
        let many = (0...WorkspaceManager.maxInspectedExecs).map { "done-\($0)" }
        #expect(try await execs(many) == nil)
        #expect(try await execs(["busy-0"] + many) == 1)
    }

    @Test func theLiveRuntimeReportsAFailedContainerInspectionAsUnknown() async throws {
        let server = try Self.daemon(execs: ["done-1"])
        defer { server.stop() }
        let runtime = LiveWorkspaceRuntime(socketOverride: server.path)
        #expect(await runtime.runningExecs(container: "c-broken") == nil)
        #expect(await runtime.runningExecs(container: "c-gone") == 0, "a container that is gone runs nothing")
        #expect(await runtime.runningExecs(container: "c-ok") == 0)
    }
}
