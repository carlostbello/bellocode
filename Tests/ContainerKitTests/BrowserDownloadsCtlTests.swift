import Foundation
import Testing

@testable import ContainerKit

/// A19: the browser's control script lists downloads and exports them with one eligibility rule, so the native shelf
/// never offers a file that export refuses (a leading dot was listed and then refused as a "bad name"). Runs the real
/// `Containers/browser/ctl.sh` against a scratch folder (its test seam) with the Mac's python3.
@Suite("Shared browser downloads (ctl.sh)", .timeLimit(.minutes(3)))
struct BrowserDownloadsCtlTests {
    static let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Containers/browser/ctl.sh")

    struct Run {
        var status: Int32
        var stdout: Data
    }

    static func ctl(_ arguments: [String], folder: URL) throws -> Run {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path] + arguments
        process.environment = ["BELLOCODE_DOWNLOADS": folder.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, stdout: data)
    }

    @Test func everyListedDownloadExportsAndTooLargeOnesSayWhy() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bc-downloads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [".diagram.png": "png", "report.pdf": "pdf", "it's \"quoted\".txt": "q", "half.zip.crdownload": "partial"]
        for (name, body) in files { try Data(body.utf8).write(to: folder.appending(path: name)) }
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "link.pdf"), withDestinationURL: folder.appending(path: "report.pdf"))
        try FileManager.default.createDirectory(at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        // Sparse: over the export limit without writing it.
        let big = folder.appending(path: "big.iso")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(BrowserDownload.maxExportBytes) + 1)
        try handle.close()

        let list = BrowserDownload.parseList(String(decoding: try Self.ctl(["downloads"], folder: folder).stdout, as: UTF8.self))
        #expect(Set(list.map(\.name)) == [".diagram.png", "report.pdf", "it's \"quoted\".txt", "big.iso"], "no partials, links or folders")
        for download in list {
            let export = try Self.ctl(["download", download.name], folder: folder)
            if download.isExportable {
                #expect(export.status == 0, "listed, so export accepts “\(download.name)”")
                #expect(export.stdout == Data((files[download.name] ?? "").utf8))
            } else {
                #expect(download.name == "big.iso")
                #expect(export.status != 0)
            }
        }
        #expect(list.first { $0.name == "big.iso" }?.isExportable == false, "listed with the reason it cannot be saved")
        // What is not listed is not exported either.
        for name in ["link.pdf", "half.zip.crdownload", "sub", ".", "..", "../etc/passwd", ""] {
            #expect(try Self.ctl(["download", name], folder: folder).status != 0, "\(name)")
        }
    }
}
