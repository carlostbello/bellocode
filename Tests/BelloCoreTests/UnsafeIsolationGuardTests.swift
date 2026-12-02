import Foundation
import Testing

/// AGENTS.md rule 9 forbids `@unchecked Sendable` and the like as shortcuts (F13). This fails on any
/// `nonisolated(unsafe)` or `@unchecked Sendable` under `Sources/` that is not one of the recorded exceptions: a local
/// that carries a non-Sendable AppKit value out of `MainActor.assumeIsolated` inside an override AppKit declares
/// nonisolated and calls on the main thread, and a demo harness guarded by a lock. A stored property never qualifies.
@Suite("Unsafe isolation guard")
struct UnsafeIsolationGuardTests {
    /// `(path relative to the package root, text the line contains)`.
    static let allowlist: [(path: String, contains: String)] = [
        ("Sources/DiffKit/View/DiffContentView+Accessibility.swift", "nonisolated(unsafe) var actions: [NSAccessibilityCustomAction]?"),
        ("Sources/DiffKit/View/DiffContentView+Accessibility.swift", "nonisolated(unsafe) var elements: [Any] = []"),
        ("Sources/TranscriptDemo/StackSampler.swift", "final class StackSampler: @unchecked Sendable"),
    ]

    @Test func onlyRecordedExceptionsUseUnsafeIsolation() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let walker = try #require(FileManager.default.enumerator(at: root.appending(path: "Sources"), includingPropertiesForKeys: nil))
        var hits: [String] = []
        while let url = walker.nextObject() as? URL {
            guard url.pathExtension == "swift", let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let path = String(url.standardizedFileURL.path(percentEncoded: false).dropFirst(root.standardizedFileURL.path(percentEncoded: false).count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), code.contains("nonisolated(unsafe)") || code.contains("@unchecked Sendable") else { continue }
                if Self.allowlist.contains(where: { $0.path == path && code.contains($0.contains) }) {
                    continue
                }
                hits.append("\(path):\(number + 1): \(code)")
            }
        }
        #expect(hits.isEmpty, "unrecorded unsafe isolation:\n\(hits.joined(separator: "\n"))")
    }
}
