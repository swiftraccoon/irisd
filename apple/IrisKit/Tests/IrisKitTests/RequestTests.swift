import Foundation
import IrisFFI
import Testing

@testable import IrisKit

/// The request that `URLSession` sends for the camera list of an example origin, with the
/// sentinel as its bearer.
private func sentCameras() throws -> URLRequest {
    let origin = try ApiOrigin.parse(text: "https://nvr.example:8443")
    let bearer = try #require(Bearer("sentinel-token"))
    return try urlRequest(for: origin.cameras(), bearer: bearer)
}

@Test func theRequestTakesItsMethodFromTheBinding() throws {
    #expect(try sentCameras().httpMethod == "GET")
}

@Test func theRequestTakesItsUrlFromTheBinding() throws {
    #expect(try sentCameras().url?.absoluteString == "https://nvr.example:8443/api/cameras")
}

@Test func theBearerIsSetInAuthorization() throws {
    let authorization = try sentCameras().value(forHTTPHeaderField: "Authorization")
    #expect(authorization == "Bearer sentinel-token")
}

@Test func theRequestCarriesNoBody() throws {
    #expect(try sentCameras().httpBody == nil)
}

@Test func theRequestNamesNoContentType() throws {
    #expect(try sentCameras().value(forHTTPHeaderField: "Content-Type") == nil)
}

@Test func theIdleDeadlineIsThatOfTheRequest() throws {
    #expect(try sentCameras().timeoutInterval == 30)
}

@Test func aTextThatIsNoUrlIsRefusedAsABadUrl() {
    #expect(throws: URLError(.badURL)) {
        try parsed("")
    }
}
