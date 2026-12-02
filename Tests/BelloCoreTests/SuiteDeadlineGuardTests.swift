import Foundation
import Testing

/// AGENTS.md: a suite that touches sockets, pipes, processes or web views carries `.timeLimit(...)`, so a blocked call
/// fails that suite instead of holding the whole test job (A21). Fails when a test file that declares tests opens one
/// of those (outside comments) and no `.timeLimit(` appears in it. Helpers without tests (fake servers) are used by
/// suites that carry the limit themselves.
@Suite("Suite deadline guard")
struct SuiteDeadlineGuardTests {
    /// Opening a socket, pipe, child process or web view.
    static let primitives = ["pipe(&", "socketpair(", "Pipe()", "Process()", "socket(AF_", "WKWebView("]

    static var testsRoot: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Paths (relative to `Tests/`) of test files that open a primitive without a time limit.
    static func offenders() throws -> [String] {
        var root = testsRoot.standardizedFileURL.path(percentEncoded: false)
        if !root.hasSuffix("/") { root += "/" }
        let me = URL(filePath: #filePath).standardizedFileURL.path(percentEncoded: false)
        let walker = FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil)
        var found: [String] = []
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let path = url.standardizedFileURL.path(percentEncoded: false)
            guard path != me else { continue }
            let code = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            let declaresTests = code.contains { $0.contains("@Suite") || $0.contains("@Test") }
            // String literals do not open anything (another guard names `Process()` in one).
            let opens = code.map { $0.replacing(#/"[^"]*"/#, with: "") }.contains { line in primitives.contains { line.contains($0) } }
            let limited = code.contains { $0.contains(".timeLimit(") }
            if declaresTests, opens, !limited { found.append(String(path.dropFirst(root.count))) }
        }
        return found.sorted()
    }

    @Test func everySuiteOpeningAPipeSocketProcessOrWebViewHasATimeLimit() throws {
        let offenders = try Self.offenders()
        #expect(offenders.isEmpty, "add .timeLimit(.minutes(3)) to the suite (10 for real-binary suites): \(offenders)")
    }
}
