import Foundation
import IrisFFI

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

/// The request that `URLSession` sends for `request`, a request that `iris-client` built. It
/// takes the method and the URL of `request`, carries `bearer` in `Authorization`, and waits
/// as long as `request` says for the answer to make progress. It carries no body: no request
/// that the binding hands out has one.
///
/// - Throws: `URLError(.badURL)` when Foundation does not parse the URL of `request`.
func urlRequest(for request: HttpRequest, bearer: Bearer) throws -> URLRequest {
    var sent = URLRequest(url: try parsed(request.url()))
    sent.httpMethod = request.method()
    sent.timeoutInterval = request.readIdle()
    sent.setValue("Bearer \(bearer.token)", forHTTPHeaderField: "Authorization")
    // With no content coding, the length an answer declares is the length of its body.
    sent.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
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
    /// - Throws: the `URLError` of the session when the request or its answer does not travel.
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

/// Answers every redirect with no request, so a redirect is the answer of the call.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// The transport of the viewer over `URLSession`. It applies the policy that `iris-client`
/// asks of a transport (`docs/research/15-apple-clients.md` §5):
///
/// - It follows no redirect, so a status of the 300s is the answer, which the check refuses.
/// - It reads of a body what the request says, by `bodyToRead(status:contentType:)`. It holds
///   a body only whole and within its limit. It stops at a declared length past the limit, or
///   at the first byte past it.
/// - It waits for progress as long as the request says.
/// - It keeps no cookie and no cache, and it does not wait for connectivity.
public final class Transport: Fetching, Sendable {
    private let session: URLSession

    /// Makes a transport, whose session no other code shares.
    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        session = URLSession(
            configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func send(_ request: HttpRequest, bearer: Bearer) async throws -> Received {
        let sent = try urlRequest(for: request, bearer: bearer)
        let (bytes, response) = try await session.bytes(for: sent)
        guard let answer = response as? HTTPURLResponse,
            let status = UInt16(exactly: answer.statusCode)
        else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        let contentType = headerText(answer.value(forHTTPHeaderField: "Content-Type"))
        let head = AnswerHead(
            status: status, contentType: contentType,
            finalUrl: answer.url?.absoluteString ?? request.url())
        let read = request.bodyToRead(status: status, contentType: contentType)
        guard let limit = limit(of: read) else {
            bytes.task.cancel()
            return Received(head: head, body: nil)
        }
        do {
            let body = try await held(bytes, declared: answer.expectedContentLength, limit: limit)
            return Received(head: head, body: body)
        } catch {
            guard limit.required else {
                return Received(head: head, body: nil)
            }
            throw error
        }
    }

    /// The whole body that `bytes` gives, or nothing when it is longer than the limit. A
    /// `declared` length past the limit is not read at all.
    ///
    /// - Throws: the error of the read, or `URLError(.networkConnectionLost)` when the bytes
    ///   end before the declared length: `URLSession` can end them there without an error.
    private func held(
        _ bytes: URLSession.AsyncBytes, declared: Int64, limit: Limit
    ) async throws -> Data? {
        if declared >= 0, UInt64(declared) > limit.max {
            bytes.task.cancel()
            return nil
        }
        var body = Data()
        for try await byte in bytes {
            if UInt64(body.count) == limit.max {
                bytes.task.cancel()
                return nil
            }
            body.append(byte)
        }
        if declared >= 0, Int64(body.count) != declared {
            throw URLError(.networkConnectionLost)
        }
        return body
    }
}
