import Darwin
import Foundation

enum Preset: String, CaseIterable, Identifiable, Sendable {
    case movies = "Movies"
    case episodes = "TV Episodes"

    var id: Self { self }

    var formatKey: String { self == .movies ? "movieFormat" : "episodeFormat" }
    var destinationKey: String { self == .movies ? "movieDestination" : "episodeDestination" }

    var defaultFormat: String {
        switch self {
        case .movies: "{title} ({year}) {tmdb}"
        case .episodes: "{title} {tmdb}/Season {season}/{title} - {code} - {episode title}"
        }
    }

    func format(in defaults: UserDefaults) -> String {
        let saved = defaults.string(forKey: formatKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? defaultFormat : saved
    }
}

/// Another copy of the same movie already in the library, possibly in a different layout.
struct LibraryCopy: Equatable, Sendable {
    let url: URL
    let stamp: FileStamp
    /// Another queued file is this copy or sits inside it, so replacing it would move that file too.
    var holdsQueuedFile = false
}

struct FileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: Int
    let nanoseconds: Int
    let kind: mode_t

    var isFile: Bool { kind == S_IFREG }
    var isDirectory: Bool { kind == S_IFDIR }

    static func read(_ url: URL) throws -> Self? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return Self(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                    modified: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
                    kind: info.st_mode & S_IFMT)
    }

    func isSameFile(as other: Self) -> Bool {
        inode != 0 && device == other.device && inode == other.inode
    }
}

struct RenameIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct PreviewResult: Equatable, Sendable {
    let rows: [URL: MatcherReply.Row]
    let batchWarning: String?
}

struct MoveResult: Equatable, Sendable {
    let backup: URL?
    let warning: String?
}

private final class ProcessControl: @unchecked Sendable {
    private let lock = NSLock()
    private var timedOut = false
    private var cancelled = false

    func stop(timedOut isTimeout: Bool) {
        lock.withLock {
            if isTimeout {
                if !cancelled { timedOut = true }
            } else {
                cancelled = true
            }
        }
    }

    var isStopped: Bool { lock.withLock { timedOut || cancelled } }

    func status() -> (timedOut: Bool, cancelled: Bool) {
        lock.withLock { (timedOut, cancelled) }
    }
}

