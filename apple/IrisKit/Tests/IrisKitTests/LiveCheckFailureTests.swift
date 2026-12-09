import Foundation
import Testing

/// The userInfo key `NSURLErrorFailingURLStringErrorKey`, whose symbol Foundation deprecates.
private let failingUrlStringKey = "NSErrorFailingURLStringKey"

/// A Swift error with no userInfo, declared for a test.
private enum PlainFailure: Error {
    case failed
}

/// What `withoutPlace` makes of each error that a check can throw.
struct LiveCheckFailure {
    @Test func aTransportErrorNamesNoUrl() {
        let address = "http://192.0.2.1:8080/api/cameras"
        let error = URLError(
            .cannotConnectToHost,
            userInfo: [
                failingUrlStringKey: address,
                NSURLErrorFailingURLErrorKey: URL(string: address)!,
            ])
        let result = withoutPlace(error)
        let texts = [
            String(describing: result), String(reflecting: result),
            (result as NSError).localizedDescription,
        ]
        for text in texts {
            #expect(!text.contains("192.0.2.1"))
            #expect(!text.contains("8080"))
            #expect(!text.contains("/api/cameras"))
        }
    }

    @Test func aTransportErrorKeepsItsCode() {
        let error = URLError(
            .cannotConnectToHost,
            userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "http://192.0.2.1:8080")!])
        let result = withoutPlace(error)
        guard let kept = result as? LiveCheckError, case .transport(let code) = kept else {
            Issue.record("the transport error was replaced")
            return
        }
        #expect(code == URLError.Code.cannotConnectToHost.rawValue)
    }

    @Test func aFileErrorNamesNoPath() {
        let error = CocoaError(
            .fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "/tmp/example/export.mp4"])
        let result = withoutPlace(error)
        let texts = [
            String(describing: result), String(reflecting: result),
            (result as NSError).localizedDescription,
        ]
        for text in texts {
            #expect(!text.contains("/tmp/example/export.mp4"))
        }
        guard let kept = result as? LiveCheckError, case .file(let code) = kept else {
            Issue.record("the file error was replaced")
            return
        }
        #expect(code == CocoaError.Code.fileReadNoSuchFile.rawValue)
    }

    @Test func anotherErrorKeepsItsDomainAlone() {
        let address = "http://192.0.2.1:8080/api/cameras"
        let error = NSError(
            domain: "com.example.check", code: 42,
            userInfo: [NSLocalizedDescriptionKey: address])
        let result = withoutPlace(error)
        guard let kept = result as? LiveCheckError, case .other(let domain, let code) = kept else {
            Issue.record("the other error was replaced")
            return
        }
        #expect(domain == "com.example.check")
        #expect(code == 42)
        let texts = [
            String(describing: result), String(reflecting: result),
            (result as NSError).localizedDescription,
        ]
        for text in texts {
            #expect(!text.contains(address))
        }
    }

    @Test func anErrorOfTheCheckIsKept() {
        let error = LiveCheckError.notSet("IRISD_API")
        let result = withoutPlace(error)
        guard let kept = result as? LiveCheckError, case .notSet(let variable) = kept else {
            Issue.record("the error of the check was replaced")
            return
        }
        #expect(variable == "IRISD_API")
    }

    @Test func anErrorWithoutUserInfoIsKept() {
        let error = PlainFailure.failed
        let result = withoutPlace(error)
        guard let kept = result as? PlainFailure else {
            Issue.record("the error without a userInfo was replaced")
            return
        }
        #expect(String(reflecting: kept) == String(reflecting: error))
    }

    @Test func aRefusedPlainHttpOriginNamesNoHost() {
        let result = Result { try origin(of: "http://192.0.2.1:8080") }
        guard case .failure(let error) = result, let refusal = error as? LiveCheckError,
            case .origin = refusal
        else {
            Issue.record("the origin parsed, or the refusal was not the origin")
            return
        }
        let texts = [
            String(describing: refusal), String(reflecting: refusal),
            (refusal as NSError).localizedDescription,
        ]
        for text in texts {
            #expect(!text.contains("192.0.2.1"))
            #expect(!text.contains("8080"))
        }
    }

    @Test func anOriginThatIsNoUrlNamesNoPartOfIt() {
        let result = Result { try origin(of: "http://sentinel host.example") }
        guard case .failure(let error) = result, let refusal = error as? LiveCheckError,
            case .origin = refusal
        else {
            Issue.record("the origin parsed, or the refusal was not the origin")
            return
        }
        let texts = [
            String(describing: refusal), String(reflecting: refusal),
            (refusal as NSError).localizedDescription,
        ]
        for text in texts {
            #expect(!text.contains("sentinel"))
        }
    }

    @Test func anOriginThatParsesIsGiven() throws {
        #expect(try origin(of: "https://nvr.example:8443").url() == "https://nvr.example:8443/")
    }

    @Test func anErrorOfARefusedOriginIsKept() {
        let result = withoutPlace(LiveCheckError.origin)
        guard let kept = result as? LiveCheckError, case .origin = kept else {
            Issue.record("the origin error was replaced")
            return
        }
    }
}
