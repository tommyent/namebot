import AppKit
import Foundation
import Observation

enum RowStatus: Equatable {
    case queued, unmatched, ready, sameFile, duplicate, skipped, replacing
    case existing(FileStamp)
    case inLibrary(LibraryCopy)
    case blocked(String)

    var title: String {
        switch self {
        case .queued: "Waiting for preview"
        case .unmatched: "No match"
        case .ready: "Ready"
        case .sameFile: "Already in place"
        case .duplicate: "Same destination as another file"
        case .skipped: "Skipped"
        case .replacing: "Replace confirmed"
        case let .existing(file): file.isFile ? "File already exists" : "Destination is occupied"
        case let .inLibrary(copy): "Already in library: \(copy.url.lastPathComponent)"
        case let .blocked(reason): reason
        }
    }

    var help: String {
        guard case let .inLibrary(copy) = self else { return title }
        return "Already in library: \(copy.url.path)"
            + (copy.holdsQueuedFile ? "\nIt can't be replaced while another file in the list is inside it." : "")
    }

    var canMove: Bool { self == .ready || self == .replacing }

    var isInLibrary: Bool {
        if case .inLibrary = self { true } else { false }
    }

    var canKeepBoth: Bool {
        switch self {
        case .existing, .duplicate, .inLibrary: true
        default: false
        }
    }

    var canReplace: Bool {
        switch self {
        case let .existing(file): file.isFile
        case let .inLibrary(copy): !copy.holdsQueuedFile
        default: false
        }
    }

    var isConflict: Bool {
        switch self {
        case .duplicate, .existing, .inLibrary, .blocked: true
        default: false
        }
    }
}

struct RenameRow: Identifiable, Sendable {
    let id: URL
    let sourceCaseSensitive: Bool
    var path: String?
    var matches: [MediaMatch] = []
    var suggestedMatchID: UInt64?
    var hasCompletedPickerLookup = false
    var selectedMatchID: UInt64?
    var matchMessage: String?
    var alternate: URL?
    var sourceStamp: FileStamp?
    var replacement: FileStamp?
    var retire: LibraryCopy?
    var keepCopies = false
    var skip = false
    var status: RowStatus = .queued

    init(id: URL, sourceCaseSensitive: Bool = false) {
        self.id = id
        self.sourceCaseSensitive = sourceCaseSensitive
    }

    func target(in root: URL?) -> URL? {
        guard let root else { return nil }
        return alternate ?? path.map { root.appending(path: $0) }
    }

    var needsMatchReview: Bool {
        !skip && selectedMatchID == nil && (status == .queued || status == .unmatched)
    }

    var needsPickerLookup: Bool {
        needsMatchReview && matches.isEmpty && !hasCompletedPickerLookup
    }
}

struct MatchReview {
    let rows: [RenameRow]
    private(set) var index = 0
    private var lastShowID: UInt64?

    init(startingAt row: RenameRow, in queue: [RenameRow]) {
        guard row.needsMatchReview, let start = queue.firstIndex(where: { $0.id == row.id }) else {
            rows = [row]
            return
        }
        rows = [row] + (queue.dropFirst(start + 1) + queue[..<start]).filter(\.needsMatchReview)
    }

    var row: RenameRow { rows[index] }
    var hasNext: Bool { index + 1 < rows.count }

    mutating func advance(confirmedID: UInt64?) {
        if let confirmedID { lastShowID = confirmedID }
        index += 1
    }

    func selection(in matches: [MediaMatch], preset: Preset, suggestedID: UInt64? = nil) -> UInt64? {
        if preset == .episodes, let lastShowID, matches.contains(where: { $0.id == lastShowID }) {
            return lastShowID
        }
        if let suggestedID, matches.contains(where: { $0.id == suggestedID }) {
            return suggestedID
        }
        return matches.count == 1 ? matches[0].id : nil
    }
}

