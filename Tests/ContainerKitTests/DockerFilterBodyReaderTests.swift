import Darwin
import Foundation
import Testing

@testable import ContainerKit

/// NEON-07: the filtered Docker endpoint reads request bodies from a container, so every part of a chunked body
/// (sizes, data and the trailer section) is bounded; oversize input is refused, never buffered without limit.
@Suite("Docker filter body reader", .timeLimit(.minutes(3)))
struct DockerFilterBodyReaderTests {
    /// A connected socket pair: the reader's end and the sender's end.
    func pair() throws -> (FileStream, FileStream) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw SocketError.system(operation: "socketpair", errno: errno) }
        var on: Int32 = 1
        for fd in fds { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) }
        return (FileStream(fd: fds[0], owned: true, isSocket: true), FileStream(fd: fds[1], owned: true, isSocket: true))
    }

    let chunkedHead = DockerFilterProxy.RequestHead(method: "POST", target: "/x", headers: [("Transfer-Encoding", "chunked")])

    @Test func aTrailerSectionThatNeverEndsIsRefusedWithinItsBound() async throws {
        let (readEnd, sendEnd) = try pair()
        // The last chunk, then far more trailer bytes than the bound, with no CRLF; the sender then ends its side.
        let sender = Task {
            try? await sendEnd.write(Data("0\r\n".utf8) + Data(repeating: UInt8(ascii: "A"), count: 1 << 20))
            sendEnd.shutdownWrite()
        }
        defer {
            readEnd.cancel()
            sendEnd.cancel()
            sender.cancel()
        }
        var reader = try DockerFilterProxy.BodyReader(peer: readEnd, buffered: Data(), head: chunkedHead, limit: DockerFilterProxy.maxJSONBody)
        await #expect(throws: HTTPParseError.malformedChunk) { _ = try await reader.readAll() }
        // Refused while the buffer was still small: at most the bound plus one read.
        #expect(reader.buffered.count <= DockerFilterProxy.BodyReader.maxTrailerBytes + 64 * 1024)
    }

    @Test func trailerFieldsAreConsumedUpToTheEmptyLine() async throws {
        let (readEnd, sendEnd) = try pair()
        defer {
            readEnd.cancel()
            sendEnd.cancel()
        }
        let wire = Data("5\r\nhello\r\n0\r\nX-One: a\r\nX-Two: b\r\n\r\nNEXT".utf8)
        var reader = try DockerFilterProxy.BodyReader(peer: readEnd, buffered: wire, head: chunkedHead, limit: DockerFilterProxy.maxJSONBody)
        let body = try await reader.readAll()
        #expect(body == Data("hello".utf8))
        #expect(reader.buffered == Data("NEXT".utf8), "the whole trailer section is consumed, and nothing after it")
    }

    @Test func manyShortTrailerLinesAreBoundedToo() async throws {
        let (readEnd, sendEnd) = try pair()
        defer {
            readEnd.cancel()
            sendEnd.cancel()
        }
        let lines = String(repeating: "X: y\r\n", count: 4096)
        let wire = Data("0\r\n\(lines)\r\n".utf8)
        var reader = try DockerFilterProxy.BodyReader(peer: readEnd, buffered: wire, head: chunkedHead, limit: DockerFilterProxy.maxJSONBody)
        await #expect(throws: HTTPParseError.malformedChunk) { _ = try await reader.readAll() }
    }

    @Test func anEmptyTrailerSectionEndsTheBody() async throws {
        let (readEnd, sendEnd) = try pair()
        defer {
            readEnd.cancel()
            sendEnd.cancel()
        }
        var reader = try DockerFilterProxy.BodyReader(peer: readEnd, buffered: Data("2\r\n{}\r\n0\r\n\r\n".utf8), head: chunkedHead, limit: 64)
        #expect(try await reader.readAll() == Data("{}".utf8))
        #expect(reader.buffered.isEmpty)
    }
}
