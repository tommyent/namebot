import SwiftUI
import Sparkle

@main
struct NamebotApp: App {
    @Environment(\.openWindow) private var openWindow
    @State private var queue = RenameQueue()
    @State private var matchRow: RenameRow?
    @State private var selection = Set<URL>()
    @State private var pendingReplace: [URL: RowStatus] = [:]
    @State private var showsPreviousCopies = false
    private let updaterController: SPUStandardUpdaterController

    init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        updaterController = SPUStandardUpdaterController(
            startingUpdater: Data(base64Encoded: key)?.count == 32, updaterDelegate: nil, userDriverDelegate: nil
        )
    }

    var body: some Scene {
        Window("Namebot", id: "namebot") {
            RenameView(queue: queue, selection: $selection, pendingReplace: $pendingReplace, matchRow: $matchRow,
                       showsPreviousCopies: $showsPreviousCopies)
                .frame(minWidth: 680, minHeight: 390)
        }
        .defaultSize(width: 900, height: 520)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdates(updater: updaterController.updater)
            }
            CommandGroup(after: .newItem) {
                Group {
                    Button("Add Files or Folders…", systemImage: "plus") { Task { await queue.chooseFiles() } }
                        .keyboardShortcut("o")
                    Divider()
                    RowActions(queue: queue, ids: selection, matchRow: $matchRow, pendingReplace: $pendingReplace, inMenuBar: true)
                    Divider()
                    Button("Preview") { queue.startPreview() }
                        .keyboardShortcut("p", modifiers: [.command, .shift])
                        .disabled(!queue.canPreview)
                    // No shortcut, so a stray keypress can't move files.
                    Button("Rename & Move") { Task { await queue.moveReady() } }
                        .disabled(queue.readyCount == 0)
                    Divider()
                    Button("Previous Copies…") { showsPreviousCopies = true }
                }
                // The window's sheets and alert block its own buttons, but not the menu bar.
                .disabled(queue.activity != nil || matchRow != nil || !pendingReplace.isEmpty || showsPreviousCopies)
            }
            CommandGroup(after: .help) {
                Button("Acknowledgements") { openWindow(id: "acknowledgements") }
            }
        }

        Settings { MatcherSettings() }

        Window("Acknowledgements", id: "acknowledgements") {
            AcknowledgementsView()
                .frame(minWidth: 420, minHeight: 300)
        }
        .defaultSize(width: 680, height: 530)
    }
}

private struct CheckForUpdates: View {
    let updater: SPUUpdater
    @State private var canCheckForUpdates = false

    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!canCheckForUpdates)
            .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheckForUpdates = $0 }
    }
}

private struct AcknowledgementsView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        let file = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt")
        text.string = file.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "The acknowledgement file could not be opened."
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 16, height: 16)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}
}

private extension ToolbarContent {
    /// macOS 26 puts toolbar items on glass; older versions draw none.
    @ToolbarContentBuilder func withoutGlass() -> some ToolbarContent {
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

private struct FileDrop: ViewModifier {
    let isEnabled: Bool
    let add: ([URL]) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.dropDestination(for: URL.self, isEnabled: isEnabled) { urls, _ in add(urls) }
        } else {
            content.dropDestination(for: URL.self) { urls, _ in
                guard isEnabled else { return false }
                add(urls)
                return true
            }
        }
    }
}

/// What the row actions can do for a set of rows.
private struct Picked {
    let rows: [RenameRow]
    let root: URL?

    var keep: Set<URL> { Set(rows.filter(\.status.canKeepBoth).map(\.id)) }
    var replace: [URL: RowStatus] {
        Dictionary(uniqueKeysWithValues: rows.filter(\.status.canReplace).map { ($0.id, $0.status) })
    }
    var skippable: [RenameRow] { rows.filter { $0.skip || $0.target(in: root) != nil } }
    var includes: Bool { !skippable.isEmpty && skippable.allSatisfy(\.skip) }
}

/// The row actions, shared by the selection bar, each row's menu, the right-click menu and the File menu.
private struct RowActions: View {
    let queue: RenameQueue
    let ids: Set<URL>
    @Binding var matchRow: RenameRow?
    @Binding var pendingReplace: [URL: RowStatus]
    /// The menu bar lists every action and dims the ones that don't apply; elsewhere they're left out.
    var inMenuBar = false

    var body: some View {
        let selected = Picked(rows: queue.rows.filter { ids.contains($0.id) }, root: queue.root)
        let single = selected.rows.count == 1 ? selected.rows.first : nil
        let chooses = single.map { $0.selectedMatchID == nil } ?? false
        item(chooses ? "Choose Match…" : "Change Match…", applies: single != nil && selected.root != nil,
             help: "Review alternatives or search by title or IMDb ID") { matchRow = single }
        item("Keep Both", applies: !selected.keep.isEmpty,
             help: "Keep the existing copy and move the selected files in beside it") {
            Task { await queue.keepBoth(selected.keep) }
        }
        item("Replace…", applies: !selected.replace.isEmpty, role: .destructive,
             help: "Move the existing copies into backup folders and put the selected files in their place") {
            pendingReplace = selected.replace
        }
        item(selected.includes ? "Include" : "Skip", applies: !selected.skippable.isEmpty,
             help: selected.includes ? "Include the selected files again" : "Leave the selected files out of Rename & Move") {
            Task { await queue.setSkip(Set(selected.skippable.map(\.id)), to: !selected.includes) }
        }
        item("Remove from List", applies: !selected.rows.isEmpty, help: "Remove the selected files from the list") {
            Task { await queue.remove(Set(selected.rows.map(\.id))) }
        }
    }