@MainActor @Observable
final class RenameQueue {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    private var pendingAdds: [UUID: Task<Void, Never>] = [:]
    /// Files are still being added (a folder scan can take a while); the destination can't change meanwhile.
    var isAdding: Bool { !pendingAdds.isEmpty }
    @ObservationIgnored private var previewFormat: String?
    private(set) var rows: [RenameRow] = []
    /// Each preset keeps its own destination folder.
    private var roots: [Preset: URL]
    var root: URL? { roots[preset] }
    private(set) var activity: String?
    private(set) var message: String?
    /// What the last add left out, kept apart so a drop never hides a preview or move message.
    private(set) var importNote: String?
    private var batchMatchWarning: String?
    private(set) var canCancelActivity = false
    private var storedPreset: Preset = .movies
    var preset: Preset {
        get { storedPreset }
        set {
            guard activity == nil, newValue != storedPreset else { return }
            storedPreset = newValue
            clearPreview()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        roots = Dictionary(uniqueKeysWithValues: Preset.allCases.compactMap { preset in
            Self.savedRoot(for: preset, in: defaults).map { (preset, $0) }
        })
    }

    private static func savedRoot(for preset: Preset, in defaults: UserDefaults) -> URL? {
        guard let rawPath = defaults.string(forKey: preset.destinationKey),
              rawPath.hasPrefix("/"), !rawPath.contains("\0"), !rawPath.contains(where: \.isNewline) else { return nil }
        let candidate = URL(filePath: rawPath, directoryHint: .isDirectory)
        if let resolved = try? RenameEngine.physicalDirectory(candidate),
           (try? FileStamp.read(resolved)?.isDirectory) == true {
            return resolved
        }
        return candidate
    }

    var canPreview: Bool { root != nil && !rows.isEmpty }
    var readyCount: Int { root == nil ? 0 : rows.count(where: \.status.canMove) }

    private var namingFormat: String { preset.format(in: defaults) }

    func chooseFiles() async {
        guard activity == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK { await add(panel.urls) }
    }

    func chooseFolder() {
        guard activity == nil, !isAdding else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = root
        panel.message = "Choose the destination folder for \(preset.rawValue)."
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let folder = panel.url {
            do {
                try setDestination(folder)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func setDestination(_ folder: URL) throws {
        // A pending add checks dropped folders against the destinations it started with.
        guard activity == nil, !isAdding else {
            throw RenameIssue("Wait for the current operation to finish before changing the destination.")
        }
        let destination = try RenameEngine.physicalDirectory(folder)
        guard try FileStamp.read(destination)?.isDirectory == true else {
            throw RenameIssue("Choose a destination folder.")
        }
        guard root?.path != destination.path else { return }
        defaults.set(destination.path, forKey: preset.destinationKey)
        roots[preset] = destination
        clearPreview()
    }

    func add(_ urls: [URL]) async {
        guard activity == nil else { return }
        let destinations = Array(roots.values)
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            let outcome = await Task.detached { () -> (resolved: [(url: URL, caseSensitive: Bool)], rejected: Int,
                                                       skipped: Int, heldDestination: Bool) in
                var volumeCaseCache: [String: Bool] = [:]
                func caseSensitive(for url: URL) -> Bool {
                    let parent = url.deletingLastPathComponent()
                    if let cached = volumeCaseCache[parent.path] { return cached }
                    let value = RenameEngine.volumeCaseSensitive(parent)
                    volumeCaseCache[parent.path] = value
                    return value
                }
                var resolved: [(URL, Bool)] = []
                var rejected = 0
                var skipped = 0
                var heldDestination = false
                // The video and subtitle formats Namebot adds. Anything else (archives, artwork, music, Thumbs.db)
                // the matcher would rename by name. No .vob: DVD folders hold VTS_01_1.VOB pieces that must keep their names.
                let media = RenameEngine.videoExtensions.union(["3gp", "mts", "ogv", "ass", "idx", "srt", "ssa", "sub", "vtt"])
                func addFile(_ url: URL, fromFolder: Bool = false) {
                    let isMedia = media.contains(url.pathExtension.lowercased())
                    // A picked item is validated first, so a web link is reported as not added rather than skipped.
                    if fromFolder, !isMedia {
                        skipped += 1
                        return
                    }
                    guard let source = try? RenameEngine.physicalRegularFile(url) else {
                        rejected += 1
                        return
                    }
                    guard isMedia else {
                        skipped += 1
                        return
                    }
                    resolved.append((source, caseSensitive(for: source)))
                }
                func holdsDestination(_ url: URL) -> Bool {
                    guard let folder = try? RenameEngine.physicalDirectory(url) else { return false }
                    let caseSensitive = RenameEngine.volumeCaseSensitive(folder)
                    let key = RenameEngine.collisionKey(folder, caseSensitive: caseSensitive)
                    let prefix = key.hasSuffix("/") ? key : key + "/"
                    return destinations.contains {
                        // Resolve now: a destination that was offline at launch keeps its unresolved path.
                        let live = (try? RenameEngine.physicalDirectory($0)) ?? $0
                        let destination = RenameEngine.collisionKey(live, caseSensitive: caseSensitive)
                        return destination == key || destination.hasPrefix(prefix)
                    }
                }
                func addFolder(_ url: URL) {
                    if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                        skipped += 1
                        return
                    }
                    if holdsDestination(url) {
                        heldDestination = true
                        return
                    }
                    guard let enumerator = FileManager.default.enumerator(
                        at: url, includingPropertiesForKeys: [.isRegularFileKey],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in
                            rejected += 1
                            return true
                        }
                    ) else {
                        rejected += 1
                        return
                    }
                    var files: [URL] = []
                    for case let file as URL in enumerator
                    where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        files.append(file)
                    }
                    // The file system lists in no useful order; sort so episodes and seasons queue in order.
                    files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                    for file in files { addFile(file, fromFolder: true) }
                }
                for url in urls {
                    if url.isFileURL, !url.path.contains("\0"), !url.path.contains(where: \.isNewline),
                       (try? FileStamp.read(url)?.isDirectory) == true {
                        addFolder(url)
                    } else {
                        addFile(url)
                    }
                }
                return (resolved, rejected, skipped, heldDestination)
            }.value

            guard let self else { return }
            defer { self.pendingAdds.removeValue(forKey: token) }
            var known = Set(self.rows.map { RenameEngine.collisionKey($0.id, caseSensitive: $0.sourceCaseSensitive) })
            var appended = false
            for item in outcome.resolved {
                let key = RenameEngine.collisionKey(item.url, caseSensitive: item.caseSensitive)
                if known.insert(key).inserted {
                    self.rows.append(RenameRow(id: item.url, sourceCaseSensitive: item.caseSensitive))
                    appended = true
                }
            }
            if appended { self.clearPreview() }
            var notes: [String] = []
            if outcome.heldDestination {
                notes.append("A folder that is or contains a destination folder can't be added. Choose a folder that doesn't contain one.")
            }
            if outcome.rejected > 0 {
                let noun = outcome.rejected == 1 ? "item" : "items"
                notes.append("\(outcome.rejected) \(noun) could not be added. Choose readable folders or regular files with single-line names.")
            }
            if outcome.resolved.isEmpty, notes.isEmpty, !urls.isEmpty {
                let noun = outcome.skipped == 1 ? "item was" : "items were"
                notes.append(outcome.skipped > 0
                    ? "No video or subtitle files to add. \(outcome.skipped) \(noun) skipped."
                    : "No video or subtitle files to add.")
            }
            self.importNote = notes.isEmpty ? nil : notes.joined(separator: "\n")
        }
        pendingAdds[token] = task
        await task.value
    }

