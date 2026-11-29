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
                TextField("https://nvr.example:8443", text: $connection.originText)
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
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
                    Text(refusal.message)
                    Text(refusal.advice)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}