    @ViewBuilder
    private func item(_ title: String, applies: Bool, role: ButtonRole? = nil, help: String,
                      action: @escaping () -> Void) -> some View {
        if applies || inMenuBar {
            Button(title, role: role, action: action)
                .help(help)
                .disabled(!applies)
        }
    }
}

struct RenameView: View {
    let queue: RenameQueue
    @Binding var selection: Set<URL>
    @Binding var pendingReplace: [URL: RowStatus]
    @Binding var matchRow: RenameRow?
    @Binding var showsPreviousCopies: Bool

    private func picked(_ ids: Set<URL>) -> Picked {
        Picked(rows: queue.rows.filter { ids.contains($0.id) }, root: queue.root)
    }

    /// SwiftUI's Table empties a multi-selection on a plain click on one of its rows; select the clicked row, as AppKit does.
    private var tableSelection: Binding<Set<URL>> {
        Binding(get: { selection }, set: { new in
            if new.isEmpty, selection.count > 1, let event = NSApp.currentEvent,
               event.type == .leftMouseDown || event.type == .leftMouseUp,
               event.modifierFlags.isDisjoint(with: [.shift, .command, .control]),
               let row = Self.clickedRow(event, rowCount: queue.rows.count),
               selection.contains(queue.rows[row].id) {
                selection = [queue.rows[row].id]
            } else {
                selection = new
            }
        })
    }