    private func drainPendingAdds() async {
        while !pendingAdds.isEmpty {
            let tasks = Array(pendingAdds.values)
            for task in tasks { await task.value }
        }
    }

    func remove(_ id: URL) async { await remove([id]) }

    func remove(_ ids: Set<URL>) async {
        guard activity == nil else { return }
        let before = rows.count
        rows.removeAll { ids.contains($0.id) }
        guard rows.count != before else { return }
        revision += 1
        await refresh()
    }

    func startPreview(executable: URL? = nil, timeout: Duration = .seconds(120)) {
        guard activity == nil, previewTask == nil, canPreview else { return }
        previewTask = Task { [weak self] in
            defer { self?.previewTask = nil }
            await self?.preview(executable: executable, timeout: timeout)
        }
    }

    func cancelActivity() {
        previewTask?.cancel()
    }

    func preview(executable: URL? = nil, timeout: Duration = .seconds(120)) async {
        guard activity == nil, root != nil else { return }
        activity = "Finding matches…"
        canCancelActivity = true
        defer {
            activity = nil
            canCancelActivity = false
            previewTask = nil
        }
        await drainPendingAdds()
        guard !rows.isEmpty else { return }
        clearPreview()
        let snapshotRevision = revision
        let sources = rows.map(\.id)
        let preset = preset
        let format = namingFormat
        do {
            let result = try await RenameEngine.preview(sources, preset: preset, format: format,
                                                        executable: executable, timeout: timeout)
            guard revision == snapshotRevision else { return }
            previewFormat = format
            batchMatchWarning = result.batchWarning
            for index in rows.indices {
                let match = result.rows[rows[index].id]
                if match == nil && result.batchWarning != nil { continue }
                let path = match?.validatedPath
                rows[index].path = path
                rows[index].matches = match?.matches ?? []
                rows[index].selectedMatchID = path == nil ? nil : match?.selectedId
                rows[index].matchMessage = match?.previewMessage
                if path == nil && !rows[index].skip { rows[index].status = .unmatched }
            }
            revision += 1
            await refresh()
            message = matchDetails
        } catch is CancellationError {
            message = "Preview cancelled."
        } catch {
            message = error.localizedDescription
        }
    }

