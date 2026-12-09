import Foundation
import Network
import Synchronization

/// What the fixture answers each request with.
enum Reply: Sendable {
    /// A whole answer: the status, header lines beyond `Content-Length`, and the body.
    case answer(status: Int, headers: [String] = [], body: Data = Data())
    /// An answer of JSON that declares `length` bytes of body, sends `body`, and stays open.
    case declared(status: Int, length: Int, body: Data = Data())
    /// An answer of JSON that declares `length` bytes of body, sends `body`, and closes.
    case cutShort(status: Int, length: Int, body: Data)
    /// An answer whose body is sent in chunks, with no length declared.
    case chunked(status: Int, chunks: [Data])
    /// An answer with the header lines `headers`, whose body is sent in chunks with no
    /// length declared, and then ends as `ending` says.
    case stream(status: Int, headers: [String], chunks: [Data], ending: Ending)
    /// No answer: the connection stays open and silent.
    case silence

    /// How a streamed body ends.
    enum Ending: Sendable {
        /// The last chunk is sent and the connection closes: the body is whole.
        case whole
        /// The connection closes with no last chunk: the body ends early.
        case cut
        /// The connection stays open and sends no more.
        case open
        /// The connection is reset with no last chunk: the transfer breaks.
        case reset
    }
}

/// The heads of the requests a fixture received, which its connections share.
private final class Heads: Sendable {
    private let held = Mutex<(heads: [String], bodies: [Data])>(([], []))

    /// Each head, in order.
    var all: [String] { held.withLock { $0.heads } }
    /// The body of each request, in order: empty for a request that declared none.
    var bodies: [Data] { held.withLock { $0.bodies } }

    /// Keeps `head` and `body` after the others.
    func append(_ head: String, _ body: Data) {
        held.withLock {
            $0.heads.append(head)
            $0.bodies.append(body)
        }
    }
}

/// An HTTP server on the loopback for the tests of the transport. It reads the head of each
/// request, keeps it, and answers every request with one reply.
final class FixtureServer: Sendable {
    private let listener: NWListener
    private let reply: Reply
    private let received: Heads

    /// The port the fixture listens on.
    let port: UInt16

    /// The origin of the fixture, which the plain-HTTP policy admits on the loopback.
    var origin: String { "http://127.0.0.1:\(port)" }

    /// The head of each request received, in order, as text.
    var heads: [String] { received.all }
    /// The body of each request received, in order.
    var bodies: [Data] { received.bodies }

    /// Starts a fixture that answers with `reply`, and returns once it listens.
    init(_ reply: Reply) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let received = Heads()
        self.listener = listener
        self.reply = reply
        self.received = received
        let queue = DispatchQueue(label: "fixture")
        port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                Self.read(connection, held: Data(), into: received, reply: reply)
            }
            listener.start(queue: queue)
        }
    }

    /// Stops listening.
    func stop() {
        listener.cancel()
    }

    /// Reads from `connection` until the head of a request ends, keeps the head, and answers.
    private static func read(
        _ connection: NWConnection, held: Data, into received: Heads, reply: Reply
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, _ in
            var held = held
            held.append(data ?? Data())
            guard let end = held.range(of: Data("\r\n\r\n".utf8)) else {
                if done {
                    connection.cancel()
                } else {
                    read(connection, held: held, into: received, reply: reply)
                }
                return
            }
            // Each line of the head that is kept ends with a line break, the last one too.
            let head = String(decoding: held[..<end.lowerBound], as: UTF8.self) + "\r\n"
            // The body is read to the length the head declares before the answer is sent.
            let declared = head.lowercased().split(separator: "\r\n")
                .first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }
            let body = Data(held[end.upperBound...])
            if body.count < declared ?? 0, !done {
                read(connection, held: held, into: received, reply: reply)
                return
            }
            received.append(head, body)
            answer(connection, with: reply)
        }
    }

    /// Sends `reply` on `connection`.
    private static func answer(_ connection: NWConnection, with reply: Reply) {
        // With no content type, `URLSession` holds the head back until bytes of the body
        // arrive, to guess the type from them.
        let json = "Content-Type: application/json"
        var bytes = Data()
        let closes: Bool
        var resets = false
        switch reply {
        case .answer(let status, let headers, let body):
            let lines = headers + ["Content-Length: \(body.count)", "Connection: close"]
            bytes = head(status, lines) + body
            closes = true
        case .declared(let status, let length, let body):
            bytes = head(status, [json, "Content-Length: \(length)"]) + body
            closes = false
        case .cutShort(let status, let length, let body):
            let lines = [json, "Content-Length: \(length)", "Connection: close"]
            bytes = head(status, lines) + body
            closes = true
        case .chunked(let status, let chunks):
            bytes = head(status, ["Transfer-Encoding: chunked", "Connection: close"])
            for chunk in chunks {
                bytes += Data("\(String(chunk.count, radix: 16))\r\n".utf8) + chunk
                bytes += Data("\r\n".utf8)
            }
            bytes += Data("0\r\n\r\n".utf8)
            closes = true
        case .stream(let status, let headers, let chunks, let ending):
            bytes = head(status, headers + ["Transfer-Encoding: chunked"])
            for chunk in chunks {
                bytes += Data("\(String(chunk.count, radix: 16))\r\n".utf8) + chunk
                bytes += Data("\r\n".utf8)
            }
            if case .whole = ending {
                bytes += Data("0\r\n\r\n".utf8)
            }
            switch ending {
            case .whole, .cut:
                closes = true
            case .open:
                closes = false
            case .reset:
                closes = false
                resets = true
            }
        case .silence:
            return
        }
        let resetting = resets
        connection.send(
            content: bytes,
            completion: .contentProcessed { _ in
                if resetting {
                    // The bytes sent reach the client before the reset does.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                        connection.forceCancel()
                    }
                } else if closes {
                    connection.cancel()
                }
            })
    }

    /// The status line and the header lines of an answer, with the blank line that ends them.
    private static func head(_ status: Int, _ lines: [String]) -> Data {
        let all = ["HTTP/1.1 \(status) Fixture"] + lines
        return Data((all.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

/// A port of the loopback where nothing listens, so a connection to it is refused. The port of
/// a listener that has stopped does not serve: the system can give it to the listener of
/// another test at once. No listener of a test is given a port this low.
let closedPort: UInt16 = 1