    // shortcut: relies on SwiftUI's Table being an NSTableView showing queue.rows in order; if it stops being one,
    // the click clears the selection again.
    private static func clickedRow(_ event: NSEvent, rowCount: Int) -> Int? {
        guard let content = event.window?.contentView else { return nil }
        var view = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        while let v = view, !(v is NSTableView) { view = v.superview }
        // A table not yet reloaded after rows were added or removed would map the click to the wrong row.
        guard let table = view as? NSTableView, table.numberOfRows == rowCount else { return nil }
        let row = table.row(at: table.convert(event.locationInWindow, from: nil))
        return row >= 0 ? row : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            destinationBar
            Divider()
            if queue.rows.isEmpty {
                ContentUnavailableView {
                    Label("Drop media files or folders here", systemImage: "film.stack")
                } actions: {
                    Button("Choose Files or Folders…") { Task { await queue.chooseFiles() } }
                        .disabled(queue.activity != nil)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(queue.rows, selection: tableSelection) {
                    TableColumn("Original file") { row in
                        Text(row.id.lastPathComponent)
                            .lineLimit(2)
                            .help(row.id.path)
                    }
                    .width(min: 155, ideal: 200)

                    TableColumn("Destination") { row in
                        if let target = row.target(in: queue.root) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(target.lastPathComponent).lineLimit(2)
                                Text(target.deletingLastPathComponent().path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            .help(target.path)
                        }
                    }
                    .width(min: 225, ideal: 330)

                    TableColumn("Status") { row in statusCell(row) }
                        .width(min: 230, ideal: 270)
                }
                .contextMenu(forSelectionType: URL.self) { ids in actions(for: ids) }
                .onDeleteCommand {
                    guard queue.activity == nil else { return }
                    let ids = selection
                    Task { await queue.remove(ids) }
                }
            }
            selectionBar
            Divider()
            footer
        }
        .modifier(FileDrop(isEnabled: queue.activity == nil && matchRow == nil && !showsPreviousCopies) { urls in
            Task { await queue.add(urls) }
        })
        .task {
            if !Task.isCancelled { promptForDestination() }
        }
        // Forget rows that were moved or removed (the last one too), so a re-added file isn't preselected.
        .onChange(of: queue.rows.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Files…", systemImage: "plus") { Task { await queue.chooseFiles() } }
                    .labelStyle(.titleAndIcon)
                    .help("Add files or folders")
                    .disabled(queue.activity != nil)
            }
            .withoutGlass()
        }
        .sheet(item: $matchRow) { row in
            MatchPicker(queue: queue, row: row)
        }
        .sheet(isPresented: $showsPreviousCopies) {
            PreviousCopiesSheet(queue: queue)
        }
        .alert(pendingReplace.count > 1 ? "Replace \(pendingReplace.count) existing copies?" : "Replace existing copy?",
               isPresented: Binding(get: { !pendingReplace.isEmpty }, set: { if !$0 { pendingReplace = [:] } }),
               presenting: pendingReplace) { confirmed in
            Button("Cancel", role: .cancel) {}
            Button("Allow Replacement", role: .destructive) { Task { await queue.replace(confirmed) } }
        } message: { confirmed in
            if confirmed.count == 1, let entry = confirmed.first,
               let row = queue.rows.first(where: { $0.id == entry.key }), let target = row.target(in: queue.root) {
                if case let .inLibrary(copy) = entry.value {
                    Text("Rename & Move will move \(copy.url.lastPathComponent) into a backup folder beside it and put \(row.id.lastPathComponent) at:\n\n\(target.path)")
                } else {
                    Text("Rename & Move will save the existing file in a backup folder and put \(row.id.lastPathComponent) in its place.\n\n\(target.path)")
                }
            } else {
                Text("Rename & Move will move the \(confirmed.count) existing copies into backup folders beside them and put the new files in their place.")
            }
        }
    }

    static let testedOS = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
    @State private var showOSWarning = !ProcessInfo.processInfo.isOperatingSystemAtLeast(testedOS)
        && !UserDefaults.standard.bool(forKey: "hideUntestedOSWarning")

    private func promptForDestination() {
        if showOSWarning {
            let warning = NSAlert()
            warning.messageText = "Untested macOS version"
            warning.informativeText = "Namebot has been tested on macOS \(Self.testedOS.majorVersion).\(Self.testedOS.minorVersion). It may still work on this version."
            warning.addButton(withTitle: "OK")
            warning.addButton(withTitle: "Don't Show Again")
            showOSWarning = false
            if warning.runModal() == .alertSecondButtonReturn {
                UserDefaults.standard.set(true, forKey: "hideUntestedOSWarning")
            }
        }
        if queue.root == nil { queue.chooseFolder() }
    }

    private var destinationBar: some View {
        HStack(spacing: 14) {
            Picker("Preset", selection: Binding(get: { queue.preset }, set: selectPreset)) {
                ForEach(Preset.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Divider().frame(height: 20)
            Label(queue.root?.path ?? "No destination folder", systemImage: "folder")
                .lineLimit(1)
                .truncationMode(.head)
                .help(queue.root?.path ?? "Choose where to move files for this preset.")
            Spacer(minLength: 8)
            Button(queue.root == nil ? "Choose Folder…" : "Change Folder…") { queue.chooseFolder() }
                .disabled(queue.isAdding)
        }
        .padding(14)
        .disabled(queue.activity != nil)
    }

    private func selectPreset(_ preset: Preset) {
        guard queue.preset != preset else { return }
        queue.preset = preset
        guard queue.preset == preset, queue.root == nil else { return }
        DispatchQueue.main.async {
            if queue.preset == preset, queue.root == nil { queue.chooseFolder() }
        }
    }

    private func statusCell(_ row: RenameRow) -> some View {
        HStack(spacing: 6) {
            if row.status.isConflict {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            if row.status == .unmatched {
                Button("Choose Match…") { matchRow = row }
                    .help(row.matchMessage ?? "Review alternatives or search by title or IMDb ID.")
                    .disabled(queue.root == nil || queue.activity != nil)
            } else {
                Text(row.status.title)
                    .lineLimit(2)
                    .help(row.status.help)
            }
            Spacer(minLength: 0)
            Menu {
                actions(for: [row.id])
            } label: {
                if row.status.isConflict {
                    Text("Review").accessibilityLabel("Review conflict for \(row.id.lastPathComponent)")
                } else {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel("Actions for \(row.id.lastPathComponent)")
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(queue.activity != nil)
        }
    }

    private func actions(for ids: Set<URL>) -> some View {
        RowActions(queue: queue, ids: ids, matchRow: $matchRow, pendingReplace: $pendingReplace)
            .disabled(queue.activity != nil)
    }

    /// The selected files' actions, under the list while anything is selected.
    @ViewBuilder
    private var selectionBar: some View {
        let selected = picked(selection)
        if !selected.rows.isEmpty {
            let conflicts = selected.rows.count(where: \.status.isConflict)
            Divider()
            HStack(spacing: 16) {
                Text(conflicts == 0 ? "\(selected.rows.count) selected"
                     : "\(selected.rows.count) selected · \(conflicts) \(conflicts == 1 ? "conflict" : "conflicts")")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                actions(for: selection)
            }
            // Plain text in the label color; .borderless draws macOS 26 text grey, so it reads as disabled.
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            let notes = [queue.message, queue.importNote].compactMap { $0 }
            if !notes.isEmpty {
                ScrollView {
                    Text(notes.joined(separator: "\n"))
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
                .defaultScrollAnchor(.top)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let activity = queue.activity {
                    ProgressView().controlSize(.small)
                    Text(activity)
                    if queue.canCancelActivity {
                        Button("Cancel") { queue.cancelActivity() }
                    }
                } else {
                    Text("^[\(queue.rows.count) file](inflect: true) · \(queue.readyCount) ready")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                // ⇧⌘P lives on File › Preview.
                Button("Preview") { queue.startPreview() }
                    .disabled(!queue.canPreview || queue.activity != nil || matchRow != nil)
                Button("Rename & Move") { Task { await queue.moveReady() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(queue.readyCount == 0 || queue.activity != nil)
            }
        }
        .padding(14)
    }
}
