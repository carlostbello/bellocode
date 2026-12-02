import Foundation
import Testing

/// A20 (1.0.3): two cold checkouts fetching opencode at the same time share the download cache. Each must download
/// into a file of its own, so one never reads, truncates or removes the other's half-written archive. The test runs
/// the real `Scripts/fetch-opencode.sh` in two scratch roots against a stub `curl` that holds the first download
/// halfway until the second has finished.
@Suite(.timeLimit(.minutes(3)))
struct FetchScriptCacheTests {
    static let repositoryRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func concurrentColdFetchesBothSucceed() async throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appending(path: "bellocode-fetch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }

        // A fake release archive with a top-level `opencode`.
        let stage = base.appending(path: "stage", directoryHint: .isDirectory)
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        let binary = stage.appending(path: "opencode")
        try Data("#!/bin/sh\necho opencode 9.9.9\n".utf8).write(to: binary)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let zip = base.appending(path: "release.zip")
        try await Self.run("/usr/bin/ditto", ["-c", "-k", stage.path, zip.path])
        let zipSHA = try await Self.sha256(zip.path)
        let binarySHA = try await Self.sha256(binary.path)

        // Two checkouts, each with the script and its pins.
        var roots: [URL] = []
        for name in ["a", "b"] {
            let scripts = base.appending(path: "\(name)/Scripts", directoryHint: .isDirectory)
            try manager.createDirectory(at: scripts, withIntermediateDirectories: true)
            try manager.copyItem(at: Self.repositoryRoot.appending(path: "Scripts/fetch-opencode.sh"), to: scripts.appending(path: "fetch-opencode.sh"))
            try Data("9.9.9\n".utf8).write(to: scripts.appending(path: "opencode-version"))
            let checksums = ["darwin-arm64", "darwin-x64-baseline"].map { "9.9.9 \($0) \(zipSHA) \(binarySHA)" }.joined(separator: "\n") + "\n"
            try Data(checksums.utf8).write(to: scripts.appending(path: "opencode-checksums"))
            let ripgrep = ["aarch64-apple-darwin", "x86_64-apple-darwin"].map { "15.1.0 \($0) 0 0" }.joined(separator: "\n") + "\n"
            try Data(ripgrep.utf8).write(to: scripts.appending(path: "ripgrep-checksums"))
            roots.append(base.appending(path: name, directoryHint: .isDirectory))
        }

        // The stub curl: the first opencode download writes half, signals, waits for "go", then finishes through the
        // same open file (as curl does); later downloads write at once. Ripgrep downloads fail (no network needed).
        let gates = base.appending(path: "gates", directoryHint: .isDirectory)
        try manager.createDirectory(at: gates, withIntermediateDirectories: true)
        let bin = base.appending(path: "bin", directoryHint: .isDirectory)
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        let size = try #require(try manager.attributesOfItem(atPath: zip.path)[.size] as? Int)
        let curl = """
            #!/bin/bash
            out=""; url=""
            while [[ $# -gt 0 ]]; do
              case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac
            done
            [[ "$url" == *ripgrep* ]] && exit 22
            if mkdir "\(gates.path)/first" 2>/dev/null; then
              exec 3>"$out"
              head -c \(size / 2) "\(zip.path)" >&3
              touch "\(gates.path)/half"
              for _ in $(seq 1 1200); do [[ -e "\(gates.path)/go" ]] && break; sleep 0.05; done
              tail -c +\(size / 2 + 1) "\(zip.path)" >&3
              exec 3>&-
            else
              cat "\(zip.path)" > "$out"
            fi
            """
        try Data(curl.utf8).write(to: bin.appending(path: "curl"))
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: "curl").path)

        let cache = base.appending(path: "cache", directoryHint: .isDirectory)
        let environment = [
            "PATH": "\(bin.path):/usr/bin:/bin", "HOME": base.path, "BELLOCODE_DOWNLOAD_CACHE": cache.path, "TMPDIR": base.path + "/",
        ]
        let firstScript = roots[0].path + "/Scripts/fetch-opencode.sh"
        let first = Task { [firstScript, environment] in
            try await Self.run("/bin/bash", [firstScript], environment: environment, allowFailure: true)
        }
        // Gate: the first download is half written.
        let deadline = ContinuousClock.now + .seconds(60)
        while !manager.fileExists(atPath: gates.appending(path: "half").path) {
            try #require(ContinuousClock.now < deadline, "the first download never started")
            try await Task.sleep(for: .milliseconds(20))
        }
        let second = try await Self.run("/bin/bash", [roots[1].path + "/Scripts/fetch-opencode.sh"], environment: environment, allowFailure: true)
        try Data().write(to: gates.appending(path: "go"))
        let firstResult = try await first.value

        #expect(second.status == 0, "second checkout: \(second.output)")
        #expect(firstResult.status == 0, "first checkout: \(firstResult.output)")
        for root in roots {
            let installed = root.appending(path: "Vendor/opencode/9.9.9/opencode").path
            #expect(try await Self.sha256(installed) == binarySHA)
        }
        #expect(try await Self.sha256(cache.appending(path: "opencode-9.9.9-\(Self.platform).zip").path) == zipSHA)
    }

    /// W6: a run killed midway leaves its download file, its work folder and its install partial behind. The next run
    /// removes exactly those (names this script makes, carrying a process ID that no longer runs), and nothing else: not
    /// a running fetch's files, not names it does not make, not a folder where it makes files, not a symbolic link.
    @Test func leftoversOfKilledRunsAreRemovedAndNothingElse() async throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appending(path: "bellocode-fetch-stale-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: base) }
        // A verified archive already in the cache: no download is needed.
        let stage = base.appending(path: "stage", directoryHint: .isDirectory)
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        let binary = stage.appending(path: "opencode")
        try Data("#!/bin/sh\necho opencode 9.9.9\n".utf8).write(to: binary)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let cache = base.appending(path: "cache", directoryHint: .isDirectory)
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        let zip = cache.appending(path: "opencode-9.9.9-\(Self.platform).zip")
        try await Self.run("/usr/bin/ditto", ["-c", "-k", stage.path, zip.path])
        let zipSHA = try await Self.sha256(zip.path)
        let binarySHA = try await Self.sha256(binary.path)
        let root = base.appending(path: "checkout", directoryHint: .isDirectory)
        let scripts = root.appending(path: "Scripts", directoryHint: .isDirectory)
        try manager.createDirectory(at: scripts, withIntermediateDirectories: true)
        try manager.copyItem(at: Self.repositoryRoot.appending(path: "Scripts/fetch-opencode.sh"), to: scripts.appending(path: "fetch-opencode.sh"))
        try Data("9.9.9\n".utf8).write(to: scripts.appending(path: "opencode-version"))
        let checksums = ["darwin-arm64", "darwin-x64-baseline"].map { "9.9.9 \($0) \(zipSHA) \(binarySHA)" }.joined(separator: "\n") + "\n"
        try Data(checksums.utf8).write(to: scripts.appending(path: "opencode-checksums"))
        let ripgrep = ["aarch64-apple-darwin", "x86_64-apple-darwin"].map { "15.1.0 \($0) 0 0" }.joined(separator: "\n") + "\n"
        try Data(ripgrep.utf8).write(to: scripts.appending(path: "ripgrep-checksums"))
        let bin = base.appending(path: "bin", directoryHint: .isDirectory)
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/bash\nexit 22\n".utf8).write(to: bin.appending(path: "curl"))
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: "curl").path)

        // A process that has exited (its ID no longer runs) and one that runs (this test).
        let ended = Process()
        ended.executableURL = URL(filePath: "/usr/bin/true")
        ended.standardInput = FileHandle.nullDevice
        try ended.run()
        ended.waitUntilExit()
        let dead = ended.processIdentifier
        let live = ProcessInfo.processInfo.processIdentifier
        let tmp = base.appending(path: "tmp", directoryHint: .isDirectory)
        let dest = root.appending(path: "Vendor/opencode/9.9.9", directoryHint: .isDirectory)
        for directory in [tmp, dest] { try manager.createDirectory(at: directory, withIntermediateDirectories: true) }
        func file(_ folder: URL, _ name: String) throws -> String {
            let url = folder.appending(path: name)
            try Data("x".utf8).write(to: url)
            return url.path
        }
        func folder(_ parent: URL, _ name: String) throws -> String {
            let url = parent.appending(path: name, directoryHint: .isDirectory)
            try manager.createDirectory(at: url.appending(path: "extract", directoryHint: .isDirectory), withIntermediateDirectories: true)
            return url.path
        }
        let removed = [
            try file(cache, ".opencode-9.9.9-\(Self.platform).\(dead).Ab12Cd"),
            try file(cache, ".ripgrep-15.1.0-aarch64-apple-darwin.\(dead).Zz9Yy8"),
            try folder(tmp, "bellocode-fetch.\(dead).Ab12Cd"),
            try file(dest, "opencode.partial.\(dead)"),
        ]
        let target = try folder(base, "target")
        try manager.createSymbolicLink(atPath: tmp.appending(path: "bellocode-fetch.\(dead).Sy1Mln").path, withDestinationPath: target)
        let kept = [
            try file(cache, ".opencode-9.9.9-\(Self.platform).\(live).Ab12Cd"),
            try file(cache, ".opencode-9.9.9-\(Self.platform).Ab12Cd"),
            try file(cache, ".opencode-notes"),
            try file(cache, ".opencode-9.9.9-\(Self.platform).\(dead).Ab12Cd.keep"),
            try folder(cache, ".opencode-9.9.9-folder.\(dead).Qq1Ww2"),
            try folder(tmp, "bellocode-fetch.\(live).Ab12Cd"),
            try folder(tmp, "bellocode-fetch-other"),
            try file(tmp, "bellocode-fetch.\(dead).Ab12Cd.txt"),
            try file(dest, "opencode.partial"),
            tmp.appending(path: "bellocode-fetch.\(dead).Sy1Mln").path, target,
        ]

        let environment = ["PATH": "\(bin.path):/usr/bin:/bin", "HOME": base.path, "BELLOCODE_DOWNLOAD_CACHE": cache.path, "TMPDIR": tmp.path + "/"]
        let result = try await Self.run("/bin/bash", [scripts.path + "/fetch-opencode.sh"], environment: environment, allowFailure: true)
        #expect(result.status == 0, "\(result.output)")
        #expect(try await Self.sha256(dest.appending(path: "opencode").path) == binarySHA)
        for path in removed { #expect(!manager.fileExists(atPath: path), "left behind: \(path)") }
        for path in kept {
            let exists = (try? manager.attributesOfItem(atPath: path)) != nil
            #expect(exists, "removed: \(path)")
        }
        let work = try manager.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix("bellocode-fetch.") }.sorted()
        #expect(work == ["bellocode-fetch.\(dead).Ab12Cd.txt", "bellocode-fetch.\(dead).Sy1Mln", "bellocode-fetch.\(live).Ab12Cd"].sorted(),
                "this run's own work folder is gone too")
    }

    static var platform: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return machine == "arm64" ? "darwin-arm64" : "darwin-x64-baseline"
    }

    static func sha256(_ path: String) async throws -> String {
        let result = try await run("/usr/bin/shasum", ["-a", "256", path])
        return String(result.output.split(separator: " ").first ?? "")
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil, allowFailure: Bool = false) async throws
        -> (status: Int32, output: String)
    {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = FileManager.default.temporaryDirectory.appending(path: "bellocode-fetch-out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        try handle.close()
        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        if status != 0, !allowFailure { throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "\(executable) failed: \(text)"]) }
        return (status, text)
    }
}
