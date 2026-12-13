import IrisFFI
import IrisKit
import SwiftUI

/// The sheet that arranges the cameras of one daemon: the order of the tiles of the grid,
/// and the groups. Each change applies as it is made and is kept on the device, so the
/// sheet has a way to close and none to cancel. The grid holds the rules; this view shows
/// its rows and hands it each change.
///
/// A name that the grid refuses stays in its field, under the reason in red. The reason
/// goes as the name is changed.
struct ArrangeView: View {
    let grid: LiveGrid
    let close: () -> Void

    /// The group whose editor is open.
    @State private var editing: UUID?
    /// The name typed for a group to add.
    @State private var name = ""
    /// Why the grid refused the name that was typed last.
    @State private var refusal: CameraLayout.NameRefusal?
    /// Whether the field of the name of a group to add has the focus, and with it the
    /// keyboard of an iPhone.
    @FocusState private var isNaming: Bool

    /// The identity of the row of the field in the list, which the list scrolls to.
    private static let field = "field"

    /// Makes the sheet over `grid`, which `close` closes. The sheet opens at the editor of
    /// the group `opening`, or at its lists for none.
    init(grid: LiveGrid, opening: UUID? = nil, close: @escaping () -> Void) {
        self.grid = grid
        self.close = close
        _editing = State(initialValue: opening)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    Section {
                        ForEach(grid.cameras, id: \.id) { camera in
                            Text(camera.name)
                        }
                        .onMove { grid.moveCameras(fromOffsets: $0, toOffset: $1) }
                    } header: {
                        Text("Order")
                    } footer: {
                        Text("The tiles of the grid stand in this order." + dragHint)
                    }
                    Section {
                        ForEach(grid.groups) { group in
                            GroupRow(group: group) {
                                editing = group.id
                            }
                        }
                        .onMove { grid.moveGroups(fromOffsets: $0, toOffset: $1) }
                        // The reason stands over the field, where no keyboard covers it.
                        if let refusal {
                            Text(refusal.message)
                                .foregroundStyle(.red)
                        }
                        HStack {
                            TextField("New Group", text: $name)
                                .focused($isNaming)
                                .autocorrectionDisabled()
                                .onSubmit(add)
                            Button(action: add) {
                                Text("Add")
                                    .sizedForATouch()
                            }
                            .buttonStyle(.borderless)
                        }
                        .id(Self.field)
                    } header: {
                        Text("Groups")
                    }
                }
                #if os(iOS)
                    // The list is edited for as long as it is shown, so the handles that move
                    // a row are there without a tap on an Edit button.
                    .environment(\.editMode, .constant(.active))
                    .scrollDismissesKeyboard(.interactively)
                #endif
                .onChange(of: name) { refusal = nil }
                .onChange(of: refusal) {
                    guard refusal != nil else {
                        return
                    }
                    // The row of the reason pushes the field down, under a keyboard that is
                    // up. The list brings the field back over it once the row is laid out.
                    Task { @MainActor in
                        withAnimation { scroll.scrollTo(Self.field, anchor: .bottom) }
                    }
                }
                .navigationTitle("Arrange")
                .titleInTheBar()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: close)
                    }
                }
                .navigationDestination(
                    isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })
                ) {
                    if let editing {
                        GroupEditor(grid: grid, id: editing, close: close) {
                            self.editing = nil
                        }
                    }
                }
            }
        }
        #if os(macOS)
            // The sheet of a Mac takes its least height, and hangs below a window that is
            // shorter. This height shows a short order, a few groups, and the field of a
            // group to add without a scroll, and a longer list scrolls.
            .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    /// Adds a group under the name that was typed and opens its editor, where its cameras
    /// are picked. The field gives up the focus then, so no keyboard stands over the groups
    /// when the editor is left. A name that the grid refuses stays in the field, under the
    /// reason.
    private func add() {
        do {
            editing = try grid.addGroup(named: name)
            name = ""
            refusal = nil
            isNaming = false
        } catch {
            refusal = error
        }
    }
}

/// The row of one group in the sheet: its name, the count of the cameras it shows, and the
/// button that opens its editor. The row itself takes no tap, so that it can be dragged to
/// another place on a Mac, and since a list that is edited passes no tap of a row on an
/// iPhone.
private struct GroupRow: View {
    let group: LiveGrid.ListedGroup
    let edit: () -> Void

    var body: some View {
        HStack {
            Text(group.name)
            Spacer()
            Text(cameraCount(group.count))
                .foregroundStyle(.secondary)
            Button(action: edit) {
                Label("Edit \(group.name)", systemImage: "info.circle")
                    .labelStyle(.iconOnly)
                    .sizedForATouch()
            }
            .buttonStyle(.borderless)
            .help("Edit \(group.name)")
        }
    }
}

/// A row of the order of a group: one camera, under an identity that tells the row from
/// the switch of that camera in the same list.
private struct OrderRow: Identifiable {
    let camera: Camera

    var id: String { "order." + camera.id }
}

#if os(macOS)
    /// What tells a person at a Mac how a row moves, where a list shows no handle.
    private let dragHint = " Drag a row to move it."
#else
    /// A list of an iPhone shows the handle that moves a row, and needs no words for it.
    private let dragHint = ""
#endif

/// The count of the cameras of a group, in words.
func cameraCount(_ count: Int) -> String {
    count == 1 ? "1 camera" : "\(count) cameras"
}