    func searchMatches(for source: URL, query: String?, executable: URL? = nil) async throws -> MatcherReply.Row {
        guard activity == nil else { throw RenameIssue("Wait for the current Namebot operation to finish.") }
        guard rows.contains(where: { $0.id == source }) else {
            throw RenameIssue("This file is no longer available in the queue.")
        }
        activity = "Searching for matches…"
        defer { activity = nil }
        var request = MatcherRequest(query == nil ? .preview : .search, preset: preset, sources: [source])
        if query == nil { request.format = previewFormat ?? namingFormat }
        request.query = query
        let reply = try await RenameEngine.match(request, executable: executable)
        guard let result = reply.results(for: [source])[source] else {
            throw RenameIssue("The matcher did not return a result for this file.")
        }
        if query != nil, let message = result.message { throw RenameIssue(message) }
        return result
    }

    func skipMatchForNow(_ source: URL, lookup: MatcherReply.Row?) {
        guard let index = rows.firstIndex(where: { $0.id == source }), rows[index].needsMatchReview else { return }
        let previousDetails = matchDetails
        if let lookup, lookup.source == source.path {
            rows[index].matches = lookup.matches
            rows[index].suggestedMatchID = lookup.suggestedMatchID
            rows[index].matchMessage = lookup.reviewMessage
            rows[index].hasCompletedPickerLookup = lookup.previewMessage == nil || !lookup.matches.isEmpty
        }
        rows[index].status = .unmatched
        if message == previousDetails { message = matchDetails }
        revision += 1
    }