enum RenameEngine {
    static func volumeCaseSensitive(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames) == true
    }

    static func validatedRelativeComponents(of relativePath: String) -> [String]? {
        guard !relativePath.contains("\0"),
              !relativePath.contains(where: \.isNewline) else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        return components.map(String.init)
    }

    static func physicalDirectory(_ url: URL) throws -> URL {
        guard !url.path.contains("\0") else {
            throw RenameIssue("The destination folder is unavailable.")
        }
        guard let path = realpath(url.path, nil) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(path) }
        return URL(filePath: String(cString: path), directoryHint: .isDirectory)
    }

    static func physicalRegularFile(_ url: URL) throws -> URL {
        guard url.isFileURL,
              !url.path.contains("\0"),
              !url.path.contains(where: \.isNewline) else {
            throw RenameIssue("Choose regular files with single-line names.")
        }
        let parent = try physicalDirectory(url.deletingLastPathComponent())
        let candidate = parent.appending(path: url.lastPathComponent)
        guard try FileStamp.read(candidate)?.isFile == true else {
            throw RenameIssue("Choose regular files with single-line names.")
        }
        // lstat confirmed a regular file (not a symlink), so realpath resolves on-disk casing safely.
        guard let resolved = realpath(candidate.path, nil) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(resolved) }
        let file = URL(filePath: String(cString: resolved), directoryHint: .notDirectory)
        guard !file.path.contains(where: \.isNewline) else {
            throw RenameIssue("Choose regular files with single-line names.")
        }
        return file
    }

    static func preview(_ sources: [URL], preset: Preset, format: String? = nil,
                        executable: URL? = nil,
                        timeout: Duration = .seconds(120)) async throws -> PreviewResult {
        var request = MatcherRequest(.preview, preset: preset, sources: sources)
        request.format = format ?? preset.defaultFormat
        let reply = try await match(request, executable: executable, timeout: timeout)
        return PreviewResult(rows: reply.results(for: sources), batchWarning: reply.error)
    }

    static func match(_ request: MatcherRequest, executable: URL? = nil,
                      timeout: Duration = .seconds(120)) async throws -> MatcherReply {
        let helper = executable ?? Bundle.main.bundleURL.appending(path: "Contents/Helpers/namebot-matcher")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw RenameIssue("The Namebot matcher is missing from this app build.")
        }
        var environment = ProcessInfo.processInfo.environment
        if executable == nil, let credential = TMDBCredential.read() {
            environment["NAMEBOT_TMDB_TOKEN"] = credential
        } else {
            environment.removeValue(forKey: "NAMEBOT_TMDB_TOKEN")
        }
        let processEnvironment = environment
        let input = try JSONEncoder().encode(request)
        let control = ProcessControl()
        let timeoutTask = Task.detached {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { control.stop(timedOut: true) }
        }
        defer { timeoutTask.cancel() }

        let output: (stdout: Data, stderr: Data) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let output = try runInOwnedProcessGroup(
                            executable: helper, input: input, environment: processEnvironment,
                            control: control
                        )
                        continuation.resume(returning: output)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            control.stop(timedOut: false)
        }

        let state = control.status()
        if state.cancelled { throw CancellationError() }
        if state.timedOut { throw RenameIssue("Matching timed out. Try a smaller batch.") }
        guard let reply = try? JSONDecoder().decode(MatcherReply.self, from: output.stdout) else {
            var diagnostic = String(decoding: output.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let token = processEnvironment["NAMEBOT_TMDB_TOKEN"], !token.isEmpty {
                diagnostic = diagnostic.replacingOccurrences(of: token, with: "[redacted]")
            }
            let message = "The Namebot matcher returned unreadable results."
            throw RenameIssue(diagnostic.isEmpty ? message : "\(message) \(diagnostic)")
        }
        if let error = reply.error, request.action != .preview || reply.rows.isEmpty {
            throw RenameIssue(error)
        }
        return reply
    }

    static func collisionKey(_ url: URL, caseSensitive: Bool) -> String {
        let path = url.path.precomposedStringWithCanonicalMapping
        return caseSensitive ? path : path.folding(options: .caseInsensitive, locale: nil)
    }

    static func isCaseOnlyRename(_ source: URL, to target: URL, caseSensitive: Bool) -> Bool {
        guard !caseSensitive else { return false }
        let sourceParent = source.deletingLastPathComponent()
        let targetParent = target.deletingLastPathComponent()
        guard collisionKey(sourceParent, caseSensitive: false) == collisionKey(targetParent, caseSensitive: false) else {
            return false
        }
        let sourceName = source.lastPathComponent.precomposedStringWithCanonicalMapping
        let targetName = target.lastPathComponent.precomposedStringWithCanonicalMapping
        return sourceName != targetName &&
            sourceName.folding(options: .caseInsensitive, locale: nil) ==
            targetName.folding(options: .caseInsensitive, locale: nil)
    }

    static func keepBoth(_ target: URL, reserved: Set<String>,
                         caseSensitive: Bool) throws -> URL {
        let parent = target.deletingLastPathComponent()
        let filename = target.lastPathComponent
        let ext = target.pathExtension
        let stem = ext.isEmpty ? filename : String(filename.dropLast(ext.count + 1))
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        for number in 2...10_000 {
            let candidate = parent.appending(path: "\(stem) (\(number))\(suffix)")
            if !reserved.contains(collisionKey(candidate, caseSensitive: caseSensitive)),
               try FileStamp.read(candidate) == nil {
                return candidate
            }
        }
        throw RenameIssue("No available duplicate name was found.")
    }

    // POSIX parent checks are point-in-time; move() revalidates before committing.
    static func validateParent(of target: URL, in root: URL,
                               parentCache: inout [String: Result<Bool?, Error>]) throws {
        let components = try relativeComponents(of: target, in: root)
        guard try cachedDirectoryState(root, cache: &parentCache) == true else {
            throw RenameIssue("The destination folder is unavailable.")
        }
        var current = root
        for component in components.dropLast() {
            current = current.appending(path: component, directoryHint: .isDirectory)
            guard let isDir = try cachedDirectoryState(current, cache: &parentCache) else {
                break // First missing parent; deeper directories cannot exist yet.
            }
            if !isDir {
                throw RenameIssue("A destination folder is blocked by a file or symbolic link.")
            }
        }
    }

    static func validateParent(of target: URL, in root: URL) throws {
        var cache: [String: Result<Bool?, Error>] = [:]
        try validateParent(of: target, in: root, parentCache: &cache)
    }

    static func move(_ source: URL, to target: URL, in root: URL,
                     expectedSource: FileStamp,
                     replacing: FileStamp?,
                     forceStaging: Bool = false) throws -> MoveResult {
        guard let original = try FileStamp.read(source), original.isFile else {
            throw RenameIssue("The original file is unavailable.")
        }
        guard original == expectedSource else {
            throw RenameIssue("The original file changed. Review this row before trying again.")
        }
        try validateParent(of: target, in: root)

        let fm = FileManager.default
        let caseSensitive = volumeCaseSensitive(root)
        if isCaseOnlyRename(source, to: target, caseSensitive: caseSensitive) {
            guard replacing == nil,
                  let existing = try FileStamp.read(target),
                  existing.isSameFile(as: original) else {
                throw RenameIssue("The destination changed. Review this row before trying again.")
            }
            let parent = source.deletingLastPathComponent()
            let temp = parent.appending(path: ".Namebot Case \(UUID().uuidString)")
            try publishExclusive(source, to: temp)
            do {
                try publishExclusive(temp, to: target)
            } catch {
                let moveError = error
                do {
                    try publishExclusive(temp, to: source)
                } catch {
                    throw RenameIssue("The case-only rename could not finish. The file is saved at \(temp.path). \(moveError.localizedDescription)")
                }
                throw moveError
            }
            let expectedName = target.lastPathComponent.precomposedStringWithCanonicalMapping
            if let listing = try? fm.contentsOfDirectory(atPath: parent.path) {
                guard listing.contains(where: { $0.precomposedStringWithCanonicalMapping == expectedName }) else {
                    throw RenameIssue("The case-only rename did not update the filename spelling.")
                }
                return MoveResult(backup: nil, warning: nil)
            }
            if let resolved = realpath(target.path, nil) {
                defer { free(resolved) }
                let actualName = URL(filePath: String(cString: resolved)).lastPathComponent.precomposedStringWithCanonicalMapping
                if actualName == expectedName {
                    return MoveResult(backup: nil, warning: nil)
                }
                throw RenameIssue("The case-only rename did not update the filename spelling.")
            }
            return MoveResult(backup: nil, warning: "Renamed, but could not verify the final filename spelling in \(parent.path).")
        }

        guard try FileStamp.read(target) == replacing else {
            throw RenameIssue("The destination changed. Review this row before trying again.")
        }

        let createdDirs = try createMissingParents(of: target, in: root)
        var keepCreatedDirs = false
        defer {
            if !keepCreatedDirs {
                for dir in createdDirs.reversed() {
                    _ = rmdir(dir.path)
                }
            }
        }

        try validateParent(of: target, in: root)
        let parent = target.deletingLastPathComponent()
        guard let parentStamp = try FileStamp.read(parent), parentStamp.isDirectory else {
            throw RenameIssue("The destination folder is unavailable.")
        }

        guard let replacing else {
            if !forceStaging && original.device == parentStamp.device {
                guard try FileStamp.read(source) == original else {
                    throw RenameIssue("The original file changed. Review this row before trying again.")
                }
                try publishExclusive(source, to: target)
                keepCreatedDirs = true
                return MoveResult(backup: nil, warning: nil)
            }
            let staged = parent.appending(path: ".Namebot Staging \(UUID().uuidString)")
            var published = false
            defer { if !published { try? fm.removeItem(at: staged) } }
            try fm.copyItem(at: source, to: staged)
            try validateParent(of: target, in: root)
            guard try FileStamp.read(source) == original else {
                throw RenameIssue("The original file changed while preparing the move. Nothing was moved.")
            }
            guard try FileStamp.read(target) == nil else {
                throw RenameIssue("The destination changed. Review this row before trying again.")
            }
            try publishExclusive(staged, to: target)
            published = true
            keepCreatedDirs = true
            guard try FileStamp.read(source) == original else {
                throw RenameIssue("The file was copied to the destination. The original changed and was kept.")
            }
            do {
                try fm.removeItem(at: source)
            } catch {
                throw RenameIssue("The file was copied to the destination, but the original could not be removed.")
            }
            return MoveResult(backup: nil, warning: nil)
        }

        guard replacing.isFile, !original.isSameFile(as: replacing) else {
            throw RenameIssue("Only a different regular file can be replaced.")
        }

        // Stage the incoming file on the same volume, and keep the displaced file recoverable on SMB.
        let stage = parent.appending(path: previousCopyPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let incoming = stage.appending(path: UUID().uuidString)
        let backup = stage.appending(path: target.lastPathComponent)
        // On the same volume, rename the source into the stage instead of copying gigabytes.
        let renamed = !forceStaging && original.device == parentStamp.device
        var hasBackup = false
        var sourceInStage = false
        // Never delete the stage while it holds the previous file or the user's only copy of the source.
        defer { if !hasBackup && !sourceInStage { try? fm.removeItem(at: stage) } }
        if renamed {
            try publishExclusive(source, to: incoming)
            sourceInStage = true
        } else {
            try fm.copyItem(at: source, to: incoming)
        }
        do {
            try validateParent(of: target, in: root)
            guard try FileStamp.read(renamed ? incoming : source) == original,
                  try FileStamp.read(target) == replacing else {
                throw RenameIssue("A file changed while preparing the replacement. Nothing was replaced.")
            }
            try fm.moveItem(at: target, to: backup)
            hasBackup = true
            keepCreatedDirs = true
            do {
                guard try FileStamp.read(backup) == replacing else {
                    throw RenameIssue("The destination changed. Review this row before trying again.")
                }
                try publishExclusive(incoming, to: target)
                sourceInStage = false
            } catch {
                let moveError = error
                do {
                    try publishExclusive(backup, to: target)
                    hasBackup = false
                } catch {
                    if renamed {
                        throw RenameIssue("The replacement could not finish. The previous file is saved at \(backup.path). \(moveError.localizedDescription)")
                    }
                    if (try? FileStamp.read(source)) == original {
                        try? fm.removeItem(at: incoming)
                        throw RenameIssue("The replacement could not finish. The original is saved at \(backup.path). \(moveError.localizedDescription)")
                    }
                    throw RenameIssue("The replacement could not finish. Recoverable files: \(backup.path) and \(incoming.path). \(moveError.localizedDescription)")
                }
                throw moveError
            }
        } catch {
            guard sourceInStage else { throw error }
            let failure = error
            do {
                try publishExclusive(incoming, to: source)
                sourceInStage = false
            } catch {
                throw RenameIssue("\(failure.localizedDescription) The file being moved could not be put back and is saved at \(incoming.path).")
            }
            throw failure
        }
        if renamed { return MoveResult(backup: backup, warning: nil) }
        guard try FileStamp.read(source) == original else {
            throw RenameIssue("The replacement is in place. The source changed and was kept. Previous file: \(backup.path)")
        }
        do {
            try fm.removeItem(at: source)
        } catch {
            throw RenameIssue("The replacement is in place. The source was kept. Previous file: \(backup.path)")
        }
        return MoveResult(backup: backup, warning: nil)
    }

    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "avi", "mov", "wmv", "mpg", "mpeg", "ts", "m2ts", "webm", "flv",
    ]

    static func isVideo(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    /// Finds another copy of TMDB movie `id` as a tagged video file or tagged movie folder in the
    /// folder that holds the target's first tagged component (such as Movies).
    static func libraryCopy(of id: UInt64, source: URL, target: URL, in root: URL,
                            caseSensitive: Bool, listings: inout [String: [String]]) -> LibraryCopy? {
        let tag = "{tmdb-\(id)}"
        guard isVideo(source), let components = try? relativeComponents(of: target, in: root) else { return nil }
        let depth = components.firstIndex { $0.lowercased().contains(tag) } ?? components.count - 1
        let folder = components.prefix(depth).reduce(root) { $0.appending(path: $1, directoryHint: .isDirectory) }
        let names: [String]
        if let cached = listings[folder.path] {
            names = cached
        } else {
            names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            listings[folder.path] = names
        }
        let targetKey = collisionKey(target, caseSensitive: caseSensitive)
        let sourceKey = collisionKey(source, caseSensitive: caseSensitive)
        for name in names where !name.hasPrefix(".") && name.lowercased().contains(tag) {
            let url = folder.appending(path: name)
            let key = collisionKey(url, caseSensitive: caseSensitive)
            // shortcut: other releases inside the target's own movie folder are not flagged; the exact target path still is.
            if key == targetKey || targetKey.hasPrefix(key + "/")
                || key == sourceKey || sourceKey.hasPrefix(key + "/") {
                continue
            }
            guard let stamp = try? FileStamp.read(url),
                  stamp.isDirectory || (stamp.isFile && isVideo(url)) else { continue }
            return LibraryCopy(url: url, stamp: stamp)
        }
        return nil
    }

    /// Moves another copy of the movie (a file or a whole movie folder) into a backup folder beside it.
    static func retire(_ copy: LibraryCopy, in root: URL, restoreFolder: URL? = nil) throws -> URL {
        try validateParent(of: copy.url, in: root)
        guard try FileStamp.read(copy.url) == copy.stamp else {
            throw RenameIssue("The copy already in your library changed. Review this row before trying again.")
        }
        let stage = restoreFolder ?? newPreviousCopyFolder(in: copy.url.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let backup = stage.appending(path: copy.url.lastPathComponent)
        do {
            if restoreFolder != nil {
                try Data().write(to: stage.appending(path: restoreMarker), options: .withoutOverwriting)
            }
            try publishExclusive(copy.url, to: backup)
        } catch {
            if restoreFolder != nil {
                clearRestoreMarker(in: stage)
            } else {
                _ = rmdir(stage.path)
            }
            throw error
        }
        return backup
    }

    static func restore(_ backup: URL, to original: URL) throws {
        try publishExclusive(backup, to: original)
        _ = rmdir(backup.deletingLastPathComponent().path)
    }

    private static func cachedDirectoryState(_ url: URL,
                                             cache: inout [String: Result<Bool?, Error>]) throws -> Bool? {
        let key = url.path
        if let cached = cache[key] { return try cached.get() }
        do {
            let value = try FileStamp.read(url).map(\.isDirectory)
            cache[key] = .success(value)
            return value
        } catch {
            cache[key] = .failure(error)
            throw error
        }
    }

    private static func relativeComponents(of target: URL, in root: URL) throws -> [String] {
        let rootPath = root.path
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard !rootPath.contains("\0"),
              target.path.hasPrefix(prefix),
              target.path != rootPath else {
            throw RenameIssue("The destination folder is unavailable.")
        }
        guard let components = validatedRelativeComponents(of: String(target.path.dropFirst(prefix.count))) else {
            throw RenameIssue("The destination path is invalid.")
        }
        return components
    }

    private static func createMissingParents(of target: URL, in root: URL) throws -> [URL] {
        let components = try relativeComponents(of: target, in: root)
        let fm = FileManager.default
        var current = root
        var created: [URL] = []
        var keepCreated = false
        defer {
            if !keepCreated {
                for dir in created.reversed() { _ = rmdir(dir.path) }
            }
        }
        for component in components.dropLast() {
            current = current.appending(path: component, directoryHint: .isDirectory)
            if let stamp = try FileStamp.read(current) {
                guard stamp.isDirectory else {
                    throw RenameIssue("A destination folder is blocked by a file or symbolic link.")
                }
                continue
            }
            do {
                try fm.createDirectory(at: current, withIntermediateDirectories: false)
                created.append(current)
            } catch {
                if try FileStamp.read(current)?.isDirectory == true { continue }
                throw error
            }
        }
        keepCreated = true
        return created
    }

    private static func publishExclusive(_ from: URL, to destination: URL) throws {
        if renamex_np(from.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
            return
        }
        let code = errno
        if code == EEXIST {
            throw RenameIssue("The destination changed. Review this row before trying again.")
        }
        if code == ENOTSUP || code == EINVAL {
            guard try FileStamp.read(destination) == nil else {
                throw RenameIssue("The destination changed. Review this row before trying again.")
            }
            try FileManager.default.moveItem(at: from, to: destination)
            return
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func duplicateCStringArray(_ strings: [String]) throws -> [UnsafeMutablePointer<CChar>?] {
        var result: [UnsafeMutablePointer<CChar>?] = []
        result.reserveCapacity(strings.count + 1)
        for string in strings {
            guard let copy = strdup(string) else {
                for ptr in result { free(ptr) }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM))
            }
            result.append(copy)
        }
        result.append(nil)
        return result
    }

    private static func checkSpawn(_ code: Int32) throws {
        guard code == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    private static func runInOwnedProcessGroup(executable: URL, input: Data,
                                               environment: [String: String],
                                               control: ProcessControl) throws -> (stdout: Data, stderr: Data) {
        if control.isStopped { throw CancellationError() }
        // Each pair is ordered read end, write end.
        let stdoutPipe = 0, stderrPipe = 1, stdinPipe = 2
        var pipes: [[Int32]] = [[-1, -1], [-1, -1], [-1, -1]]
        defer {
            for pair in pipes {
                for fd in pair where fd >= 0 { close(fd) }
            }
        }
        for index in pipes.indices {
            guard pipe(&pipes[index]) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let readFD = pipes[index][0]
            let writeFD = pipes[index][1]
            let parentFD = index == stdinPipe ? writeFD : readFD
            let flags = fcntl(parentFD, F_GETFL)
            guard flags >= 0, fcntl(parentFD, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(readFD, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(writeFD, F_SETFD, FD_CLOEXEC) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        guard fcntl(pipes[stdinPipe][1], F_SETNOSIGPIPE, 1) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var actions: posix_spawn_file_actions_t?
        try checkSpawn(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try checkSpawn(posix_spawn_file_actions_adddup2(&actions, pipes[stdinPipe][0], STDIN_FILENO))
        try checkSpawn(posix_spawn_file_actions_adddup2(&actions, pipes[stdoutPipe][1], STDOUT_FILENO))
        try checkSpawn(posix_spawn_file_actions_adddup2(&actions, pipes[stderrPipe][1], STDERR_FILENO))
        for pair in pipes {
            for fd in pair { try checkSpawn(posix_spawn_file_actions_addclose(&actions, fd)) }
        }

        var attr: posix_spawnattr_t?
        try checkSpawn(posix_spawnattr_init(&attr))
        defer { posix_spawnattr_destroy(&attr) }
        try checkSpawn(posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try checkSpawn(posix_spawnattr_setpgroup(&attr, 0))

        var argv = try duplicateCStringArray([executable.path])
        defer { for ptr in argv { free(ptr) } }
        var envp = try duplicateCStringArray(environment.map { "\($0.key)=\($0.value)" })
        defer { for ptr in envp { free(ptr) } }

        var pid: pid_t = 0
        try checkSpawn(posix_spawn(&pid, executable.path, &actions, &attr, &argv, &envp))
        for index in pipes.indices {
            let childEnd = index == stdinPipe ? 0 : 1
            close(pipes[index][childEnd])
            pipes[index][childEnd] = -1
        }

        var finishedNormally = false
        defer {
            if !finishedNormally {
                terminateProcessGroup(pid)
            }
        }

        var stdout = Data()
        var stderr = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var written = 0
        var descriptors = [
            pollfd(fd: pipes[stdoutPipe][0], events: Int16(POLLIN), revents: 0),
            pollfd(fd: pipes[stderrPipe][0], events: Int16(POLLIN), revents: 0),
            pollfd(fd: pipes[stdinPipe][1], events: Int16(POLLOUT), revents: 0),
        ]
        while !control.isStopped && descriptors.contains(where: { $0.fd >= 0 }) {
            let ready = poll(&descriptors, nfds_t(descriptors.count), 25)
            if ready < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if ready == 0 { continue }
            for index in descriptors.indices {
                let descriptor = descriptors[index]
                guard descriptor.fd >= 0, descriptor.revents != 0 else { continue }
                if index == stdinPipe {
                    let count = input.withUnsafeBytes { bytes in
                        write(descriptor.fd, bytes.baseAddress?.advanced(by: written),
                              min(8192, bytes.count - written))
                    }
                    let writeError = count < 0 ? errno : 0
                    if count > 0 { written += count }
                    if written == input.count || writeError == EPIPE {
                        close(descriptor.fd)
                        pipes[index][1] = -1
                        descriptors[index].fd = -1
                    } else if writeError != 0 && writeError != EAGAIN
                        && writeError != EWOULDBLOCK && writeError != EINTR {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeError))
                    }
                    continue
                }
                let count = read(descriptor.fd, &buffer, buffer.count)
                if count > 0 {
                    if index == stdoutPipe {
                        stdout.append(contentsOf: buffer.prefix(count))
                    } else {
                        stderr.append(contentsOf: buffer.prefix(min(count, 4096 - stderr.count)))
                    }
                } else if count == 0 {
                    close(descriptor.fd)
                    pipes[index][0] = -1
                    descriptors[index].fd = -1
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        }

        var status: Int32 = 0
        while !control.isStopped {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid || (reaped < 0 && errno != EINTR) {
                finishedNormally = true
                break
            }
            usleep(20_000)
        }
        return (stdout, stderr)
    }

    private static func terminateProcessGroup(_ pgid: pid_t) {
        guard pgid > 0 else { return }
        _ = kill(-pgid, SIGTERM)
        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline {
            _ = waitpid(pgid, &status, WNOHANG)
            if kill(-pgid, 0) != 0 && errno == ESRCH { return }
            usleep(20_000)
        }
        _ = kill(-pgid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(0.2)
        while Date() < killDeadline {
            _ = waitpid(pgid, &status, WNOHANG)
            if kill(-pgid, 0) != 0 && errno == ESRCH { return }
            usleep(20_000)
        }
    }
}

/// What a `.Namebot Replaced <UUID>` backup folder holds: normally the copy Replace… moved aside.
struct PreviousCopy: Identifiable, Sendable {
    let url: URL
    let saved: Date?
    let size: Int64?
    let stamp: FileStamp
    var needsReview: Bool
    var id: URL { url }
    var backupFolder: URL { url.deletingLastPathComponent() }
    var library: URL { backupFolder.deletingLastPathComponent() }
    var original: URL { library.appending(path: url.lastPathComponent) }
    /// The file being moved in by a replacement that failed partway (named only by a UUID); it may be the only copy.
    var isIncoming: Bool { UUID(uuidString: url.lastPathComponent) != nil }
}

struct PreviousCopyRestore: Sendable {
    let copy: PreviousCopy
    let current: FileStamp?
    let displacedFolder: URL
}

struct PreviousCopyRemovalFailure: Sendable {
    let copy: PreviousCopy
    let message: String
    let canDeletePermanently: Bool
}

extension RenameEngine {
    static let previousCopyPrefix = ".Namebot Replaced "
    private static let restoreMarker = ".Namebot Restore Pending"

    private static func newPreviousCopyFolder(in parent: URL) -> URL {
        parent.appending(path: previousCopyPrefix + UUID().uuidString, directoryHint: .isDirectory)
    }

    private static func clearRestoreMarker(in stage: URL) {
        _ = unlink(stage.appending(path: restoreMarker).path)
        _ = rmdir(stage.path)
    }

    /// A folder Replace… made: the prefix followed by a UUID.
    static func isPreviousCopyFolder(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(previousCopyPrefix) && UUID(uuidString: String(name.dropFirst(previousCopyPrefix.count))) != nil
    }

    /// What's in these backup folders and in backup folders at the top of these library folders.
    /// A replacement that failed partway can leave its incoming file here too, under a bare UUID; it's listed so you can find it.
    static func previousCopies(folders: [URL], libraries: [URL]) -> [PreviousCopy] {
        let fm = FileManager.default
        func names(_ folder: URL) -> [String] { (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] }
        var candidates = folders
        for library in libraries {
            candidates += names(library).filter { $0.hasPrefix(previousCopyPrefix) }.map { library.appending(path: $0) }
        }
        // Real folders by physical path, so one reached two ways (a symlinked parent, other letter case) is listed once.
        var stages = Set<String>()
        for candidate in candidates where isPreviousCopyFolder(candidate) && (try? FileStamp.read(candidate))?.isDirectory == true {
            if let physical = try? physicalDirectory(candidate) { stages.insert(physical.path) }
        }
        var copies: [PreviousCopy] = []
        var pendingOriginals = Set<URL>()
        for path in stages {
            let stage = URL(filePath: path, directoryHint: .isDirectory)
            let saved = try? stage.resourceValues(forKeys: [.creationDateKey]).creationDate
            let items = names(stage)
            let restorePending = items.contains(restoreMarker)
            let needsReview = restorePending || items.contains { UUID(uuidString: $0) != nil }
            for name in items where !name.hasPrefix(".") {
                let url = stage.appending(path: name)
                guard let stamp = try? FileStamp.read(url), stamp.isFile || stamp.isDirectory else { continue }
                let copy = PreviousCopy(url: url, saved: saved, size: size(of: url), stamp: stamp, needsReview: needsReview)
                if restorePending { pendingOriginals.insert(copy.original) }
                copies.append(copy)
            }
        }
        for index in copies.indices where pendingOriginals.contains(copies[index].original) {
            copies[index].needsReview = true
        }
        return copies.sorted { ($0.saved ?? .distantPast, $0.url.path) > ($1.saved ?? .distantPast, $1.url.path) }
    }

    static func scanPreviousCopyFolders(in library: URL) throws -> (folders: [URL], warning: String?) {
        let root = try physicalDirectory(library)
        var warning: String?
        guard try FileStamp.read(root)?.isDirectory == true,
              let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                           errorHandler: { url, error in
                  if warning == nil { warning = "Couldn’t scan \(url.path). \(error.localizedDescription)" }
                  return true
              }) else { throw RenameIssue("The library folder is unavailable.") }
        var folders: [URL] = []
        while let url = entries.nextObject() as? URL {
            guard url.lastPathComponent.hasPrefix("."), (try? FileStamp.read(url))?.isDirectory == true else { continue }
            entries.skipDescendants()
            if isPreviousCopyFolder(url) { folders.append(url) }
        }
        return (folders, warning)
    }

    private static func validatePreviousCopy(_ copy: PreviousCopy) throws {
        guard isPreviousCopyFolder(copy.backupFolder),
              try FileStamp.read(copy.backupFolder)?.isDirectory == true,
              try physicalDirectory(copy.backupFolder).path == copy.backupFolder.path,
              try FileStamp.read(copy.url) == copy.stamp else {
            throw RenameIssue("This previous copy changed or is unavailable. Review the list and try again.")
        }
    }

    static func prepareRestore(_ copy: PreviousCopy) throws -> PreviousCopyRestore {
        guard !copy.isIncoming else {
            throw RenameIssue("Use Show in Finder to recover the file from this unfinished replacement.")
        }
        try validatePreviousCopy(copy)
        let current = try FileStamp.read(copy.original)
        if let current, !current.isFile && !current.isDirectory {
            throw RenameIssue("A symbolic link or special file is blocking the original path.")
        }
        return PreviousCopyRestore(copy: copy, current: current, displacedFolder: newPreviousCopyFolder(in: copy.library))
    }

    static func restorePreviousCopy(_ plan: PreviousCopyRestore) throws {
        let copy = plan.copy
        guard try prepareRestore(copy).current == plan.current else {
            throw RenameIssue("The original path changed. Review it before restoring again.")
        }
        let pending = (try? pendingRestoreFolders(for: copy.original)) ?? []
        let saved = try plan.current.map {
            try retire(LibraryCopy(url: copy.original, stamp: $0), in: copy.library, restoreFolder: plan.displacedFolder)
        }
        do {
            try validatePreviousCopy(copy)
            try restore(copy.url, to: copy.original)
        } catch {
            let failure = error
            if let saved {
                do {
                    try restore(saved, to: copy.original)
                    clearRestoreMarker(in: saved.deletingLastPathComponent())
                } catch {
                    throw RenameIssue("\(failure.localizedDescription) The current copy is saved at \(saved.path).")
                }
            }
            throw failure
        }
        for stage in pending { clearRestoreMarker(in: stage) }
        if saved != nil { clearRestoreMarker(in: plan.displacedFolder) }
    }

    private static func pendingRestoreFolders(for original: URL) throws -> [URL] {
        let parent = original.deletingLastPathComponent()
        return try FileManager.default.contentsOfDirectory(atPath: parent.path).compactMap { name in
            let stage = parent.appending(path: name, directoryHint: .isDirectory)
            guard isPreviousCopyFolder(stage),
                  try FileStamp.read(stage)?.isDirectory == true,
                  try FileStamp.read(stage.appending(path: restoreMarker)) != nil,
                  try FileStamp.read(stage.appending(path: original.lastPathComponent)) != nil else { return nil }
            return stage
        }
    }

    private static func validateRemoval(_ copy: PreviousCopy) throws {
        try validatePreviousCopy(copy)
        let names = try FileManager.default.contentsOfDirectory(atPath: copy.backupFolder.path)
        guard !copy.needsReview, !names.contains(restoreMarker),
              !names.contains(where: { UUID(uuidString: $0) != nil }),
              try pendingRestoreFolders(for: copy.original).isEmpty else {
            throw RenameIssue("Review copies from an unfinished replacement or restore before removing them.")
        }
    }

    static func removePreviousCopies(_ copies: [PreviousCopy], permanently: Bool) -> [PreviousCopyRemovalFailure] {
        let fm = FileManager.default
        return copies.compactMap { copy in
            do {
                try validateRemoval(copy)
                if permanently {
                    try fm.removeItem(at: copy.url)
                } else {
                    try fm.trashItem(at: copy.url, resultingItemURL: nil)
                }
                _ = rmdir(copy.backupFolder.path)
                return nil
            } catch {
                let canDeletePermanently = !permanently && (try? validateRemoval(copy)) != nil
                return PreviousCopyRemovalFailure(copy: copy, message: error.localizedDescription,
                                                  canDeletePermanently: canDeletePermanently)
            }
        }
    }

    /// A file's size, or a folder's files added up; unknown when any part can't be read.
    private static func size(of url: URL) -> Int64? {
        func fileSize(_ url: URL) -> Int64? {
            (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
        }
        guard let stamp = try? FileStamp.read(url) else { return nil }
        guard stamp.isDirectory else { return fileSize(url) }
        var unreadable = false
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                   errorHandler: { _, _ in unreadable = true; return true })
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            guard let size = fileSize(file) else { return nil }
            total += size
        }
        return files == nil || unreadable ? nil : total
    }
}
