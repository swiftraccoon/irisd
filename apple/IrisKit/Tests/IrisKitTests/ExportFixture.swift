import Foundation

/// A small export, as the daemon builds one: an init segment and two fragments, each with its
/// checksum. The bytes are synthetic. `iris-mp4` wrote them for the tests of `iris-ffi`
/// (`crates/iris-ffi/src/export.rs`), and they hold no recording.
enum ExportFixture {
    /// The init segment: one track of a picture, whose edit presents four seconds from the
    /// start of its media.
    static let initSegment = decoded(
        "AAAAHGZ0eXBpc282AAAAAGlzbzZjbWZjbXA0MQAAAlBtb292AAAAeG12aGQBAAAAAAAAAAAA"
            + "AAAAAAAAAAAAAAAAA+gAAAAAAAAAAAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAA"
            + "AAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAABqHRy"
            + "YWsAAABodGtoZAEAAAcAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAA"
            + "AAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAEAAAABAAAAAA"
            + "ACxlZHRzAAAAJGVsc3QBAAAAAAAAAQAAAAAAAA+gAAAAAAAAAAAAAQAAAAABDG1kaWEAAAAs"
            + "bWRoZAEAAAAAAAAAAAAAAAAAAAAAAAAAAAFfkAAAAAAAAAAAVcQAAAAAACxoZGxyAAAAAAAA"
            + "AAB2aWRlAAAAAAAAAAAAAAAAaXJpc2QgdmlkZW8AAAAArG1pbmYAAAAUdm1oZAAAAAEAAAAA"
            + "AAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAGxzdGJsAAAAIHN0"
            + "c2QAAAAAAAAAAQAAABBodmMxAAAAAAAAAAAAAAAQc3R0cwAAAAAAAAAAAAAAEHN0c2MAAAAA"
            + "AAAAAAAAABRzdHN6AAAAAAAAAAAAAAAAAAAAEHN0Y28AAAAAAAAAAAAAAChtdmV4AAAAIHRy"
            + "ZXgAAAAAAAAAAQAAAAEAAAAAAAAAAAEBAAA=")

    /// The first fragment: two seconds of the picture from the start of its media.
    static let firstFragment = decoded(
        "AAAAIHByZnQBAAAYAAAAAYOqfoEAAAAAAAAAAAAAAAAAAABkbW9vZgAAABBtZmhkAAAAAAAA"
            + "AAEAAABMdHJhZgAAABR0ZmhkAAIAIAAAAAECAAAAAAAAFHRmZHQBAAAAAAAAAAAAAAAAAAAc"
            + "dHJ1bgAAAwEAAAABAAAAbAACvyAAAAAgAAAAKG1kYXQHBwcHBwcHBwcHBwcHBwcHBwcHBwcH"
            + "BwcHBwcHBwcHBwAAABhmcmVlSVJYMewGTIgAAADEAAAAAA==")

    /// The second fragment: two seconds of the picture from two seconds in.
    static let secondFragment = decoded(
        "AAAAIHByZnQBAAAYAAAAAYOqfoEAAAAAAAAAAAACvyAAAABkbW9vZgAAABBtZmhkAAAAAAAA"
            + "AAIAAABMdHJhZgAAABR0ZmhkAAIAIAAAAAECAAAAAAAAFHRmZHQBAAAAAAAAAAACvyAAAAAc"
            + "dHJ1bgAAAwEAAAABAAAAbAACvyAAAAAgAAAAKG1kYXQHBwcHBwcHBwcHBwcHBwcHBwcHBwcH"
            + "BwcHBwcHBwcHBwAAABhmcmVlSVJYMd9ALNAAAADEAAAAAA==")

    /// The whole export.
    static var whole: Data { initSegment + firstFragment + secondFragment }

    /// The export as a body that the daemon cut short after its first fragment.
    static var cutShort: Data { initSegment + firstFragment }

    private static func decoded(_ text: String) -> Data {
        Data(base64Encoded: text) ?? Data()
    }
}
