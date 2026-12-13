import Foundation
import IrisFFI
import Synchronization

/// The URL that `text` names, as Foundation parses it. A request of `iris-client` names a URL
/// that parses, so the refusal here guards a text of another source.
///
/// - Throws: `URLError(.badURL)` when `text` is no URL.
func parsed(_ text: String) throws -> URL {
    guard let url = URL(string: text) else {
        throw URLError(.badURL)
    }
    return url
}

extension URLRequest {
    /// Carries `bearer` in the `Authorization` header, as each request of the viewer and
    /// the handshake of each live session do.
    mutating func authorize(with bearer: Bearer) {
        setValue("Bearer \(bearer.token)", forHTTPHeaderField: "Authorization")
    }
}

/// The request that `URLSession` sends for `request`, a request that `iris-client` built. It
/// takes the method and the URL of `request`, carries `bearer` in `Authorization`, and waits
/// as long as `request` says for the answer to make progress. It carries the body of
/// `request`, when it has one, as JSON.
///
/// - Throws: `URLError(.badURL)` when Foundation does not parse the URL of `request`.
func urlRequest(for request: HttpRequest, bearer: Bearer) throws -> URLRequest {
    var sent = URLRequest(url: try parsed(request.url()))
    sent.httpMethod = request.method()
    sent.timeoutInterval = request.readIdle()
    sent.authorize(with: bearer)
    // With no content coding, the length an answer declares is the length of its body.
    sent.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    // A body of `iris-client` is JSON.
    if let body = request.body() {
        sent.httpBody = body
        sent.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return sent
}

/// What the transport hands a check of `iris-client`: the head of an answer, and the body it
/// holds.
public struct Received: Sendable {
    /// The head of the answer as the transport received it.
    public let head: AnswerHead
    /// The whole body when the transport holds it, and nothing otherwise: nothing was to be
    /// read, the body is longer than its limit, or the message of a refusal did not arrive.
    public let body: Data?
}

/// What carries a request of `iris-client` to the daemon and hands back its answer. The app
/// talks to the daemon through this protocol, so its tests answer without a network.
public protocol Fetching: Sendable {
    /// Sends `request` with `bearer` and hands back the answer.
    ///
    /// - Throws: the `URLError` of the session when the request or its answer does not travel,
    ///   and `URLError(.cannotDecodeContentData)` when an answer whose body the request requires
    ///   carries a content coding other than `identity`.
    func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received
}

/// How much of a body the transport holds, and what a read that fails does.
struct Limit: Equatable {
    /// The most bytes held.
    let max: UInt64
    /// Whether a read that fails fails the call. A value is required. The message of a refusal
    /// is not: the refusal stands without it.
    let required: Bool
}

/// The limit that `read` sets, or nothing when no byte of the body is to be read.
func limit(of read: BodyRead) -> Limit? {
    switch read {
    case .nothing:
        nil
    case .message(let maxBytes):
        Limit(max: maxBytes, required: false)
    case .value(let maxBytes):
        Limit(max: maxBytes, required: true)
    }
}

/// The value of a header as the text a check takes: nothing for an absent header, and nothing
/// for a value with a character outside ASCII from the space to the tilde.
func headerText(_ value: String?) -> String? {
    guard let value, value.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
        return nil
    }
    return value
}

/// Whether the head of `answer` carries a content coding other than `identity`: the header is
/// present and its value, with spaces trimmed and in lower case, is not `identity`.
func carriesCoding(_ answer: HTTPURLResponse) -> Bool {
    guard let value = answer.value(forHTTPHeaderField: "Content-Encoding") else {
        return false
    }
    return value.trimmingCharacters(in: .whitespaces).lowercased() != "identity"
}

/// Answers every redirect with no request, so a redirect is the answer of the call.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// The configuration of every session of the viewer: one that keeps no cookie and no cache,
/// in memory or on disk, and does not wait for connectivity.
func sessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.waitsForConnectivity = false
    return configuration
}

