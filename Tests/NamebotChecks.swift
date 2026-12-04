import AppKit
import Foundation

@main
struct NamebotChecks {
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let scratch = try RenameEngine.physicalDirectory(fm.temporaryDirectory)
            .appending(path: "NamebotChecks-\(UUID().uuidString)")
        let library = scratch.appending(path: "Library")
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        let movie = scratch.appending(path: "Avatar.2009.1080p.mkv")
        let episode = scratch.appending(path: "Firefly.S01E01.1080p.mkv")
        let incoming = Data("incoming".utf8)
        let original = Data("previous".utf8)
        try incoming.write(to: movie)
        try incoming.write(to: episode)

        let actor = NSWorkspace.shared
        let desktopPIDs = {
            Set(actor.runningApplications.filter { $0.bundleURL?.lastPathComponent == "FileBot.app" }
                .map(\.processIdentifier))
        }
        let initialPIDs = desktopPIDs()
        let moviePath = "Movies/Avatar (2009) {tmdb-19995}/Avatar (2009).mkv"
        let episodePath = "TV Shows/Firefly {tmdb-1437}/Season 01/Firefly - S01E01 - The Train Job.mkv"
        let executable: URL
        if let path = CommandLine.arguments.dropFirst().first {
            executable = URL(filePath: path)
        } else {
            executable = scratch.appending(path: "mock-rust-matcher.sh")
            try MatcherFixture.script([.init(movie, path: moviePath), .init(episode, path: episodePath)])
                .write(to: executable, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        let suite = "dev.namebot.checks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("Unable to open the test preferences")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let queue = RenameQueue(defaults: defaults)
        precondition(queue.root == nil, "A fresh preset already had a destination")
        await queue.add([movie])
        await queue.preview(executable: executable)
        await queue.moveReady()
        precondition(!queue.canPreview && queue.readyCount == 0 && queue.rows.first?.path == nil)
        precondition(fm.fileExists(atPath: movie.path) && queue.message?.contains("Choose a destination folder") == true)
        try queue.setDestination(library)
        let reopened = RenameQueue(defaults: UserDefaults(suiteName: suite)!)
        precondition(reopened.root?.path == library.path, "Destination was not restored from preferences")
        await queue.add([movie, movie])
        precondition(queue.rows.count == 1, "Adding a path twice created a duplicate row")
        await queue.preview(executable: executable)
        precondition(queue.rows.first?.path == moviePath, queue.message ?? "Movie path mismatch")
        precondition(queue.readyCount == 1 && fm.fileExists(atPath: movie.path))
        let initialLibrary = try fm.contentsOfDirectory(atPath: library.path)
        precondition(initialLibrary.isEmpty, "Preview wrote into the library")

        try queue.setDestination(scratch)
        precondition(queue.readyCount == 0 && queue.rows.first?.path == nil,
                     "Changing the destination left an old preview ready to move")
        try queue.setDestination(library)
        await queue.preview(executable: executable)
        precondition(queue.readyCount == 1)

        let target = library.appending(path: moviePath)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: target)
        await queue.moveReady()
        guard case let .existing(expected) = queue.rows.first?.status else {
            preconditionFailure("A file created after preview was not flagged")
        }
        precondition(queue.readyCount == 0)
        await queue.keepBoth(movie)
        guard let alternate = queue.rows.first?.target(in: library) else {
            preconditionFailure("Expected a numbered destination")
        }
        precondition(alternate.lastPathComponent == "Avatar (2009) (2).mkv")
        await queue.moveReady()
        let kept = try Data(contentsOf: target)
        let moved = try Data(contentsOf: alternate)
        precondition(kept == original && moved == incoming && !fm.fileExists(atPath: movie.path))

        try incoming.write(to: movie)
        try Data("newer existing file".utf8).write(to: target, options: .atomic)
        guard let movieStamp = try FileStamp.read(movie) else {
            preconditionFailure("Expected source stamp")
        }
        do {
            _ = try RenameEngine.move(movie, to: target, in: library, expectedSource: movieStamp, replacing: expected)
            preconditionFailure("An approval for the previous file allowed a replacement")
        } catch let error as RenameIssue {
            precondition(error.message.contains("destination changed"))
        }
        let changed = try Data(contentsOf: target)
        precondition(changed == Data("newer existing file".utf8) && fm.fileExists(atPath: movie.path))
        guard let current = try FileStamp.read(target),
              let backup = try RenameEngine.move(movie, to: target, in: library, expectedSource: movieStamp, replacing: current).backup else {
            preconditionFailure("Expected a recoverable replacement")
        }
        let backedUp = try Data(contentsOf: backup)
        let replaced = try Data(contentsOf: target)
        precondition(backedUp == changed && replaced == incoming && !fm.fileExists(atPath: movie.path))

        await queue.add([episode])
        queue.preset = .episodes
        try queue.setDestination(library)
        await queue.preview(executable: executable)
        precondition(queue.rows.first?.path ==
            "TV Shows/Firefly {tmdb-1437}/Season 01/Firefly - S01E01 - The Train Job.mkv",
            queue.message ?? "Episode path mismatch")
        precondition(desktopPIDs() == initialPIDs, "FileBot started a new desktop application")
        print("FileBot desktop PIDs before and after the matcher previews: \(initialPIDs.sorted())")

        let oddName = scratch.appending(path: "file] to [other.mkv")
        let parsed = try JSONDecoder().decode(MatcherReply.self, from: MatcherFixture.data([
            .init(oddName, path: "Movies/Some Title.mkv"),
            .init(movie, path: "../outside.mkv")
        ])).results(for: [oddName, movie])
        precondition(parsed[oddName]?.validatedPath == "Movies/Some Title.mkv")
        precondition(parsed[movie]?.validatedPath == nil)
        print("Passed destination persistence, preview invalidation, movie and TV previews, duplicate input, late conflict, Keep Both, stale replacement, verified backup, and preview path validation.")
    }
}
