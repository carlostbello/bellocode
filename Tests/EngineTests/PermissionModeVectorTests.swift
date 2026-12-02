import BelloCore
import Foundation
import OpenCodeKit
import Testing

@testable import Engine

/// R10 (1.0.3 Astra re-verification): the plugin and Swift classify a session's rules the same way. Both run the vectors
/// in `Plugin/test/permission-mode-vectors.json` (the plugin's `thread-access.test.ts`): the mode is read from all of a
/// mode's rules, and unknown rules rank narrowest as a caller and broadest as a target.
@Suite struct PermissionModeVectorTests {
    struct Vectors: Decodable {
        struct Vector: Decodable {
            var name: String
            var rules: [PermissionRule]?
            var mode: PermissionMode?
            var caller: PermissionMode
            var target: PermissionMode
        }

        var vectors: [Vector]
    }

    static let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Plugin/test/permission-mode-vectors.json")

    @Test func swiftClassifiesTheSharedVectorsAsThePluginDoes() throws {
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: Self.file)).vectors
        #expect(vectors.count >= 10)
        for vector in vectors {
            #expect(vector.rules.flatMap(PermissionModeRules.mode(from:)) == vector.mode, "\(vector.name): mode")
            let breadth = PermissionBreadth(rules: vector.rules)
            #expect(PermissionCeiling.callerRank(breadth) == PermissionCeiling.rank(vector.caller), "\(vector.name): as a caller")
            #expect(PermissionCeiling.targetRank(breadth) == PermissionCeiling.rank(vector.target), "\(vector.name): as a target")
        }
    }

    /// The vectors' mode rules are Swift's own (a change to a mode's rules updates the shared file too).
    @Test func theVectorsUseEachModesCurrentRules() throws {
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: Self.file)).vectors
        for mode in PermissionMode.allCases {
            #expect(vectors.contains { $0.rules == PermissionModeRules.rules(for: mode) && $0.mode == mode }, "\(mode)")
        }
    }
}