/// What the head of an answer says before any of its body is read.
struct Answered {
    /// The head, as a check of `iris-client` takes it.
    let head: AnswerHead
    /// How much of the body the rule of the request reads, or nothing when it reads none.
    let limit: Limit?
    /// Whether the answer carries a content coding other than `identity`.
    let coded: Bool
    /// The length that the answer declares for its body, or a negative number when it
    /// declares none.
    let declared: Int64
}

/// What `response` says of the answer to `request`. The final URL of an answer that names
/// none is the URL of `request`. The limit of the body is the one that the rule of
/// `request` sets for an answer of that status and content type.
///
/// - Throws: `URLError(.badServerResponse)` when `response` is no answer of HTTP, or its
///   status is no status of HTTP.
func answered(_ response: URLResponse, to request: HttpRequest) throws -> Answered {
    guard let answer = response as? HTTPURLResponse,
        let status = UInt16(exactly: answer.statusCode)
    else {
        throw URLError(.badServerResponse)
    }
    let contentType = headerText(answer.value(forHTTPHeaderField: "Content-Type"))
    let head = AnswerHead(
        status: status, contentType: contentType,
        finalUrl: answer.url?.absoluteString ?? request.url())
    return Answered(
        head: head, limit: limit(of: request.bodyToRead(status: status, contentType: contentType)),
        coded: carriesCoding(answer), declared: answer.expectedContentLength)
}

/// The end of a task of the platform, for the one call that awaits it. A task can end before
/// the call waits, as one that is cancelled before it is started does, so the end is kept
/// until the call takes it.
final class TaskEnd<Value: Sendable>: Sendable {
    private enum State {
        /// The task has not ended, and no call waits.
        case open
        /// A call waits for the end.
        case awaited(CheckedContinuation<Value, any Error>)
        /// The task ended so, before a call waited.
        case ended(Result<Value, any Error>)
        /// The call that waited has the end.
        case taken
    }

    private let state = Mutex(State.open)

    /// The end of `task`. This starts the task, unless the task has ended.
    ///
    /// - Throws: the error that the task ended with.
    func value(of task: URLSessionTask) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let ended: Result<Value, any Error>? = state.withLock { state in
                if case .ended(let result) = state {
                    state = .taken
                    return result
                }
                state = .awaited(continuation)
                return nil
            }
            if let ended {
                continuation.resume(with: ended)
            } else {
                task.resume()
            }
        }
    }

    /// Ends the task as `result`. The first end stands: a later one does nothing.
    func set(_ result: Result<Value, any Error>) {
        let waiting: CheckedContinuation<Value, any Error>? = state.withLock { state in
            switch state {
            case .open:
                state = .ended(result)
                return nil
            case .awaited(let continuation):
                state = .taken
                return continuation
            case .ended, .taken:
                return nil
            }
        }
        waiting?.resume(with: result)
    }
}

/// One request of the transport: the delegate of its task. It decides at the head of the
/// answer what is read of the body, and holds the body in the pieces the session hands over.
private final class Exchange: NSObject, URLSessionDataDelegate, Sendable {
    /// How far an exchange is.
    private enum Stage {
        /// No head has arrived.
        case asked
        /// The body of the answer is read and held, up to `limit`.
        case reading(Answered, limit: Limit)
        /// The exchange ends so, whatever else the task does.
        case decided(Result<Received, any Error>)
    }

    private struct State {
        var stage = Stage.asked
        /// The pieces of the body that arrived, in order.
        var body = Data()
    }

    private let request: HttpRequest
    private let state = Mutex(State())
    private let end = TaskEnd<Received>()

    /// Makes the exchange of `request`.
    init(request: HttpRequest) {
        self.request = request
    }

    /// The answer of `task`, which this starts: the task of the request, with this exchange
    /// as its delegate.
    ///
    /// - Throws: what `Fetching.send(_:bearer:)` throws.
    func received(from task: URLSessionTask) async throws -> Received {
        try await end.value(of: task)
    }

