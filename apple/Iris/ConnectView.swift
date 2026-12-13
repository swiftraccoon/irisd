import IrisKit
import SwiftUI

/// The form that takes the origin of the daemon and its bearer, with the refusal of the last
/// attempt under it.
struct ConnectView: View {
    @Bindable var connection: Connection
    let refusal: Refusal?

    /// The bearer as typed. It is emptied when an attempt starts, so the view keeps no token.
    @State private var bearer = ""

    var body: some View {
        Form {
            Section("Daemon") {
                // The example is the prompt of the field, in its own words: a title that is
                // a URL is drawn as a link, and as the label of the row on a Mac.
                TextField(
                    "Origin", text: $connection.originText,
                    prompt: Text(verbatim: "https://nvr.example:8443")
                )
                .typedAsItIs()
                #if os(iOS)
                    .keyboardType(.URL)
                #endif
                SecureField("Bearer token", text: $bearer)
                Button("Connect") {
                    let typed = bearer
                    bearer = ""
                    Task { await connection.connect(bearerText: typed) }
                }
            }
            if let refusal {
                Section {
                    RefusalWords(refusal: refusal)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// What a refusal says: what was refused, and fainter under it, what to do about it. The
/// two are two views. So a form gives each a row, and a stack sets one over the other at
/// the spacing that it is made with.
struct RefusalWords: View {
    let refusal: Refusal

    var body: some View {
        Text(refusal.message)
        Text(refusal.advice)
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}
