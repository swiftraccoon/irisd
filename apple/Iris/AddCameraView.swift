import IrisKit
import SwiftUI

/// The form that adds a camera to the daemon: the credentials and the device service that a
/// lookup of its streams needs, the two stream URLs, and what the daemon records and listens
/// to. The model holds the rules; this view shows its fields and what its requests say.
///
/// What a request says stays at the foot of the view, outside the fields that scroll: a
/// refusal is in sight wherever the form is scrolled to when the button is pressed.
struct AddCameraView: View {
    @Bindable var form: AddCamera

    var body: some View {
        Form {
            Section {
                if let label = form.deviceLabel {
                    LabeledContent("Found", value: label)
                }
                TextField("User", text: $form.username)
                    .typedAsItIs()
                SecureField("Password", text: $form.password)
                Toggle("HTTPS", isOn: $form.isHttps)
                LabeledContent("ONVIF port") {
                    TextField("ONVIF port", value: $form.port, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .digitsAlone()
                }
                Toggle("Verify the certificate", isOn: $form.verifiesCertificate)
                    .disabled(!form.isHttps)
                Button("Fetch Streams") {
                    Task { await form.lookUp() }
                }
            } header: {
                Text("Camera")
            } footer: {
                Text(passwordNote)
            }
            Section("Streams") {
                TextField("Main stream URL", text: $form.rtspUrl)
                    .typedAsItIs()
                TextField("Sub stream URL", text: $form.subUrl)
                    .typedAsItIs()
                Toggle("Record the main stream", isOn: $form.recordsMain)
                Toggle("Record the sub stream", isOn: $form.recordsSub)
            }
            Section("On the Daemon") {
                TextField("Camera id", text: $form.id)
                    .typedAsItIs()
                TextField("Name", text: $form.name)
                Toggle("Dahua CGI events", isOn: $form.usesDahuaCgi)
                Toggle("ONVIF pull-point events", isOn: $form.usesOnvifPullPoint)
            }
        }
        .disabled(form.isBusy)
        #if os(macOS)
            .formStyle(.grouped)
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            status
        }
        .navigationTitle("Camera")
        .titleInTheBar()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    Task { await form.add() }
                }
                .disabled(form.isBusy)
            }
        }
    }

    /// What the form says of the password, under the fields of the camera.
    private var passwordNote: String {
        let kept = "The password goes to the daemon with the camera, and is kept nowhere here."
        guard form.sendsPasswordUnencrypted else {
            return kept
        }
        return kept + " The daemon is reached over plain HTTP, so the password crosses "
            + "the network unencrypted."
    }

    /// What the requests of the form say: their progress, or a refusal with what to do.
    /// Nothing shows while there is nothing to say.
    @ViewBuilder private var status: some View {
        if case .refused(let refusal) = form.phase {
            VStack(alignment: .leading, spacing: 4) {
                Text(refusal.message)
                Text(refusal.advice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .atTheFoot()
        } else if let words = form.phase.caption {
            HStack(spacing: 8) {
                if form.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(words)
                    .foregroundStyle(.secondary)
            }
            .atTheFoot()
        }
    }
}

extension View {
    /// A field whose text an iPhone neither capitalizes nor corrects: an id, a user, a URL.
    fileprivate func typedAsItIs() -> some View {
        #if os(iOS)
            return self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
            return self
        #endif
    }

    /// A field that an iPhone gives the keyboard of digits.
    fileprivate func digitsAlone() -> some View {
        #if os(iOS)
            return self.keyboardType(.numberPad)
        #else
            return self
        #endif
    }

    /// The bar at the foot of the form that holds what a request says.
    fileprivate func atTheFoot() -> some View {
        self
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
    }
}