    /// The stage of an exchange whose answer has the head `response`. The body is read when
    /// the rule of the request reads it, the answer is not coded, and it declares no length
    /// past the limit. A coded answer fails the exchange when the body is required.
    private func stage(at response: URLResponse) -> Stage {
        let answered: Answered
        do {
            answered = try IrisKit.answered(response, to: request)
        } catch {
            return .decided(.failure(error))
        }
        let unread = Stage.decided(.success(Received(head: answered.head, body: nil)))
        guard let limit = answered.limit else {
            return unread
        }
        if answered.coded {
            return limit.required ? .decided(.failure(URLError(.cannotDecodeContentData))) : unread
        }
        if answered.declared >= 0, UInt64(answered.declared) > limit.max {
            return unread
        }
        return .reading(answered, limit: limit)
    }

    /// The head decides. The task goes on when the body is read, and ends with none of its
    /// body read otherwise.
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let decided = stage(at: response)
        state.withLock { $0.stage = decided }
        if case .reading = decided {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
        }
    }

    /// Holds one piece of the body. A piece that carries the body past its limit ends the
    /// task, and the body is held as nothing.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let past = state.withLock { state in
            guard case .reading(let answered, let limit) = state.stage else {
                return false
            }
            guard UInt64(state.body.count) + UInt64(data.count) <= limit.max else {
                state.stage = .decided(.success(Received(head: answered.head, body: nil)))
                state.body = Data()
                return true
            }
            state.body.append(data)
            return false
        }
        if past {
            dataTask.cancel()
        }
    }

    /// The end of the task is the end of the exchange.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
        let (stage, body) = state.withLock { state in
            defer { state.body = Data() }
            return (state.stage, state.body)
        }
        end.set(Result { try Self.outcome(of: stage, body: body, error: error) })
    }

    /// What a task that ended at `stage` with `error` comes to, with `body` held of its
    /// answer. A body that was read is whole when the task ended without an error at the
    /// length the answer declared: `URLSession` can end a body cut short without an error.
    /// A body that is not whole fails the exchange when it is required, and is held as
    /// nothing otherwise.
    private static func outcome(
        of stage: Stage, body: Data, error: (any Error)?
    ) throws -> Received {
        switch stage {
        case .asked:
            throw error ?? URLError(.badServerResponse)
        case .decided(let result):
            return try result.get()
        case .reading(let answered, let limit):
            let cutShort = answered.declared >= 0 && Int64(body.count) != answered.declared
            guard let failure = error ?? (cutShort ? URLError(.networkConnectionLost) : nil)
            else {
                return Received(head: answered.head, body: body)
            }
            guard limit.required else {
                return Received(head: answered.head, body: nil)
            }
            throw failure
        }
    }
}

/// The transport of the viewer over `URLSession`. It applies the policy that `iris-client`
/// asks of a transport (`docs/research/15-apple-clients.md` §5):
///
/// - It follows no redirect, so a status of the 300s is the answer, which the check refuses.
/// - It reads of a body what the request says, by `bodyToRead(status:contentType:)`. It holds
///   a body only whole and within its limit. It stops at a declared length past the limit, or
///   at the first piece of the body that carries a byte past it.
/// - It asks for no content coding and refuses an answer that carries one, since the platform
///   would decode it and the length it declared would not be that of the bytes held.
/// - It waits for progress as long as the request says.
/// - It keeps no cookie and no cache, and it does not wait for connectivity.
public final class Transport: Fetching, Sendable {
    private let session: URLSession

    /// Makes a transport, whose session no other code shares.
    public init() {
        session = URLSession(
            configuration: sessionConfiguration(), delegate: NoRedirects(), delegateQueue: nil)
    }

    public func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let task = session.dataTask(with: try urlRequest(for: request, bearer: bearer))
        let exchange = Exchange(request: request)
        // The session answers the redirects of the task, which the exchange leaves to it.
        task.delegate = exchange
        return try await withTaskCancellationHandler {
            try await exchange.received(from: task)
        } onCancel: {
            task.cancel()
        }
    }
}
