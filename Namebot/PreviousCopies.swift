import SwiftUI
import UniformTypeIdentifiers

struct PreviousCopiesSheet: View {
    let queue: RenameQueue
    @Environment(\.dismiss) private var dismiss
    @State private var copies: [PreviousCopy]?
    @State private var selection = Set<URL>()
    @State private var choosesLibrary = false
    @State private var confirmation: Confirmation?
    @State private var progress: String?
    @State private var notice: String?
    @State private var trashFailures: [PreviousCopy] = []
    /// Only the newest reload's result is shown, so a slow earlier one can't bring back a deleted row.
    @State private var reloads = 0

    private enum Confirmation {
        case remove([PreviousCopy], permanently: Bool, excluded: Int)
        case restore(PreviousCopyRestore)

        var action: String {
            switch self {
            case .remove(_, false, _): "Move to Trash"
            case .remove(_, true, _): "Delete Permanently"
            case .restore: "Restore"
            }
        }

        var role: ButtonRole? {
            if case .remove = self { return .destructive }
            return nil
        }

        var message: String {
            switch self {
            case let .remove(copies, permanently, excluded):
                let sizes = copies.compactMap(\.size)
                let bytes = sizes.reduce(0, +).formatted(.byteCount(style: .file))
                let size = sizes.count == copies.count ? bytes : "\(bytes) known, some sizes unavailable"
                var text = "\(copyCount(copies.count)) (\(size))."
                if permanently { text += " Permanent deletion can’t be undone." }
                if excluded > 0 { text += " \(copyCount(excluded)) from unfinished replacements or restores will be kept." }
                return text
            case let .restore(plan):
                var text = "Restore to \(plan.copy.original.path)?"
                if let current = plan.current {
                    let date = Date(timeIntervalSince1970: TimeInterval(current.modified))
                        .formatted(date: .abbreviated, time: .shortened)
                    let item = current.isDirectory ? "folder" : "file (\(current.size.formatted(.byteCount(style: .file))))"
                    text += "\n\nThe current \(item), modified \(date), will be saved in Previous Copies."
                }
                return text
            }
        }
    }

    private var selected: [PreviousCopy] { copies?.filter { selection.contains($0.id) } ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Previous Copies").font(.headline)
            list.frame(minHeight: 200)
                .disabled(progress != nil)
            if let progress {
                ProgressView(progress).controlSize(.small)
            } else if let notice {
                HStack {
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !trashFailures.isEmpty {
                        Spacer()
                        Button("Delete Permanently…") {
                            confirmation = .remove(trashFailures, permanently: true, excluded: 0)
                        }
                    }
                }
            }
            HStack {
                Button("Scan Library…") { choosesLibrary = true }
                Spacer()
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(selection.sorted { $0.path < $1.path })
                }
                .disabled(selection.isEmpty)
                Button("Remove Selected…") {
                    let removable = selected.filter { !$0.needsReview }
                    confirmation = .remove(removable, permanently: false, excluded: selected.count - removable.count)
                }
                .disabled(!selected.contains { !$0.needsReview })
                Button("Restore…") {
                    if let copy = selected.first { Task { await prepareRestore(copy) } }
                }
                .disabled(selected.count != 1 || selected.first?.isIncoming != false)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(progress != nil)
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 380)
        .interactiveDismissDisabled(progress != nil)
        .fileImporter(isPresented: $choosesLibrary, allowedContentTypes: [.folder]) { result in
            switch result {
            case let .success(library): Task { await scan(library) }
            case let .failure(error):
                trashFailures = []
                notice = error.localizedDescription
            }
        }
        .fileDialogDefaultDirectory(queue.root)
        .alert(confirmation.map { "\($0.action)?" } ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { confirmed in
            Button(confirmed.action, role: confirmed.role) { Task { await perform(confirmed) } }
            Button("Cancel", role: .cancel) {}
        } message: { confirmed in
            Text(confirmed.message)
        }
        .task { await reload() }
        // Coming back from Finder, show what's left.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if progress == nil { Task { await reload() } }
        }
    }

    @ViewBuilder private var list: some View {
        if let copies, copies.isEmpty {
            ContentUnavailableView("No Previous Copies", systemImage: "tray",
                                   description: Text("Copies replaced with Replace… show up here."))
        } else if let copies {
            Table(copies, selection: $selection) {
                TableColumn("Name") { copy in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(copy.url.lastPathComponent).lineLimit(2)
                        if copy.isIncoming {
                            Text("From an unfinished replacement. It may be the only copy.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else if copy.needsReview {
                            Text("Restore a copy or review it in Finder.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .help(copy.url.path)
                }
                .width(min: 150, ideal: 210)
                TableColumn("Library folder") { copy in
                    Text(copy.library.path).lineLimit(1).truncationMode(.head).help(copy.library.path)
                }
                .width(min: 100, ideal: 140)
                TableColumn("Size") { copy in
                    Text(copy.size.map { $0.formatted(.byteCount(style: .file)) } ?? "—")
                }
                .width(min: 56, ideal: 64)
                TableColumn("Saved") { copy in
                    Text(copy.saved.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "—")
                        .help(copy.saved.map { $0.formatted(date: .complete, time: .shortened) } ?? "")
                }
                .width(min: 90, ideal: 110)
            }
        } else {
            ProgressView("Looking for previous copies…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func reload() async {
        reloads += 1
        let this = reloads
        let found = await queue.previousCopies()
        guard this == reloads else { return }
        copies = found
        selection.formIntersection(found.map(\.id))
    }

    private func scan(_ library: URL) async {
        progress = "Scanning library…"
        trashFailures = []
        defer { progress = nil }
        let accessing = library.startAccessingSecurityScopedResource()
        defer { if accessing { library.stopAccessingSecurityScopedResource() } }
        do {
            notice = try await queue.scanPreviousCopies(in: library) ?? "Library scan complete."
            await reload()
        } catch {
            notice = error.localizedDescription
        }
    }

    private func prepareRestore(_ copy: PreviousCopy) async {
        progress = "Checking original path…"
        trashFailures = []
        notice = nil
        defer { progress = nil }
        do {
            let plan = try await Task.detached { try RenameEngine.prepareRestore(copy) }.value
            confirmation = .restore(plan)
        } catch {
            notice = error.localizedDescription
            await reload()
        }
    }

    private func perform(_ confirmed: Confirmation) async {
        progress = "\(confirmed.action)…"
        trashFailures = []
        defer { progress = nil }
        do {
            switch confirmed {
            case let .restore(plan):
                try await queue.restorePreviousCopy(plan)
                notice = "Restored \(plan.copy.url.lastPathComponent)."
            case let .remove(copies, permanently, _):
                let failures = try await queue.removePreviousCopies(copies, permanently: permanently)
                let completed = copies.count - failures.count
                let summary = permanently ? "Deleted \(copyCount(completed))." : "Moved \(copyCount(completed)) to Trash."
                trashFailures = failures.filter(\.canDeletePermanently).map(\.copy)
                notice = failures.first.map {
                    "\(summary) Couldn’t remove \(copyCount(failures.count)). \($0.copy.url.lastPathComponent): \($0.message)"
                } ?? summary
            }
        } catch {
            notice = error.localizedDescription
        }
        await reload()
        let remaining = Set(copies?.map(\.id) ?? [])
        trashFailures.removeAll { !remaining.contains($0.id) }
    }
}

private func copyCount(_ count: Int) -> String {
    "\(count) \(count == 1 ? "copy" : "copies")"
}
