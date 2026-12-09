import Foundation
import IrisFFI

/// Why the app could not show what was asked, as one case for each thing a person can do about
/// it. `docs/research/15-apple-clients.md` §4 gives the signal of each case.
public enum Refusal: Error, Equatable, Sendable {
    /// The text is no origin the viewer may reach; the value is the text of `iris-client`.
    case origin(String)
    /// The text given as the bearer is no token.
    case bearerEmpty
    /// The Keychain did not keep or give the bearer; the value is its status.
    case keychain(status: Int32)
    /// The system does not let the app reach the local network.
    case localNetworkDenied
    /// App Transport Security blocked a request; the value is the host of the origin.
    case transportSecurity(host: String)
    /// The device is on no network that leads to the origin.
    case offline
    /// The daemon did not answer; the value is the URL of the origin.
    case notAnswering(origin: String)
    /// A secure connection to the origin failed before a certificate was judged.
    case secureConnectionFailed(origin: String)
    /// The system does not trust the certificate of the origin.
    case untrustedCertificate(origin: String)
    /// Something else failed; the value says what.
    case failed(String)
    /// The daemon refused the bearer; the value is the text of `iris-client`.
    case bearerRefused(String)
    /// The daemon refused the call with another status; the value is the text of `iris-client`,
    /// with the message of the daemon when it gave one.
    case refused(String)
    /// The answer of the daemon broke a rule of `iris-client`; the value is its text.
    case answer(String)
    /// A file that was downloaded is not what the daemon built; the value is the text of
    /// `iris-client`.
    case file(String)
    /// A form is not filled as the daemon takes it; the value is the text of `iris-client`,
    /// which names the field.
    case form(String)

    /// The refusal that `error` is, for a call to the origin whose URL is `origin`. A request
    /// that failed as not connected is `offline` here: the caller probes the local network
    /// before it maps that error.
    public init(_ error: any Error, origin: String) {
        switch error {
        case let error as ClientError:
            self = Self.of(error)
        case let error as URLError:
            self = Self.of(error, origin: origin)
        case let error as KeychainError:
            self = .keychain(status: error.status)
        default:
            self = .failed(String(describing: error))
        }
    }

    private static func of(_ error: ClientError) -> Refusal {
        switch error {
        case .Origin(let message):
            .origin(message)
        case .Refused(status: 401, let message):
            .bearerRefused(message)
        case .Refused(_, let message):
            .refused(message)
        case .Answer(let message):
            .answer(message)
        case .File(let message):
            .file(message)
        case .Form(let message):
            .form(message)
        }
    }

    private static func of(_ error: URLError, origin: String) -> Refusal {
        switch error.code {
        case .appTransportSecurityRequiresSecureConnection:
            .transportSecurity(host: URLComponents(string: origin)?.host ?? origin)
        case .notConnectedToInternet:
            .offline
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
            .dnsLookupFailed:
            .notAnswering(origin: origin)
        case .secureConnectionFailed:
            .secureConnectionFailed(origin: origin)
        case .serverCertificateHasBadDate, .serverCertificateUntrusted,
            .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            .untrustedCertificate(origin: origin)
        default:
            .failed(error.localizedDescription)
        }
    }

    /// What happened, in a sentence a person reads.
    public var message: String {
        switch self {
        case .origin(let message), .failed(let message), .bearerRefused(let message),
            .refused(let message), .answer(let message), .file(let message),
            .form(let message):
            message
        case .bearerEmpty:
            "The bearer token is empty or holds a character a token cannot."
        case .keychain(let status):
            "The Keychain refused the bearer (OSStatus \(status))."
        case .localNetworkDenied:
            "Iris may not reach the local network."
        case .transportSecurity(let host):
            "App Transport Security refused plain HTTP to \(host)."
        case .offline:
            "This device is not on a network."
        case .notAnswering(let origin):
            "The daemon at \(origin) does not answer."
        case .secureConnectionFailed(let origin):
            "A secure connection to \(origin) could not be made."
        case .untrustedCertificate(let origin):
            "The certificate of \(origin) is not trusted."
        }
    }

    /// What to do about it.
    public var advice: String {
        switch self {
        case .origin:
            "Write the daemon's origin as https://NAME:PORT, or as http://ADDRESS:PORT for an "
                + "address in a private range."
        case .bearerEmpty:
            "Paste the daemon's bearer token."
        case .keychain:
            "Unlock the device and connect again."
        case .localNetworkDenied:
            "Allow it in Settings > Privacy & Security > Local Network (macOS: System Settings "
                + "> Privacy & Security > Local Network)."
        case .transportSecurity:
            "Use an https origin, or an address in a private range."
        case .offline:
            "Join the network or start the tunnel the daemon is on, and connect again."
        case .notAnswering:
            "Check that irisd is running, that the port is right, and that the tunnel is up."
        case .secureConnectionFailed:
            "Check that the daemon serves TLS at this origin, and connect again."
        case .untrustedCertificate:
            "Give the daemon a certificate this device trusts for its name."
        case .failed:
            "Connect again; the message says what failed."
        case .bearerRefused:
            "Enter the daemon's bearer token again."
        case .refused:
            "The daemon's message says why it refused."
        case .answer:
            "The daemon's answer broke the API's rules: check that Iris and irisd come from one "
                + "release."
        case .file:
            "The download did not arrive whole: start it again."
        case .form:
            "Mend the field the message names."
        }
    }
}
