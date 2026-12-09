import Foundation
import IrisFFI
import Synchronization

/// What keeps the body of an answer in a file: the downloader of the platform, behind a
/// protocol, so that the tests of the export model run without a network.
protocol Downloading: Sendable {
    /// Sends `request` with `bearer` and hands `check` the head of its answer, with what
    /// the rule of the request reads of the body before the check. The body of an answer
    /// that passes is written to a file, and `progress` receives the bytes written so far.
    /// The file is handed to `whole` once the transfer ends, and is kept at `file` when
    /// `whole` passes it: the transfer can end without an error on a body that was cut
    /// short (`docs/research/15-apple-clients.md` §3.11).
    ///
    /// - Throws: what `check` or `whole` throws, the error of the transport, or the error
    ///   of keeping the file. Nothing is at `file` then, unless a file was there before.
    func download(
        _ request: HttpRequest, bearer: Bearer, to file: URL,
        check: @escaping @Sendable (AnswerHead, Data?) throws -> Void,
        whole: @escaping @Sendable (URL) throws -> Void,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws
}

/// Begins an activity that the system should not slow, and returns what ends it.
typealias Activity = @Sendable () -> @Sendable () -> Void

/// An activity of the process that a person started. Without one the system slows the
/// network of an app that is not in front: a download took four times as long
/// (`docs/research/15-apple-clients.md` §3.11).
let userInitiatedActivity: Activity = {
    let held = Mutex<(any NSObjectProtocol)?>(
        ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "an export"))
    return {
        if let activity = held.withLock({ $0.take() }) {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
}

/// One download: the delegate of its session, which decides at the head of the answer what
/// becomes of the body.
private final class DownloadRun: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate,
    Sendable
{
    /// How far a download is.
    private enum Stage {
        /// No head has arrived.
        case asked
        /// The body is read up to `limit` and held in `body` for the check of `head`. A
        /// body past the limit is held as nothing.
        case reading(head: AnswerHead, limit: Limit, body: Data?)
        /// The head passed, and the body goes to a file.
        case downloading
        /// The body is in the file.
        case kept
        /// The download failed, for this reason.
        case failed(any Error)
    }

    private struct State {
        var stage = Stage.asked
        var ending: CheckedContinuation<Void, any Error>?
    }

    private let request: HttpRequest
    private let file: URL
    private let check: @Sendable (AnswerHead, Data?) throws -> Void
    private let whole: @Sendable (URL) throws -> Void
    private let progress: @Sendable (Int64) -> Void
    private let state = Mutex(State())

    init(
        request: HttpRequest, file: URL,
        check: @escaping @Sendable (AnswerHead, Data?) throws -> Void,
        whole: @escaping @Sendable (URL) throws -> Void,
        progress: @escaping @Sendable (Int64) -> Void
    ) {
        self.request = request
        self.file = file
        self.check = check
        self.whole = whole
        self.progress = progress
    }

    /// Waits for the end of `task`, which this starts.
    func end(of task: URLSessionTask) async throws {
        try await withCheckedThrowingContinuation { continuation in
            state.withLock { $0.ending = continuation }
            task.resume()
        }
    }

    /// The head decides. A body that the rule of the request reads is read for the check.
    /// A head whose body the rule of the request does not read becomes a download when the
    /// check passes, and ends the task with none of its body read when it refuses. A head
    /// that passes and carries a content coding other than `identity` fails the download.
    /// A body that is read goes to the check with its head, and such an answer never becomes
    /// a download; a coding other than `identity` leaves the check with no message.
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let answer = response as? HTTPURLResponse,
            let status = UInt16(exactly: answer.statusCode)
        else {
            state.withLock { $0.stage = .failed(URLError(.badServerResponse)) }
            completionHandler(.cancel)
            return
        }
        let contentType = headerText(answer.value(forHTTPHeaderField: "Content-Type"))
        let head = AnswerHead(
            status: status, contentType: contentType,
            finalUrl: answer.url?.absoluteString ?? request.url())
        if let limit = limit(of: request.bodyToRead(status: status, contentType: contentType)) {
            let codedAnswer = carriesCoding(answer)
            state.withLock {
                $0.stage = .reading(head: head, limit: limit, body: codedAnswer ? nil : Data())
            }
            completionHandler(codedAnswer ? .cancel : .allow)
            return
        }
        do {
            try check(head, nil)
            if carriesCoding(answer) {
                throw URLError(.cannotDecodeContentData)
            }
            state.withLock { $0.stage = .downloading }
            completionHandler(.becomeDownload)
        } catch {
            state.withLock { $0.stage = .failed(error) }
            completionHandler(.cancel)
        }
    }

    /// Holds the bytes of a body that is read for the check, up to its limit.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let past = state.withLock { state in
            guard case .reading(let head, let limit, let body?) = state.stage else {
                return false
            }
            let held = body + data
            let fits = UInt64(held.count) <= limit.max
            state.stage = .reading(head: head, limit: limit, body: fits ? held : nil)
            return !fits
        }
        if past {
            dataTask.cancel()
        }
    }

    /// The system hands over the download task that the data task became. Without this
    /// method it cancels the task instead.
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didBecome downloadTask: URLSessionDownloadTask
    ) {}

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        progress(totalBytesWritten)
    }

    /// Moves the file of the system to its place before the system removes it, once it is
    /// whole.
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            try whole(location)
            // A file that stays makes the move that follows fail, which reports it.
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: location, to: file)
            state.withLock { $0.stage = .kept }
        } catch {
            state.withLock { $0.stage = .failed(error) }
        }
    }

    /// No redirect is followed: the answer that redirects is the answer.
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
        let (stage, ending) = state.withLock { state in
            defer { state.ending = nil }
            return (state.stage, state.ending)
        }
        ending?.resume(with: Result { try self.outcome(of: stage, error: error) })
    }

    /// What a task that ended at `stage` with `error` comes to.
    private func outcome(of stage: Stage, error: (any Error)?) throws {
        switch stage {
        case .kept:
            return
        case .failed(let failure):
            throw failure
        case .reading(let head, _, let body):
            // A body that could not be read whole is handed over as none: the refusal
            // stands without its message.
            try check(head, error == nil ? body : nil)
            // The check passed an answer whose body was read: it is no file to keep.
            throw URLError(.badServerResponse)
        case .asked, .downloading:
            throw error ?? URLError(.badServerResponse)
        }
    }
}

