import IrisFFI
import IrisKit
import SwiftUI

/// The way to add a camera: a search for the cameras that the daemon finds on its network,
/// and the form that adds the one a person picks. A camera that no search finds is added by
/// its stream URL, which the form takes as typed.
struct DiscoveryView: View {
    let connection: Connection
    let discovery: Discovery
    let close: () -> Void

    /// The form of the camera that was picked, while it is open.
    @State private var form: AddCamera?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    found
                } header: {
                    Text("Cameras on the Network")
                }
                Section {
                    Button("Type a Stream URL", systemImage: "keyboard") {
                        form = connection.addCamera()
                    }
                }
            }
            .navigationTitle("Add a Camera")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: close)
                }
                ToolbarItem {
                    Button("Search Again") {
                        Task { await discovery.search() }
                    }
                    .disabled(discovery.phase == .searching)
                }
            }
            .navigationDestination(
                isPresented: Binding(get: { form != nil }, set: { if !$0 { form = nil } })
            ) {
                if let form {
                    AddCameraView(form: form)
                }
            }
        }
        .task { await discovery.search() }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    /// What the search shows: its wait, the cameras that answered, or its refusal.
    @ViewBuilder private var found: some View {
        switch discovery.phase {
        case .idle, .searching:
            ProgressView("Searching")
        case .found(let devices) where devices.isEmpty:
            Text("No camera answered.")
                .foregroundStyle(.secondary)
        case .found(let devices):
            ForEach(devices, id: \.endpoint) { device in
                Button {
                    form = connection.addCamera(picking: device)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(deviceLabel(device: device))
                        if let hardware = device.hardware, device.name != nil {
                            Text(hardware)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        case .refused(let refusal):
            VStack(alignment: .leading, spacing: 4) {
                Text(refusal.message)
                Text(refusal.advice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
