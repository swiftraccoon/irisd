import Foundation

/// The bearer token of the API of the daemon, as the app holds it between the Keychain and the
/// `Authorization` header of a request.
///
/// A bearer is made as the Linux viewer makes its own. White space and line breaks around the
/// text are dropped, so a pasted token works. An empty result is no bearer. A character outside
/// visible ASCII (0x21 to 0x7E) is refused: a space, a control character, or a character that
/// is not ASCII. Visible ASCII is what the configuration of the daemon admits in a token.
///
/// Nothing prints the token. A description, an interpolation, a debug description, and a dump
/// each give `Bearer(<redacted>)`.
public struct Bearer: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    /// The token, which the transport alone reads.
    let token: String

    /// Makes a bearer of `text`, or nothing when `text` is no token: it is empty once trimmed,
    /// or it holds a character outside visible ASCII.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = trimmed.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
        guard !trimmed.isEmpty, visible else {
            return nil
        }
        token = trimmed
    }

    public var description: String { "Bearer(<redacted>)" }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: []) }
}