/// The downloader of the platform (`docs/research/15-apple-clients.md` §3.11). It sends a
/// request as the transport does, with no cookie, no cache, and no redirect followed.
///
/// - The head is checked before any of the body is kept: the request runs as a data task,
///   which becomes a download task once the check passes.
/// - A body that the rule of the request reads, the message of a refusal, is read up to its
///   limit and handed to the check.
/// - It refuses an answer that carries a content coding other than `identity`, since the
///   platform would decode it and the length it declared would not be that of the bytes held.
/// - The file of an answer that passes is moved to its place once the caller found it
///   whole. A cancel, a refusal, and a file that is not whole leave there only what was
///   there before.
/// - A cancel of the task that awaits a download ends its session, which stops the transfer.
final class Downloader: Downloading, Sendable {
    private let activity: Activity

    /// Makes a downloader that holds an activity of the system while it downloads.
    convenience init() {
        self.init(activity: userInitiatedActivity)
    }

    /// Makes a downloader that begins `activity` for each download and ends it after.
    init(activity: @escaping Activity) {
        self.activity = activity
    }

    func download(
        _ request: HttpRequest, bearer: Bearer, to file: URL,
        check: @escaping @Sendable (AnswerHead, Data?) throws -> Void,
        whole: @escaping @Sendable (URL) throws -> Void,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let sent = try urlRequest(for: request, bearer: bearer)
        let end = activity()
        defer { end() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        let run = DownloadRun(
            request: request, file: file, check: check, whole: whole, progress: progress)
        let session = URLSession(configuration: configuration, delegate: run, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await run.end(of: session.dataTask(with: sent))
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}
