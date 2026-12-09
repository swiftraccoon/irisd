import Foundation
import Network
import Synchronization

/// What a live fixture does with a session once its handshake is done.
enum LiveStep: Sendable {
    /// Sends a binary message of `count` zero bytes.
    case binary(Int)
    /// Sends a text message.
    case text(String)
    /// Closes with `code`.
    case close(UInt16)
    /// Drops the connection.
    case drop
    /// Waits for `duration` before the next step.
    case wait(Duration)
}

/// What the sessions of a live fixture share: the handshakes it saw and the sessions that the
/// peer ended.
private final class Kept: Sendable {
    let authorizations = Mutex<[String]>([])
    let ended = Mutex(0)
}

/// A WebSocket server on the loopback for the tests of the live socket. It accepts each
/// handshake, keeps the value of its `Authorization` header, and plays its steps in order.
final class LiveFixture: Sendable {
    private let listener: NWListener
    private let kept: Kept

    /// The port the fixture listens on.
    let port: UInt16

    /// The URL of a live feed at the fixture.
    var url: String { "ws://127.0.0.1:\(port)/api/streams/cam1/sub/live" }

    /// The value of `Authorization` in each handshake, in order.
    var authorizations: [String] { kept.authorizations.withLock { $0 } }

    /// How many sessions the peer ended.
    var endedByPeer: Int { kept.ended.withLock { $0 } }

    /// Starts a fixture that plays `steps` in each session, and returns once it listens.
    init(_ steps: [LiveStep]) async throws {
        let kept = Kept()
        self.kept = kept
        let queue = DispatchQueue(label: "live fixture")
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = 64 << 20
        // The options are copied into the parameters, so the handler is set before that.
        websocket.setClientRequestHandler(queue) { _, headers in
            let value = headers.first { $0.name.lowercased() == "authorization" }?.value
            kept.authorizations.withLock { $0.append(value ?? "") }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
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
                connection.stateUpdateHandler = { state in
                    if case .ready = state {
                        Self.play(steps[...], on: connection)
                        Self.watch(connection, kept: kept)
                    }
                }
                connection.start(queue: queue)
            }
            listener.start(queue: queue)
        }
    }

    /// Stops listening.
    func stop() {
        listener.cancel()
    }

    /// Counts the end of the session when the peer closes it or drops it.
    private static func watch(_ connection: NWConnection, kept: Kept) {
        connection.receiveMessage { _, context, _, error in
            let metadata =
                context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if error != nil || metadata?.opcode == .close {
                kept.ended.withLock { $0 += 1 }
            } else {
                watch(connection, kept: kept)
            }
        }
    }

    /// Plays `steps` on `connection`, each once the one before is sent.
    private static func play(_ steps: ArraySlice<LiveStep>, on connection: NWConnection) {
        guard let step = steps.first else {
            return
        }
        let rest = steps.dropFirst()
        let then: @Sendable () -> Void = { play(rest, on: connection) }
        switch step {
        case .binary(let count):
            send(Data(count: count), as: .binary, on: connection, then: then)
        case .text(let text):
            send(Data(text.utf8), as: .text, on: connection, then: then)
        case .close(let code):
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = closeCode(code)
            let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
            connection.send(
                content: Data(), contentContext: context, isComplete: true,
                completion: .contentProcessed { _ in then() })
        case .drop:
            connection.cancel()
        case .wait(let duration):
            Task {
                try? await Task.sleep(for: duration)
                then()
            }
        }
    }

    /// The close code of a WebSocket for `code`.
    private static func closeCode(_ code: UInt16) -> NWProtocolWebSocket.CloseCode {
        switch code {
        case 1000: .protocolCode(.normalClosure)
        case 1009: .protocolCode(.messageTooBig)
        default: .privateCode(code)
        }
    }

    /// Sends one message of `data` with `opcode`.
    private static func send(
        _ data: Data, as opcode: NWProtocolWebSocket.Opcode, on connection: NWConnection,
        then: @escaping @Sendable () -> Void
    ) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
        connection.send(
            content: data, contentContext: context, isComplete: true,
            completion: .contentProcessed { _ in then() })
    }
}
