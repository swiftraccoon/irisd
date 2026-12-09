import Foundation
import IrisFFI
import Testing

@testable import IrisKit

/// The URL of the origin that the signals of these tests are of.
private let origin = "http://127.0.0.1:8443/"

/// An error that is none of those the app knows.
private struct Unknown: Error, Sendable {}

/// A signal with the refusal it maps to.
private struct Signal: Sendable, CustomTestStringConvertible {
    let error: any Error & Sendable
    let expected: Refusal

    var testDescription: String { String(describing: expected) }

    init(_ error: any Error & Sendable, _ expected: Refusal) {
        self.error = error
        self.expected = expected
    }

    /// One signal for each line of the mapping, with the codes at each edge of a range.
    static let all: [Signal] = [
        Signal(ClientError.Origin(message: "m"), .origin("m")),
        Signal(ClientError.Refused(status: 401, message: "m"), .bearerRefused("m")),
        Signal(ClientError.Refused(status: 400, message: "m"), .refused("m")),
        Signal(ClientError.Refused(status: 402, message: "m"), .refused("m")),
        Signal(ClientError.Answer(message: "m"), .answer("m")),
        Signal(ClientError.File(message: "m"), .file("m")),
        Signal(ClientError.Form(message: "m"), .form("m")),
        Signal(
            URLError(.appTransportSecurityRequiresSecureConnection),
            .transportSecurity(host: "127.0.0.1")),
        Signal(URLError(.notConnectedToInternet), .offline),
        Signal(URLError(.timedOut), .notAnswering(origin: origin)),
        Signal(URLError(.cannotFindHost), .notAnswering(origin: origin)),
        Signal(URLError(.cannotConnectToHost), .notAnswering(origin: origin)),
        Signal(URLError(.networkConnectionLost), .notAnswering(origin: origin)),
        Signal(URLError(.dnsLookupFailed), .notAnswering(origin: origin)),
        Signal(URLError(.secureConnectionFailed), .secureConnectionFailed(origin: origin)),
        Signal(URLError(.serverCertificateHasBadDate), .untrustedCertificate(origin: origin)),
        Signal(URLError(.serverCertificateUntrusted), .untrustedCertificate(origin: origin)),
        Signal(URLError(.serverCertificateHasUnknownRoot), .untrustedCertificate(origin: origin)),
        Signal(URLError(.serverCertificateNotYetValid), .untrustedCertificate(origin: origin)),
        Signal(
            URLError(.clientCertificateRejected),
            .failed(URLError(.clientCertificateRejected).localizedDescription)),
        Signal(URLError(.unsupportedURL), .failed(URLError(.unsupportedURL).localizedDescription)),
        Signal(
            URLError(.httpTooManyRedirects),
            .failed(URLError(.httpTooManyRedirects).localizedDescription)),
        Signal(KeychainError(status: -34018), .keychain(status: -34018)),
        Signal(Unknown(), .failed("Unknown()")),
    ]
}

@Test(arguments: Signal.all)
private func aSignalMapsToItsRefusal(signal: Signal) {
    #expect(Refusal(signal.error, origin: origin) == signal.expected)
}

/// A refusal with the copy a person sees for it.
private struct Copy: Sendable, CustomTestStringConvertible {
    let refusal: Refusal
    let message: String
    let advice: String

    var testDescription: String { String(describing: refusal) }

    init(_ refusal: Refusal, _ message: String, _ advice: String) {
        self.refusal = refusal
        self.message = message
        self.advice = advice
    }

    /// The copy of each case.
    static let all: [Copy] = [
        Copy(
            .origin("m"), "m",
            "Write the daemon's origin as https://NAME:PORT, or as http://ADDRESS:PORT for an "
                + "address in a private range."),
        Copy(
            .bearerEmpty, "The bearer token is empty or holds a character a token cannot.",
            "Paste the daemon's bearer token."),
        Copy(
            .keychain(status: -34018), "The Keychain refused the bearer (OSStatus -34018).",
            "Unlock the device and connect again."),
        Copy(
            .localNetworkDenied, "Iris may not reach the local network.",
            "Allow it in Settings > Privacy & Security > Local Network (macOS: System Settings "
                + "> Privacy & Security > Local Network)."),
        Copy(
            .transportSecurity(host: "h"), "App Transport Security refused plain HTTP to h.",
            "Use an https origin, or an address in a private range."),
        Copy(
            .offline, "This device is not on a network.",
            "Join the network or start the tunnel the daemon is on, and connect again."),
        Copy(
            .notAnswering(origin: "o"), "The daemon at o does not answer.",
            "Check that irisd is running, that the port is right, and that the tunnel is up."),
        Copy(
            .secureConnectionFailed(origin: "o"), "A secure connection to o could not be made.",
            "Check that the daemon serves TLS at this origin, and connect again."),
        Copy(
            .untrustedCertificate(origin: "o"), "The certificate of o is not trusted.",
            "Give the daemon a certificate this device trusts for its name."),
        Copy(.failed("m"), "m", "Connect again; the message says what failed."),
        Copy(.bearerRefused("m"), "m", "Enter the daemon's bearer token again."),
        Copy(.refused("m"), "m", "The daemon's message says why it refused."),
        Copy(
            .answer("m"), "m",
            "The daemon's answer broke the API's rules: check that Iris and irisd come from one "
                + "release."),
        Copy(.file("m"), "m", "The download did not arrive whole: start it again."),
        Copy(.form("m"), "m", "Mend the field the message names."),
    ]
}

@Test(arguments: Copy.all)
private func aRefusalHasTheMessageOfItsCase(copy: Copy) {
    #expect(copy.refusal.message == copy.message)
}

@Test(arguments: Copy.all)
private func aRefusalHasTheAdviceOfItsCase(copy: Copy) {
    #expect(copy.refusal.advice == copy.advice)
}