/// The editor of one group: its name, the order of its cameras, the cameras that it holds,
/// and its removal. Each change applies as it is made.
///
/// A name is given by the return key or by the row under the field. A name that is typed
/// and not given is given as the editor is left, by any way out. A name that the grid
/// refuses then is dropped, and the group keeps the name it had.
///
/// The editor is one list, which is edited for as long as it is shown on an iPhone, as the
/// list of the sheet is. So each button of a row is borderless: a list that is edited passes
/// no tap of a row there, and a control inside a row takes its own. The label of such a
/// button fills its row, so the row answers a touch anywhere across it.
///
/// The bar of the editor closes the whole sheet, and the back control of the system leads to
/// the lists of the sheet, on a Mac as on an iPhone.
private struct GroupEditor: View {
    let grid: LiveGrid
    /// The identity of the group.
    let id: UUID
    /// Closes the sheet.
    let close: () -> Void
    /// Leaves the editor for the lists of the sheet.
    let leave: () -> Void

    /// The text of the name field.
    @State private var name = ""
    /// Why the grid refused the name that was typed last.
    @State private var refusal: CameraLayout.NameRefusal?
    /// Whether the question before a removal is open.
    @State private var confirming = false

    /// The name of the group as the layout holds it.
    private var kept: String {
        grid.layout.group(id)?.name ?? ""
    }

    /// The cameras that the group shows, in the order of the group.
    private var members: [Camera] {
        grid.cameras(in: id)
    }

    var body: some View {
        List {
            Section {
                // The reason stands over the field, where no keyboard covers it.
                if let refusal {
                    Text(refusal.message)
                        .foregroundStyle(.red)
                }
                TextField("Name", text: $name)
                    .autocorrectionDisabled()
                    .onSubmit(rename)
                if name != kept {
                    Button(action: rename) {
                        Text("Rename")
                            .acrossTheRow()
                    }
                    .buttonStyle(.borderless)
                }
            } header: {
                Text("Name")
            }
            // One camera has no order to give.
            if members.count > 1 {
                Section {
                    // The rows of the order and the switches under them show the same
                    // cameras. A list draws two rows of one identity as one kind of row,
                    // so a row of the order has an identity that no switch has.
                    ForEach(members.map(OrderRow.init)) { row in
                        Text(row.camera.name)
                    }
                    .onMove { grid.moveCameras(in: id, fromOffsets: $0, toOffset: $1) }
                } header: {
                    Text("Order")
                } footer: {
                    Text("The group shows its cameras in this order." + dragHint)
                }
            }
            Section("Cameras") {
                ForEach(grid.cameras, id: \.id) { camera in
                    Toggle(
                        camera.name,
                        isOn: Binding(
                            get: { grid.layout.isMember(camera.id, of: id) },
                            set: { isMember in
                                if isMember {
                                    grid.put(camera.id, in: id)
                                } else {
                                    grid.take(camera.id, from: id)
                                }
                            }))
                }
            }
            Section {
                Button(role: .destructive) {
                    confirming = true
                } label: {
                    Label {
                        Text("Delete Group")
                    } icon: {
                        // The picture is red as the words are.
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                    .foregroundStyle(.red)
                    .acrossTheRow()
                }
                .buttonStyle(.borderless)
            }
        }
        #if os(iOS)
            // The edit mode of the sheet is set on its own list, and this is another. So
            // the editor sets its own, and the handles that move a row are there at once.
            .environment(\.editMode, .constant(.active))
            .scrollDismissesKeyboard(.interactively)
        #else
            // A sheet of a Mac that pushes a list no taller than its room gives the list the
            // height of its bar twice. It is the inset of the scroll view, and it is added
            // to the first row, which leaves an empty band under the first header. A list
            // that stops short of the top edge is laid out under the bar and is given neither.
            .padding(.top, 1)
        #endif
        .onChange(of: name) { refusal = nil }
        .navigationTitle(kept)
        .titleInTheBar()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close)
            }
        }
        .onAppear { name = kept }
        .onDisappear(perform: keep)
        .confirmationDialog(
            "Delete \(kept)?", isPresented: $confirming, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                grid.removeGroup(id)
                leave()
            }
        } message: {
            Text("Its cameras stay in the grid and in the other groups.")
        }
    }

    /// Names the group as the field says. A name that the grid refuses stays in the field,
    /// under the reason.
    private func rename() {
        do {
            try grid.renameGroup(id, to: name)
            name = kept
            refusal = nil
        } catch {
            refusal = error
        }
    }

    /// Names the group as the field says, as the editor is left. A name that the grid
    /// refuses is dropped, and a group that was removed is not named.
    private func keep() {
        guard grid.layout.group(id) != nil, name != kept else {
            return
        }
        try? grid.renameGroup(id, to: name)
    }
}

#if os(iOS)
    /// How far the area of a touch reaches into the margin over a row and under it.
    private let touchReach: CGFloat = 11
#else
    /// A click reaches into no margin of a row: a pointer needs no more than the label.
    private let touchReach: CGFloat = 0
#endif

extension View {
    /// Makes the label of a button take a touch across its row, with its words at the
    /// leading edge. A borderless button takes a touch on its label alone.
    fileprivate func acrossTheRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
    }

    /// Gives the label of a button in a row the area of `touchArea()`: on an iPhone, a
    /// square of `touchSide` points at least. The picture or the words of the label keep
    /// their size. The square reaches into the margins of its row, so the row is no taller
    /// than one without a button.
    fileprivate func sizedForATouch() -> some View {
        touchArea()
            .padding(.vertical, -touchReach)
    }
}