    func chooseMatch(_ id: UInt64, for source: URL, candidates: [MediaMatch],
                     season: UInt16?, episode: UInt16?, executable: URL? = nil) async throws {
        guard activity == nil else { throw RenameIssue("Wait for the current Namebot operation to finish.") }
        guard root != nil else { throw RenameIssue("Choose a destination folder before choosing a match.") }
        activity = "Checking selected match…"
        defer { activity = nil }
        await drainPendingAdds()
        guard rows.contains(where: { $0.id == source }) else {
            throw RenameIssue("This file is no longer available in the queue.")
        }

        var request = MatcherRequest(.select, preset: preset, sources: [source])
        let format = previewFormat ?? namingFormat
        request.format = format
        request.id = id
        request.season = season
        request.episode = episode
        let reply = try await RenameEngine.match(request, executable: executable)
        let result = reply.results(for: [source])[source]
        guard let result, let path = result.validatedPath, result.selectedId == id else {
            throw RenameIssue(result?.message ?? "This match did not produce a valid destination.")
        }
        guard let index = rows.firstIndex(where: { $0.id == source }) else {
            throw RenameIssue("This file is no longer available in the queue.")
        }

        let previousDetails = matchDetails
        let selected = result.matches.first(where: { $0.id == id }) ?? candidates.first(where: { $0.id == id })
        var matches = candidates.filter { $0.id != id }
        if let selected { matches.insert(selected, at: 0) }
        rows[index].matches = matches
        rows[index].selectedMatchID = id
        rows[index].matchMessage = nil
        rows[index].path = path
        rows[index].alternate = nil
        rows[index].replacement = nil
        rows[index].retire = nil
        rows[index].keepCopies = false
        previewFormat = format
        if message == previousDetails { message = matchDetails }
        revision += 1
        await refresh()
    }

    func skip(_ id: URL) async {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        await setSkip([id], to: !row.skip)
    }

    func setSkip(_ ids: Set<URL>, to skip: Bool) async {
        guard activity == nil else { return }
        var changed = false
        for index in rows.indices where ids.contains(rows[index].id) && rows[index].skip != skip {
            rows[index].skip = skip
            if rows[index].path == nil {
                if skip {
                    rows[index].status = .skipped
                } else if !rows[index].matches.isEmpty || rows[index].matchMessage != nil {
                    rows[index].status = .unmatched
                } else {
                    rows[index].status = .queued
                }
            }
            rows[index].replacement = nil
            rows[index].retire = nil
            changed = true
        }
        guard changed else { return }
        revision += 1
        await refresh()
    }

    func keepBoth(_ id: URL) async { await keepBoth([id]) }

    /// A row whose movie is already in the library keeps that copy and goes in beside it.
    /// Every other row gets a numbered name, except a duplicate whose name the others have already given up.
    func keepBoth(_ ids: Set<URL>) async {
        guard activity == nil, let snapshotRoot = root else { return }
        // A Keep Both chosen before a later preview must not renumber a row that no longer conflicts.
        let picked = rows.filter { ids.contains($0.id) && $0.status.canKeepBoth }
        guard !picked.isEmpty else { return }
        let snapshotRevision = revision
        let current = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.target(in: snapshotRoot).map { (row.id, $0) } })
        do {
            let alternates = try await Task.detached { () -> [URL: URL] in
                let caseSensitive = RenameEngine.volumeCaseSensitive(snapshotRoot)
                func key(_ url: URL) -> String { RenameEngine.collisionKey(url, caseSensitive: caseSensitive) }
                var targets = current
                var alternates: [URL: URL] = [:]
                for row in picked where !row.status.isInLibrary {
                    guard let base = row.path.map({ snapshotRoot.appending(path: $0) }) ?? row.target(in: snapshotRoot) else { continue }
                    // The last duplicate keeps the plain name, unless something already sits there.
                    if row.status == .duplicate,
                       !targets.contains(where: { $0.key != row.id && key($0.value) == key(base) }),
                       (try? FileStamp.read(base) == nil) == true { continue }
                    let alternate = try RenameEngine.keepBoth(base, reserved: Set(targets.values.map(key)),
                                                              caseSensitive: caseSensitive)
                    targets[row.id] = alternate
                    alternates[row.id] = alternate
                }
                return alternates
            }.value
            guard revision == snapshotRevision, activity == nil else { return }
            for index in rows.indices where ids.contains(rows[index].id) {
                let alternate = alternates[rows[index].id]
                guard alternate != nil || rows[index].status.canKeepBoth else { continue }
                if let alternate { rows[index].alternate = alternate }
                rows[index].replacement = nil
                // Keeping both is an explicit choice, so the same-movie check stops asking.
                rows[index].keepCopies = true
                rows[index].retire = nil
            }
            message = nil
            revision += 1
            await refresh()
        } catch {
            guard revision == snapshotRevision, activity == nil else { return }
            message = error.localizedDescription
        }
    }

    /// Confirms Replace for rows whose status is still what the person saw when they confirmed.
    func replace(_ confirmed: [URL: RowStatus]) async {
        guard activity == nil else { return }
        var changed = false
        for index in rows.indices {
            guard let seen = confirmed[rows[index].id], rows[index].status == seen else { continue }
            switch seen {
            case let .existing(file) where file.isFile: rows[index].replacement = file
            case let .inLibrary(copy) where !copy.holdsQueuedFile: rows[index].retire = copy
            default: continue
            }
            changed = true
        }
        guard changed else { return }
        revision += 1
        await refresh()
    }

    func moveReady() async {
        guard activity == nil else { return }
        guard let root else {
            message = "Choose a destination folder before moving files."
            return
        }
        activity = "Checking files…"
        defer { activity = nil }
        await drainPendingAdds()
        if let previewFormat, previewFormat != namingFormat {
            clearPreview()
            message = "The naming format changed. Preview again before moving files."
            return
        }
        await refresh()
        let batch = rows.filter(\.status.canMove)
        guard !batch.isEmpty else {
            message = "No files are ready to move. Review the highlighted rows."
            return
        }
        let snapshotRevision = revision
        activity = "Moving \(batch.count) \(batch.count == 1 ? "file" : "files")…"
        let result = await Task.detached {
            var moved: Set<URL> = []
            var details: [String] = []
            // Backup folders a finished Replace reported, plus the folders where a Replace ran, scanned afterwards
            // for any left by one that failed partway.
            var backupFolders: [URL] = []
            var replacedIn: Set<URL> = []
            for row in batch {
                guard let target = row.target(in: root), let expectedSource = row.sourceStamp else { continue }
                if row.replacement != nil { replacedIn.insert(target.deletingLastPathComponent()) }
                if let copy = row.retire { replacedIn.insert(copy.url.deletingLastPathComponent()) }
                do {
                    let retired = try row.retire.map { try RenameEngine.retire($0, in: root) }
                    let outcome: MoveResult
                    do {
                        outcome = try RenameEngine.move(row.id, to: target, in: root,
                                                        expectedSource: expectedSource,
                                                        replacing: row.replacement)
                    } catch {
                        let moveError = error
                        if let retired, let copy = row.retire {
                            do {
                                try RenameEngine.restore(retired, to: copy.url)
                            } catch {
                                throw RenameIssue("\(moveError.localizedDescription) The copy already in your library is saved at \(retired.path).")
                            }
                        }
                        throw moveError
                    }
                    if let retired {
                        details.append("Previous copy saved at \(retired.path)")
                        backupFolders.append(retired.deletingLastPathComponent())
                    }
                    if let backup = outcome.backup {
                        details.append("Previous file saved at \(backup.path)")
                        backupFolders.append(backup.deletingLastPathComponent())
                    }
                    if let warning = outcome.warning {
                        details.append("\(row.id.lastPathComponent): \(warning)")
                    }
                    moved.insert(row.id)
                } catch {
                    details.append("\(row.id.lastPathComponent): \(error.localizedDescription)")
                }
            }
            backupFolders += replacedIn.flatMap { folder in
                ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                    .filter { $0.hasPrefix(RenameEngine.previousCopyPrefix) }
                    .map { folder.appending(path: $0, directoryHint: .isDirectory) }
            }
            return (moved, details, backupFolders)
        }.value
        // Recorded before the revision check: the files have moved either way.
        rememberBackupFolders(result.2)
        guard revision == snapshotRevision else { return }
        rows.removeAll { result.0.contains($0.id) }
        revision += 1
        await refresh()
        message = (["Moved \(result.0.count) \(result.0.count == 1 ? "file" : "files")."] + result.1)
            .joined(separator: "\n")
    }

    private static let backupFoldersKey = "previousCopyFolders"

    private func rememberBackupFolders(_ folders: [URL]) {
        guard !folders.isEmpty else { return }
        var saved = defaults.stringArray(forKey: Self.backupFoldersKey) ?? []
        var seen = Set(saved)
        // A finished Replace's folder comes both from its exact path and from the folder scan.
        saved += folders.map(\.path).filter { seen.insert($0).inserted }
        defaults.set(saved, forKey: Self.backupFoldersKey)
    }

    /// The copies Replace… moved aside: the backup folders recorded after each move (which can sit deep in a library,
    /// such as a Season folder), and any at the top of each preset's folder.
    // shortcut: records are never pruned; a gone folder is just skipped. Prune if the list ever grows large.
    func previousCopies() async -> [PreviousCopy] {
        let folders = (defaults.stringArray(forKey: Self.backupFoldersKey) ?? []).map { URL(filePath: $0, directoryHint: .isDirectory) }
        let libraries = Array(roots.values)
        return await Task.detached { RenameEngine.previousCopies(folders: folders, libraries: libraries) }.value
    }

    func scanPreviousCopies(in library: URL) async throws -> String? {
        let result = try await Task.detached { try RenameEngine.scanPreviousCopyFolders(in: library) }.value
        rememberBackupFolders(result.folders)
        return result.warning
    }

    func restorePreviousCopy(_ plan: PreviousCopyRestore) async throws {
        guard activity == nil else { throw RenameIssue("Wait for the current operation to finish.") }
        activity = "Restoring previous copy…"
        defer { activity = nil }
        if plan.current != nil {
            // A restart must find this folder even if Restore stops before putting either copy back.
            rememberBackupFolders([plan.displacedFolder])
            guard defaults.synchronize() else { throw RenameIssue("Couldn’t save the recovery location. Nothing was moved.") }
        }
        do {
            try await Task.detached { try RenameEngine.restorePreviousCopy(plan) }.value
        } catch {
            await refresh()
            throw error
        }
        await refresh()
    }

    func removePreviousCopies(_ copies: [PreviousCopy], permanently: Bool) async throws -> [PreviousCopyRemovalFailure] {
        guard activity == nil else { throw RenameIssue("Wait for the current operation to finish.") }
        activity = permanently ? "Deleting previous copies…" : "Moving previous copies to Trash…"
        defer { activity = nil }
        return await Task.detached { RenameEngine.removePreviousCopies(copies, permanently: permanently) }.value
    }

    private func clearPreview() {
        rows = rows.map { row in
            var cleared = RenameRow(id: row.id, sourceCaseSensitive: row.sourceCaseSensitive)
            cleared.skip = row.skip
            if row.skip { cleared.status = .skipped }
            return cleared
        }
        message = nil
        batchMatchWarning = nil
        previewFormat = nil
        revision += 1
    }

    private var matchDetails: String? {
        let details = [batchMatchWarning].compactMap { $0 } + rows.compactMap { row in
            row.matchMessage.map { "\(row.id.lastPathComponent): \($0)" }
        }
        return details.isEmpty ? nil : details.joined(separator: "\n")
    }

    private func refresh() async {
        let snapshotRows = rows
        guard let snapshotRoot = root else { return }
        let snapshotRevision = revision
        let checkLibrary = preset == .movies
        let updated = await Task.detached {
            let caseSensitive = RenameEngine.volumeCaseSensitive(snapshotRoot)
            var listings: [String: [String]] = [:]
            let targets = snapshotRows.filter { !$0.skip }.compactMap { $0.target(in: snapshotRoot) }
            let counts = Dictionary(grouping: targets) {
                RenameEngine.collisionKey($0, caseSensitive: caseSensitive)
            }
            var sourceOwners: [String: Set<URL>] = [:]
            for row in snapshotRows {
                let sourceKey = RenameEngine.collisionKey(row.id, caseSensitive: caseSensitive)
                sourceOwners[sourceKey, default: []].insert(row.id)
            }

            var parentCache: [String: Result<Bool?, Error>] = [:]
            var nextRows = snapshotRows
            for index in nextRows.indices {
                let row = nextRows[index]
                guard let target = row.target(in: snapshotRoot) else { continue }
                do {
                    if row.skip {
                        nextRows[index].status = .skipped
                        continue
                    }
                    try RenameEngine.validateParent(of: target, in: snapshotRoot, parentCache: &parentCache)
                    let current = try FileStamp.read(target)
                    let source = try FileStamp.read(row.id)
                    let key = RenameEngine.collisionKey(target, caseSensitive: caseSensitive)
                    let aliasesOtherSource = sourceOwners[key, default: []].contains { $0 != row.id }
                    if source?.isFile != true {
                        nextRows[index].replacement = nil
                        nextRows[index].status = .blocked("Original file is unavailable")
                    } else if let expected = row.sourceStamp, source != expected {
                        nextRows[index].replacement = nil
                        nextRows[index].status = .blocked("Original file changed since preview")
                    } else {
                        if nextRows[index].sourceStamp == nil { nextRows[index].sourceStamp = source }
                        nextRows[index].retire = nil
                        if aliasesOtherSource {
                            nextRows[index].replacement = nil
                            nextRows[index].status = .blocked("Destination conflicts with another queued source file")
                        } else if let current, source?.isSameFile(as: current) == true {
                            if RenameEngine.isCaseOnlyRename(row.id, to: target, caseSensitive: caseSensitive) {
                                if counts[key, default: []].count > 1 {
                                    nextRows[index].status = .duplicate
                                } else {
                                    nextRows[index].replacement = nil
                                    nextRows[index].status = .ready
                                }
                            } else {
                                nextRows[index].replacement = nil
                                nextRows[index].status = .sameFile
                            }
                        } else if counts[key, default: []].count > 1 {
                            nextRows[index].status = .duplicate
                        } else if let current, current == row.replacement {
                            nextRows[index].status = .replacing
                        } else if let current {
                            nextRows[index].replacement = nil
                            nextRows[index].status = .existing(current)
                        } else if checkLibrary, !row.keepCopies, let id = row.selectedMatchID,
                                  var copy = RenameEngine.libraryCopy(of: id, source: row.id, target: target,
                                                                      in: snapshotRoot, caseSensitive: caseSensitive,
                                                                      listings: &listings) {
                            nextRows[index].replacement = nil
                            let copyKey = RenameEngine.collisionKey(copy.url, caseSensitive: caseSensitive)
                            copy.holdsQueuedFile = sourceOwners.contains { key, owners in
                                (key == copyKey || key.hasPrefix(copyKey + "/")) && owners.contains { $0 != row.id }
                            }
                            if !copy.holdsQueuedFile, copy == row.retire {
                                nextRows[index].retire = copy
                                nextRows[index].status = .replacing
                            } else {
                                nextRows[index].status = .inLibrary(copy)
                            }
                        } else {
                            nextRows[index].replacement = nil
                            nextRows[index].status = .ready
                        }
                    }
                } catch {
                    nextRows[index].replacement = nil
                    nextRows[index].status = .blocked(error.localizedDescription)
                }
            }
            return nextRows
        }.value

        guard revision == snapshotRevision else { return }
        rows = updated
    }
}
