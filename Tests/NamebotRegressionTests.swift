import Darwin
import Foundation

@main
struct NamebotRegressionTests {
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let scratch = try RenameEngine.physicalDirectory(fm.temporaryDirectory)
            .appending(path: "NamebotRegressions-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library = scratch.appending(path: "Library", directoryHint: .isDirectory)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        func restorePermissions(under root: URL) {
            if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                }
            }
        }
        defer {
            restorePermissions(under: scratch)
            try? fm.removeItem(at: scratch)
        }

        func makeQueue(_ label: String, savedPath: String? = nil) throws -> (RenameQueue, UserDefaults, String) {
            let suite = "dev.namebot.regressions.\(label).\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                preconditionFailure("Unable to create test UserDefaults")
            }
            if let savedPath { defaults.set(savedPath, forKey: Preset.movies.destinationKey) }
            return (RenameQueue(defaults: defaults), defaults, suite)
        }

        func writeScript(_ name: String, body: String) throws -> URL {
            let script = scratch.appending(path: name)
            try Data(body.utf8).write(to: script)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            return script
        }

        func touch(_ files: [URL]) throws {
            for file in files {
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file)
            }
        }

        // Folder drops queue only media and subtitles, in name order, including those in subfolders.
        do {
            let folder = scratch.appending(path: "Folder input")
            let season = folder.appending(path: "Season 1")
            let video = season.appending(path: "Show.S01E01.mkv")
            let subtitle = season.appending(path: "Show.S01E01.en.vtt")
            let episodes = (2...12).map { season.appending(path: String(format: "Show.S01E%02d.mkv", $0)) }
            let later = folder.appending(path: "Season 2/Show.S02E01.mkv")
            let latest = folder.appending(path: "Season 10/Show.S10E01.mkv")
            let trailer = folder.appending(path: "Trailer.mp4")
            // Formats the matcher knows beyond the library check's list.
            let others = ["Camcorder.MTS", "Clip.ogv", "Phone.3gp"].map { folder.appending(path: $0) }
            let looseImage = scratch.appending(path: "backdrop.PNG")
            let looseText = scratch.appending(path: "readme.TXT")
            let outside = scratch.appending(path: "Outside.S01E13.mkv")
            // Sidecars, hidden files, DVD pieces and package contents that a folder drop leaves out.
            let ignored = ["poster.HEIC", "Show.nfo", "Show.S01E01.rar", "Show.S01E01.r00", "Show.S01E01.par2",
                           "Show.S01E01.sfv", "Show.torrent", "Show.url", "theme.mp3", "Thumbs.db",
                           "Show.S01E01.mkv.part", ".hidden.mkv", "._Show.S01E01.mkv", ".@__thumb/Show.S01E01.mkv",
                           "Bonus.app/Contents/Clip.mkv", "VIDEO_TS/VTS_01_1.VOB"].map { season.appending(path: $0) }
            try touch([video, subtitle, later, latest, trailer, looseImage, looseText, outside] + others + episodes + ignored)
            try fm.createSymbolicLink(at: season.appending(path: "Linked.S01E13.mkv"), withDestinationURL: outside)
            let (queue, defaults, suite) = try makeQueue("folder-import")
            defer { defaults.removePersistentDomain(forName: suite) }
            await queue.add([folder, video, looseImage, looseText])
            let paths = queue.rows.map(\.id.path)
            precondition(paths == (others + [subtitle, video] + episodes + [later, latest, trailer]).map(\.path),
                         "Unexpected files or order queued from mixed drop: \(paths)")
            precondition(queue.importNote == nil && queue.message == nil, "Ignored files should not produce a warning")
        }

        // Unreadable subfolders and multi-line names inside a dropped folder are reported.
        do {
            let folder = scratch.appending(path: "Partly readable")
            let good = folder.appending(path: "Good.S01E01.mkv")
            let locked = folder.appending(path: "Locked")
            try touch([good, locked.appending(path: "Inside.S01E02.mkv"), folder.appending(path: "Two\nLines.mkv")])
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
            let (queue, defaults, suite) = try makeQueue("folder-errors")
            defer { defaults.removePersistentDomain(forName: suite) }
            await queue.add([folder])
            precondition(queue.rows.map(\.id.path) == [good.path], "Unexpected rows: \(queue.rows.map(\.id.path))")
            precondition(queue.importNote?.hasPrefix("2 items could not be added") == true,
                         "Unexpected note: \(queue.importNote ?? "nil")")
        }

        // A drop with nothing to queue says so: only skipped files, a package, or an empty folder.
        do {
            let poster = scratch.appending(path: "poster.jpg")
            let notes = scratch.appending(path: "notes.txt")
            let app = scratch.appending(path: "Player.app")
            let empty = scratch.appending(path: "Nothing inside")
            // Picked files follow the folder rule too, as when a release folder's contents are dragged in.
            let archive = scratch.appending(path: "Show.S01E01.rar")
            let thumbs = scratch.appending(path: "Thumbs.db")
            try touch([poster, notes, archive, thumbs, app.appending(path: "Contents/Movie.mkv")])
            try fm.createDirectory(at: empty, withIntermediateDirectories: false)
            let (queue, defaults, suite) = try makeQueue("nothing-to-add")
            defer { defaults.removePersistentDomain(forName: suite) }
            await queue.add([poster, notes, archive, thumbs, app])
            precondition(queue.rows.isEmpty)
            precondition(queue.importNote == "No video or subtitle files to add. 5 items were skipped.",
                         "Unexpected note: \(queue.importNote ?? "nil")")
            await queue.add([empty])
            precondition(queue.rows.isEmpty)
            precondition(queue.importNote == "No video or subtitle files to add.",
                         "Unexpected note: \(queue.importNote ?? "nil")")
            // A link isn't a local file, whatever its name ends in.
            await queue.add([URL(string: "https://example.com/cover.jpg")!])
            precondition(queue.importNote?.hasPrefix("1 item could not be added") == true,
                         "Unexpected note: \(queue.importNote ?? "nil")")
        }

        // The destination guard resolves destinations at drop time, so one that came online after launch
        // through a symlinked path still counts, and the destination can't change while an add is pending.
        do {
            let physical = scratch.appending(path: "Physical")
            let alias = scratch.appending(path: "Alias")
            try fm.createDirectory(at: physical, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: alias, withDestinationURL: physical)
            let suite = "dev.namebot.regressions.late-destination.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                preconditionFailure("Unable to create test UserDefaults")
            }
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(alias.appending(path: "Library").path, forKey: Preset.episodes.destinationKey)
            let queue = RenameQueue(defaults: defaults)
            try touch([physical.appending(path: "Library/Show/Show.S01E01.mkv")])
            await queue.add([physical])
            precondition(queue.rows.isEmpty, "Late destination was scanned: \(queue.rows.map(\.id.path))")
            precondition(queue.importNote?.hasPrefix("A folder that is or contains a destination folder") == true,
                         "Unexpected note: \(queue.importNote ?? "nil")")

            let pending = scratch.appending(path: "Pending drop")
            try touch([pending.appending(path: "Pending (2020).mkv")])
            let addTask = Task { await queue.add([pending]) }
            for _ in 0..<1000 where !queue.isAdding { await Task.yield() }
            // The add's completion needs the main actor, so it can't run before the call below.
            precondition(queue.isAdding, "The add never started")
            do {
                try queue.setDestination(pending)
                preconditionFailure("The destination changed while an add was pending")
            } catch is RenameIssue {}
            await addTask.value
            precondition(queue.rows.count == 1 && !queue.isAdding)
            try queue.setDestination(pending)
        }

        // A preview started during an add waits for it and keeps the add's note beside its own message.
        do {
            let existing = scratch.appending(path: "Existing (2019).mkv")
            let dropped = scratch.appending(path: "Overlap drop/Dropped (2020).mkv")
            try touch([existing, dropped])
            let script = try writeScript("mock-overlap.sh", body: MatcherFixture.script([
                .init(existing, path: "Movies/Existing (2019)/Existing (2019).mkv"),
                .init(dropped, path: "Movies/Dropped (2020)/Dropped (2020).mkv"),
            ]))
            let (queue, defaults, suite) = try makeQueue("preview-during-add")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(library)
            await queue.add([existing])
            let addTask = Task {
                await queue.add([dropped.deletingLastPathComponent(), URL(string: "https://example.com/x")!])
            }
            for _ in 0..<1000 where !queue.isAdding { await Task.yield() }
            precondition(queue.isAdding, "The add never started")
            await queue.preview(executable: script)
            await addTask.value
            precondition(queue.rows.map(\.path) == ["Movies/Existing (2019)/Existing (2019).mkv",
                                                    "Movies/Dropped (2020)/Dropped (2020).mkv"],
                         "Unexpected preview: \(queue.rows.map(\.path))")
            precondition(queue.importNote?.hasPrefix("1 item could not be added") == true,
                         "Preview erased the add's note: \(queue.importNote ?? "nil")")
        }

        // 1. Overlapping source/target moves (chains, cycles, skipped source, and source stamp drift)
        do {
            let chainDir = library.appending(path: "Chain", directoryHint: .isDirectory)
            try fm.createDirectory(at: chainDir, withIntermediateDirectories: true)
            let fileA = chainDir.appending(path: "A.mkv")
            let fileB = chainDir.appending(path: "B.mkv")
            let fileC = chainDir.appending(path: "C.mkv")
            try Data("CONTENT_A".utf8).write(to: fileA)
            try Data("CONTENT_B".utf8).write(to: fileB)

            // Direct engine test: stale expectedSource must fail.
            let stampA = try FileStamp.read(fileA)!
            let stampB = try FileStamp.read(fileB)!
            _ = try RenameEngine.move(fileA, to: fileB, in: library, expectedSource: stampA, replacing: stampB)
            do {
                _ = try RenameEngine.move(fileB, to: fileC, in: library, expectedSource: stampB, replacing: nil)
                preconditionFailure("Expected move to reject changed source stamp")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("original file changed"))
            }
            precondition(!fm.fileExists(atPath: fileC.path))

            // Restore A and B for queue-level overlap + skipped-source blocking.
            try Data("CONTENT_A".utf8).write(to: fileA)
            try Data("CONTENT_B".utf8).write(to: fileB)
            let script = try writeScript("mock-chain.sh", body: MatcherFixture.script([
                .init(fileA, path: "Chain/B.mkv"),
                .init(fileB, path: "Chain/C.mkv"),
            ]))

            let (queue, defaults, suite) = try makeQueue("chain")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(library)
            await queue.add([fileA, fileB])
            await queue.preview(executable: script)
            // Row A -> B must be blocked because B is a queued source; Row B -> C is ready.
            if case .blocked(let reason) = queue.rows[0].status {
                precondition(reason.contains("queued source"))
            } else {
                preconditionFailure("Expected A->B to be blocked, got \(queue.rows[0].status)")
            }
            precondition(queue.rows[1].status == .ready)

            // Skipping Row B must still keep Row A -> B blocked (B stays untouched).
            await queue.skip(fileB)
            precondition(queue.rows[1].status == .skipped)
            if case .blocked = queue.rows[0].status {} else {
                preconditionFailure("Skipping B must keep A->B blocked, got \(queue.rows[0].status)")
            }
            await queue.moveReady()
            precondition(queue.message?.contains("No files are ready") == true)
            let fileBData = try Data(contentsOf: fileB)
            precondition(fileBData == Data("CONTENT_B".utf8))

            // Unskip Row B, then mutate fileB before moveReady -> final refresh must detect changed source stamp.
            await queue.skip(fileB)
            precondition(queue.rows[1].status == .ready)
            try Data("MODIFIED_B_LONGER".utf8).write(to: fileB)
            await queue.moveReady()
            if case .blocked(let reason) = queue.rows[1].status {
                precondition(reason.contains("changed since preview"))
            } else {
                preconditionFailure("Expected modified source to be blocked, got \(queue.rows[1].status)")
            }
            precondition(!fm.fileExists(atPath: fileC.path))
        }

        // 2 & 3 & 12. Unified relative-path validator & top-down validateParent (no hang, no symlink probe, no ENOTDIR, no NUL/newline)
        do {
            let traversal = URL(filePath: library.path + "/Movies/../outside.mkv")
            do {
                try RenameEngine.validateParent(of: traversal, in: library)
                preconditionFailure("Expected '..' traversal to throw")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("invalid"))
            }

            let blocker = library.appending(path: "BlockedFile")
            try Data("file".utf8).write(to: blocker)
            do {
                try RenameEngine.validateParent(of: blocker.appending(path: "Season 01/Ep1.mkv"), in: library)
                preconditionFailure("Expected file blocker to throw RenameIssue")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("blocked by a file or symbolic link"))
            }

            let secret = scratch.appending(path: "Secret", directoryHint: .isDirectory)
            try fm.createDirectory(at: secret, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secret.path)
            let sym = library.appending(path: "SymMovies")
            try fm.createSymbolicLink(at: sym, withDestinationURL: secret)
            do {
                try RenameEngine.validateParent(of: sym.appending(path: "Sub/Avatar.mkv"), in: library)
                preconditionFailure("Expected symlink blocker to throw RenameIssue without probing Secret")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("blocked by a file or symbolic link"))
            }
            try fm.removeItem(at: sym)

            // NUL byte and line breaks rejected in paths() and validatedRelativeComponents()
            precondition(RenameEngine.validatedRelativeComponents(of: "Movies/Bad\0Name.mkv") == nil)
            precondition(RenameEngine.validatedRelativeComponents(of: "Movies/Bad\nName.mkv") == nil)
            precondition(RenameEngine.validatedRelativeComponents(of: "Movies/Bad\u{2028}Name.mkv") == nil)
            let dummy = scratch.appending(path: "dummy.mkv")
            try Data("x".utf8).write(to: dummy)
            let nul = try JSONDecoder().decode(MatcherReply.self, from:
                MatcherFixture.data([.init(dummy, path: "Movies/Bad\0Name.mkv")]))
            precondition(nul.results(for: [dummy])[dummy]?.validatedPath == nil)
        }

        // 4 & 8. Case-only rename works & verified by directory listing; hardlink remains .sameFile; case-alias dedup & paths() matching
        do {
            let isCaseSensitive = RenameEngine.volumeCaseSensitive(library)
            if !isCaseSensitive {
                let caseDir = library.appending(path: "Movies/Avatar (2009)", directoryHint: .isDirectory)
                try fm.createDirectory(at: caseDir, withIntermediateDirectories: true)
                let lower = caseDir.appending(path: "avatar (2009).mkv")
                let upper = caseDir.appending(path: "Avatar (2009).mkv")
                try Data("video".utf8).write(to: lower)

                // Deduplicate case aliases on add.
                let (qDedup, dDedup, sDedup) = try makeQueue("dedup")
                defer { dDedup.removePersistentDomain(forName: sDedup) }
                try qDedup.setDestination(library)
                await qDedup.add([lower, caseDir.appending(path: "AVATAR (2009).MKV")])
                precondition(qDedup.rows.count == 1, "Case aliases were not deduplicated")
                precondition(qDedup.rows[0].id.lastPathComponent == "avatar (2009).mkv")

                // Case-variant source matching in paths() + ambiguity left unresolved.
                let unexpected = caseDir.appending(path: "AVATAR (2009).MKV")
                let reply = try JSONDecoder().decode(MatcherReply.self, from:
                    MatcherFixture.data([.init(unexpected, path: "Movies/Unexpected.mkv")]))
                precondition(reply.results(for: [lower]).isEmpty, "A reply must name a requested source exactly.")

                // End-to-end case-only rename through RenameQueue + directory listing check.
                let caseScript = try writeScript("mock-case.sh", body: MatcherFixture.script([
                    .init(lower, path: "Movies/Avatar (2009)/Avatar (2009).mkv"),
                ]))
                await qDedup.preview(executable: caseScript)
                precondition(qDedup.rows[0].status == .ready, "Expected case-only rename to be ready, got \(qDedup.rows[0].status)")
                await qDedup.moveReady()
                precondition(qDedup.rows.isEmpty)
                let listing = try fm.contentsOfDirectory(atPath: caseDir.path)
                precondition(listing.contains("Avatar (2009).mkv"), "Directory listing did not update casing: \(listing)")
                precondition(!listing.contains("avatar (2009).mkv"))

                // Distinct hardlink in another folder remains .sameFile (no-op).
                let hardlinkSrc = scratch.appending(path: "HardlinkAvatar.mkv")
                try fm.linkItem(at: upper, to: hardlinkSrc)
                let hlScript = try writeScript("mock-hl.sh", body: MatcherFixture.script([
                    .init(hardlinkSrc, path: "Movies/Avatar (2009)/Avatar (2009).mkv"),
                ]))
                let (qHL, dHL, sHL) = try makeQueue("hardlink")
                defer { dHL.removePersistentDomain(forName: sHL) }
                try qHL.setDestination(library)
                await qHL.add([hardlinkSrc])
                await qHL.preview(executable: hlScript)
                precondition(qHL.rows[0].status == .sameFile, "Expected distinct hardlink to remain .sameFile")
            }
        }

        // 5. Cross-volume staging (forced staging): publishes exclusively, cleans up staged file on conflict, reports if source unlink fails
        do {
            let src = scratch.appending(path: "StagedSource.mkv")
            try Data("STAGED_CONTENT".utf8).write(to: src)
            let srcStamp = try FileStamp.read(src)!
            let dst = library.appending(path: "Staged/Movie.mkv")
            _ = try RenameEngine.move(src, to: dst, in: library, expectedSource: srcStamp, replacing: nil, forceStaging: true)
            precondition(!fm.fileExists(atPath: src.path))
            let stagedData = try Data(contentsOf: dst)
            precondition(stagedData == Data("STAGED_CONTENT".utf8))
            let dirEntries = try fm.contentsOfDirectory(atPath: dst.deletingLastPathComponent().path)
            precondition(dirEntries == ["Movie.mkv"], "Unexpected staging leftovers: \(dirEntries)")

            // Read-only source dir: copy lands at destination, source remains, error reports both.
            let roDir = scratch.appending(path: "ROStage", directoryHint: .isDirectory)
            try fm.createDirectory(at: roDir, withIntermediateDirectories: true)
            let roSrc = roDir.appending(path: "LockedStage.mkv")
            try Data("LOCKED".utf8).write(to: roSrc)
            let roStamp = try FileStamp.read(roSrc)!
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
            let roDst = library.appending(path: "Staged/LockedResult.mkv")
            do {
                _ = try RenameEngine.move(roSrc, to: roDst, in: library, expectedSource: roStamp, replacing: nil, forceStaging: true)
                preconditionFailure("Expected failure when source cannot be unlinked")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("copied to the destination") && issue.message.contains("could not be removed"))
            }
            let lockedData = try Data(contentsOf: roDst)
            precondition(lockedData == Data("LOCKED".utf8))
            precondition(fm.fileExists(atPath: roSrc.path))
        }

        // 6 & 7. No-op drops preserve preview; mutations guarded while preview is in flight
        do {
            let f1 = scratch.appending(path: "Preserve.mkv")
            try Data("p".utf8).write(to: f1)
            let script = try writeScript("mock-preserve.sh", body: MatcherFixture.script([
                .init(f1, path: "Movies/Preserve (2020)/Preserve (2020).mkv"),
            ]))
            let (q, d, s) = try makeQueue("preserve")
            defer { d.removePersistentDomain(forName: s) }
            try q.setDestination(library)
            await q.add([f1])
            await q.preview(executable: script)
            precondition(q.rows[0].path == "Movies/Preserve (2020)/Preserve (2020).mkv")

            // Re-adding an existing file, an empty folder, or a non-file URL preserves preview.
            await q.add([f1])
            precondition(q.rows[0].path == "Movies/Preserve (2020)/Preserve (2020).mkv")
            let empty = scratch.appending(path: "Empty input")
            try fm.createDirectory(at: empty, withIntermediateDirectories: false)
            await q.add([empty, URL(string: "https://example.com")!])
            precondition(q.rows.count == 1)
            precondition(q.rows[0].path == "Movies/Preserve (2020)/Preserve (2020).mkv")
            precondition(q.importNote?.contains("1 item could not be added") == true)

            // Dropping the destination, or a folder that holds it, by any path, adds nothing and says why.
            let up = scratch.appending(path: "Up")
            try fm.createSymbolicLink(at: up, withDestinationURL: scratch)
            defer { try? fm.removeItem(at: up) }
            for drop in [library, scratch, up.appending(path: "Library")] {
                await q.add([f1])
                precondition(q.importNote == nil)
                await q.add([drop])
                precondition(q.rows.count == 1, "Destination drop queued files: \(drop.path)")
                precondition(q.importNote?.hasPrefix("A folder that is or contains a destination folder") == true,
                             "Unexpected note: \(q.importNote ?? "nil")")
            }
            precondition(q.rows[0].path == "Movies/Preserve (2020)/Preserve (2020).mkv")

            // Guard preset and setDestination while preview is in flight.
            let slowScript = try writeScript("mock-slow-guard.sh", body: MatcherFixture.script([
                .init(f1, path: "Movies/Preserve (2020)/Preserve (2020).mkv"),
            ]))
            let altLib = scratch.appending(path: "AltLib", directoryHint: .isDirectory)
            try fm.createDirectory(at: altLib, withIntermediateDirectories: true)
            let task = Task { await q.preview(executable: slowScript) }
            while q.activity == nil { try await Task.sleep(for: .milliseconds(10)) }
            q.preset = .episodes
            precondition(q.preset == .movies, "Preset changed while preview was active")
            do {
                try q.setDestination(altLib)
                preconditionFailure("setDestination succeeded while preview was active")
            } catch is RenameIssue {}
            precondition(q.root?.path == library.path)
            await task.value
            precondition(q.rows[0].status == .ready)
        }

        // 9. keepBoth bases numbering on original path (produces (3), not (2) (2)) and preserves extensionless dotted names
        do {
            let dotted = library.appending(path: "Dr. Strangelove (1964)")
            let dottedAlt = try RenameEngine.keepBoth(dotted, reserved: [], caseSensitive: false)
            precondition(dottedAlt.lastPathComponent == "Dr. Strangelove (1964) (2)", "Got \(dottedAlt.lastPathComponent)")

            let f = scratch.appending(path: "KeepBothSrc.mkv")
            try Data("kb".utf8).write(to: f)
            let script = try writeScript("mock-kb.sh", body: MatcherFixture.script([
                .init(f, path: "KeepBoth.mkv"),
            ]))
            try Data("orig".utf8).write(to: library.appending(path: "KeepBoth.mkv"))
            let (q, d, s) = try makeQueue("kb")
            defer { d.removePersistentDomain(forName: s) }
            try q.setDestination(library)
            await q.add([f])
            await q.preview(executable: script)
            await q.keepBoth(f)
            let alt1 = q.rows[0].target(in: library)!
            precondition(alt1.lastPathComponent == "KeepBoth (2).mkv")
            // A Keep Both sent again once the row is ready, such as a stale menu command, changes nothing.
            await q.keepBoth(f)
            precondition(q.rows[0].target(in: library) == alt1, "Got \(q.rows[0].target(in: library)!.lastPathComponent)")
            try Data("taken".utf8).write(to: alt1)
            // Skip then Include re-checks the row and keeps its numbered name, which now conflicts.
            await q.setSkip([f], to: true)
            await q.setSkip([f], to: false)
            precondition(q.rows[0].status.canKeepBoth && q.rows[0].target(in: library) == alt1,
                         "Got \(q.rows[0].status), \(q.rows[0].target(in: library)!.lastPathComponent)")
            await q.keepBoth(f)
            let alt2 = q.rows[0].target(in: library)!
            precondition(alt2.lastPathComponent == "KeepBoth (3).mkv", "Expected (3), got \(alt2.lastPathComponent)")
        }

        // 10. Saved destination validation in init: resolves reachable symlink, rejects blank/relative, retains offline absolute path
        do {
            let symLib = scratch.appending(path: "SavedSymLib", directoryHint: .isDirectory)
            try fm.createSymbolicLink(at: symLib, withDestinationURL: library)
            let (qSym, dSym, sSym) = try makeQueue("saved-sym", savedPath: symLib.path)
            defer { dSym.removePersistentDomain(forName: sSym) }
            precondition(qSym.root?.path == library.path, "Symlinked saved root was not resolved: \(String(describing: qSym.root))")

            let (qBlank, dBlank, sBlank) = try makeQueue("saved-blank", savedPath: "   ")
            defer { dBlank.removePersistentDomain(forName: sBlank) }
            precondition(qBlank.root == nil)

            let (qRel, dRel, sRel) = try makeQueue("saved-rel", savedPath: "relative/path")
            defer { dRel.removePersistentDomain(forName: sRel) }
            precondition(qRel.root == nil)

            let offline = "/Volumes/NamebotOfflineShare-\(UUID().uuidString)"
            let (qOff, dOff, sOff) = try makeQueue("saved-offline", savedPath: offline)
            defer { dOff.removePersistentDomain(forName: sOff) }
            precondition(qOff.root?.path == offline, "Offline saved root should be retained")
        }

        // 11. Failed move prunes newly created empty parent directories without removing preexisting ones
        do {
            let roDir = scratch.appending(path: "ROPrune", directoryHint: .isDirectory)
            try fm.createDirectory(at: roDir, withIntermediateDirectories: true)
            let roFile = roDir.appending(path: "PruneSrc.mkv")
            try Data("x".utf8).write(to: roFile)
            let roFileStamp = try FileStamp.read(roFile)!
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)

            let existingParent = library.appending(path: "ExistingGroup", directoryHint: .isDirectory)
            try fm.createDirectory(at: existingParent, withIntermediateDirectories: true)
            let newLeaf = existingParent.appending(path: "GhostMovie (2024)", directoryHint: .isDirectory)
            let target = newLeaf.appending(path: "GhostMovie (2024).mkv")
            do {
                _ = try RenameEngine.move(roFile, to: target, in: library, expectedSource: roFileStamp, replacing: nil)
                preconditionFailure("Expected permission error")
            } catch {}
            precondition(!fm.fileExists(atPath: newLeaf.path), "Newly created empty parent was left behind")
            precondition(fm.fileExists(atPath: existingParent.path), "Preexisting parent should remain")

            // Failure during parent creation loop (ENAMETOOLONG on 2nd component) must also prune 1st created parent.
            let longSrc = scratch.appending(path: "LongSrc.mkv")
            try Data("y".utf8).write(to: longSrc)
            let longStamp = try FileStamp.read(longSrc)!
            let firstCreated = library.appending(path: "PruneDuringCreate", directoryHint: .isDirectory)
            let tooLongComponent = String(repeating: "a", count: 300)
            let tooLongTarget = firstCreated.appending(path: tooLongComponent).appending(path: "Movie.mkv")
            do {
                _ = try RenameEngine.move(longSrc, to: tooLongTarget, in: library, expectedSource: longStamp, replacing: nil)
                preconditionFailure("Expected ENAMETOOLONG error")
            } catch {}
            precondition(!fm.fileExists(atPath: firstCreated.path), "First newly created parent leaked after creation-loop error")
        }

        // 13. Matcher process handling: partial match diagnostics + timeout/cancel kills child process too
        do {
            let good = scratch.appending(path: "Good.mkv")
            let bad = scratch.appending(path: "Bad.mkv")
            try Data("g".utf8).write(to: good)
            try Data("b".utf8).write(to: bad)

            let fixture = try MatcherFixture.script([
                .init(good, path: "Movies/Good (2020)/Good (2020).mkv"),
                .init(bad, message: "Failed to identify Bad.mkv"),
            ])
            let partialScript = try writeScript("mock-partial.sh", body: fixture.replacingOccurrences(
                of: "#!/bin/sh\n", with: "#!/bin/sh\n/bin/dd if=/dev/zero bs=65536 count=2 >&2 2>/dev/null\n"
            ))
            let (qPartial, dPartial, sPartial) = try makeQueue("partial")
            defer { dPartial.removePersistentDomain(forName: sPartial) }
            try qPartial.setDestination(library)
            await qPartial.add([good, bad])
            await qPartial.preview(executable: partialScript)
            precondition(qPartial.rows[0].status == .ready)
            precondition(qPartial.rows[1].status == .unmatched)
            precondition(qPartial.message?.contains("Bad.mkv") == true, "Missing partial error detail: \(qPartial.message ?? "nil")")

            let throttled = try writeScript("mock-throttled.sh", body: MatcherFixture.script([
                .init(good, path: "Movies/Good (2020)/Good (2020).mkv"),
            ], error: "TMDB is rate limiting searches. Try again shortly."))
            await qPartial.preview(executable: throttled)
            precondition(qPartial.readyCount == 1 && qPartial.rows[1].status == .queued)
            precondition(qPartial.message?.contains("rate limiting") == true)

            // A drop that adds nothing keeps the preview's warning, and the next drop replaces its note.
            let cover = scratch.appending(path: "Cover.jpg")
            try Data().write(to: cover)
            await qPartial.add([cover])
            precondition(qPartial.message?.contains("rate limiting") == true, "A drop hid the preview warning")
            precondition(qPartial.importNote == "No video or subtitle files to add. 1 item was skipped.")
            await qPartial.add([good])
            precondition(qPartial.importNote == nil && qPartial.message?.contains("rate limiting") == true)

            let failureScript = try writeScript("mock-failure.sh", body: """
            #!/bin/sh
            printf 'fixture diagnostic\\n' >&2
            exit 1
            """)
            do {
                _ = try await RenameEngine.preview([good], preset: .movies, executable: failureScript)
                preconditionFailure("Expected the helper failure")
            } catch {
                precondition(error.localizedDescription.contains("fixture diagnostic"))
            }

            // Timeout kills both launcher script and background child process.
            let pidFile = scratch.appending(path: "child.pid")
            let hangScript = try writeScript("mock-hang.sh", body: """
            #!/bin/sh
            sleep 30 &
            echo $! > "\(pidFile.path)"
            wait
            """)
            do {
                _ = try await RenameEngine.preview([good], preset: .movies, executable: hangScript, timeout: .milliseconds(350))
                preconditionFailure("Expected timeout")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("timed out"))
            }
            let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let childPID = pid_t(pidText)!
            // Give kernel a brief moment to reap killed child.
            try await Task.sleep(for: .milliseconds(100))
            precondition(kill(childPID, 0) != 0 && errno == ESRCH, "Child process \(childPID) survived timeout")

            // Task cancellation kills launcher and child process too.
            let pidFile2 = scratch.appending(path: "child2.pid")
            let hangScript2 = try writeScript("mock-hang2.sh", body: """
            #!/bin/sh
            sleep 30 &
            echo $! > "\(pidFile2.path)"
            wait
            """)
            let cancelTask = Task {
                try await RenameEngine.preview([good], preset: .movies, executable: hangScript2, timeout: .seconds(30))
            }
            while !fm.fileExists(atPath: pidFile2.path) {
                try await Task.sleep(for: .milliseconds(25))
            }
            cancelTask.cancel()
            do {
                _ = try await cancelTask.value
                preconditionFailure("Expected CancellationError")
            } catch is CancellationError {}
            let pidText2 = try String(contentsOf: pidFile2, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let childPID2 = pid_t(pidText2)!
            try await Task.sleep(for: .milliseconds(100))
            precondition(kill(childPID2, 0) != 0 && errno == ESRCH, "Child process \(childPID2) survived cancellation")

            // 14. Launcher exits immediately while orphaned child holds stdout open: timeout must stay bounded and kill child.
            let orphanPIDFile = scratch.appending(path: "orphan.pid")
            let orphanScript = try writeScript("mock-orphan.sh", body: """
            #!/bin/sh
            sleep 30 &
            echo $! > "\(orphanPIDFile.path)"
            exit 0
            """)
            let started = ContinuousClock.now
            do {
                _ = try await RenameEngine.preview([good], preset: .movies, executable: orphanScript, timeout: .milliseconds(150))
                preconditionFailure("Expected bounded timeout when launcher exits leaving child holding pipe")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("timed out"))
            }
            let elapsed = ContinuousClock.now - started
            precondition(elapsed < .seconds(2), "Orphan timeout waited too long: \(elapsed)")
            let orphanText = try String(contentsOf: orphanPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let orphanPID = pid_t(orphanText)!
            try await Task.sleep(for: .milliseconds(100))
            precondition(kill(orphanPID, 0) != 0 && errno == ESRCH, "Orphan child \(orphanPID) survived pgroup timeout")
        }

        do {
            var request = MatcherRequest(.search, preset: .movies, sources: [])
            request.query = String(repeating: "a", count: 350_000)
            let reader = try writeScript("mock-stdin-reader.sh", body: """
            #!/bin/sh
            [ "$#" -eq 0 ] || exit 1
            [ -z "$NAMEBOT_TMDB_TOKEN" ] || exit 1
            count=$(/usr/bin/wc -c)
            [ "$count" -gt 350000 ] || exit 1
            printf '{"rows":[]}\\n'
            """)
            let large = try await RenameEngine.match(request, executable: reader)
            precondition(large.rows.isEmpty)

            let earlyExit = try writeScript("mock-stdin-closed.sh", body: """
            #!/bin/sh
            exec 0<&-
            printf '{"error":"fixture rejected request","rows":[]}\\n'
            """)
            do {
                _ = try await RenameEngine.match(request, executable: earlyExit)
                preconditionFailure("Expected a matcher error after early stdin closure")
            } catch let issue as RenameIssue {
                precondition(issue.message == "fixture rejected request")
            }

            let blocked = try writeScript("mock-stdin-blocked.sh", body: "#!/bin/sh\n/bin/sleep 30\n")
            do {
                _ = try await RenameEngine.match(request, executable: blocked, timeout: .milliseconds(150))
                preconditionFailure("Expected a timeout while waiting to write the full matcher input")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("timed out"))
            }
        }

        // 15. Concurrent add() calls and add() racing with preview() must not drop files.
        do {
            let c1 = scratch.appending(path: "Concurrent1.mkv")
            let c2 = scratch.appending(path: "Concurrent2.mkv")
            try Data("1".utf8).write(to: c1)
            try Data("2".utf8).write(to: c2)
            let (q, d, s) = try makeQueue("concurrent-add")
            defer { d.removePersistentDomain(forName: s) }
            try q.setDestination(library)
            async let a1: Void = q.add([c1])
            async let a2: Void = q.add([c2])
            _ = await (a1, a2)
            precondition(q.rows.count == 2, "Concurrent add dropped a file: \(q.rows.map(\.id.lastPathComponent))")

            // Add vs Preview race: start add([c3]) while c1 is already queued, immediately start preview().
            let c3 = scratch.appending(path: "LateAdded.mkv")
            try Data("3".utf8).write(to: c3)
            let bothScript = try writeScript("mock-add-preview.sh", body: MatcherFixture.script([
                .init(c1, path: "Movies/C1.mkv"),
                .init(c2, path: "Movies/C2.mkv"),
                .init(c3, path: "Movies/C3.mkv"),
            ]))
            let addTask = Task { await q.add([c3]) }
            let previewTask = Task { await q.preview(executable: bothScript) }
            await addTask.value
            await previewTask.value
            precondition(q.rows.count == 3, "Add vs Preview dropped a file: \(q.rows.map(\.id.lastPathComponent))")
            precondition(q.readyCount == 3, "Expected all 3 files previewed, got readyCount=\(q.readyCount)")
        }

        // 17. Cancelling a SIGTERM-ignoring child must not block MainActor and still kills child via SIGKILL.
        do {
            let good = scratch.appending(path: "Good.mkv")
            let ignorePIDFile = scratch.appending(path: "ignore-term.pid")
            let ignoreScript = try writeScript("mock-ignore-term.sh", body: """
            #!/bin/sh
            trap '' TERM
            echo $$ > "\(ignorePIDFile.path)"
            sleep 30
            """)
            let cancelTask = Task {
                try await RenameEngine.preview([good], preset: .movies, executable: ignoreScript, timeout: .seconds(30))
            }
            while !fm.fileExists(atPath: ignorePIDFile.path) {
                try await Task.sleep(for: .milliseconds(25))
            }
            let cancelStart = ContinuousClock.now
            cancelTask.cancel()
            let cancelReturnDuration = ContinuousClock.now - cancelStart
            precondition(cancelReturnDuration < .milliseconds(50), "cancel() blocked MainActor for \(cancelReturnDuration)")
            do {
                _ = try await cancelTask.value
                preconditionFailure("Expected CancellationError")
            } catch is CancellationError {}
            let pidStr = try String(contentsOf: ignorePIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let ignoredPID = pid_t(pidStr)!
            try await Task.sleep(for: .milliseconds(100))
            precondition(kill(ignoredPID, 0) != 0 && errno == ESRCH, "SIGTERM-ignoring child \(ignoredPID) survived SIGKILL")

            // 18. Calling startPreview() twice before the first task starts must keep the cancel handle valid.
            let slowPreviewScript = try writeScript("mock-double-start.sh", body: MatcherFixture.script([
                .init(good, path: "Movies/Good (2020)/Good (2020).mkv"),
            ], pause: 5))
            let (qDouble, dDouble, sDouble) = try makeQueue("double-start")
            defer { dDouble.removePersistentDomain(forName: sDouble) }
            try qDouble.setDestination(library)
            await qDouble.add([good])
            qDouble.startPreview(executable: slowPreviewScript)
            qDouble.startPreview(executable: slowPreviewScript)
            while qDouble.activity == nil { try await Task.sleep(for: .milliseconds(10)) }
            qDouble.cancelActivity()
            while qDouble.activity != nil { try await Task.sleep(for: .milliseconds(10)) }
            precondition(qDouble.message == "Preview cancelled.", "Expected cancelled message, got \(qDouble.message ?? "nil")")
            precondition(qDouble.readyCount == 0, "Expected 0 ready rows after double start + cancel, got \(qDouble.readyCount)")
        }

        // 16. Case-only rename in write+exec-only (0300, unlistable) directory succeeds without reporting failure.
        do {
            if !RenameEngine.volumeCaseSensitive(library) {
                let writeOnlyDir = library.appending(path: "CaseWriteOnly", directoryHint: .isDirectory)
                try fm.createDirectory(at: writeOnlyDir, withIntermediateDirectories: true)
                let low = writeOnlyDir.appending(path: "low.mkv")
                let cap = writeOnlyDir.appending(path: "Low.mkv")
                try Data("wo".utf8).write(to: low)
                let stamp = try FileStamp.read(low)!
                try fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: writeOnlyDir.path)
                let outcome = try RenameEngine.move(low, to: cap, in: library, expectedSource: stamp, replacing: nil)
                precondition(outcome.backup == nil)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: writeOnlyDir.path)
                let entries = try fm.contentsOfDirectory(atPath: writeOnlyDir.path)
                precondition(entries == ["Low.mkv"], "Unexpected entries after 0300 case-only rename: \(entries)")
            }
        }

        // Two remakes are available for selection, and the chosen path uses the ordinary move checks.
        do {
            let source = scratch.appending(path: "Quantum.Leap.S01E01.mkv")
            try Data("new series fixture".utf8).write(to: source)
            let older = MediaMatch(id: 4018, title: "Quantum Leap", year: 1989,
                                   posterPath: "/older.jpg", imdbId: "tt0096684", overview: nil)
            let newer = MediaMatch(id: 2022, title: "Quantum Leap", year: 2022,
                                   posterPath: "/newer.jpg", imdbId: "tt17043230", overview: nil)
            let first = RenameRow(id: source)
            var second = RenameRow(id: scratch.appending(path: "Quantum.Leap.S01E02.mkv"))
            second.status = .unmatched
            var excluded = RenameRow(id: scratch.appending(path: "excluded.mkv"))
            excluded.skip = true
            var resolved = RenameRow(id: scratch.appending(path: "resolved.mkv"))
            resolved.selectedMatchID = older.id
            resolved.status = .ready
            let third = RenameRow(id: scratch.appending(path: "Quantum.Leap.S01E03.mkv"))
            let rows = [first, excluded, second, resolved, third]
            var review = MatchReview(startingAt: second, in: rows)
            precondition(review.rows.map(\.id) == [second.id, third.id, first.id])
            precondition(review.selection(in: [older, newer], preset: .episodes) == nil)
            precondition(review.selection(in: [older, newer], preset: .episodes, suggestedID: older.id) == older.id)
            precondition(review.selection(in: [older, newer], preset: .movies, suggestedID: 999) == nil)
            review.advance(confirmedID: newer.id)
            precondition(review.row.id == third.id && review.hasNext)
            precondition(review.selection(in: [older, newer], preset: .episodes) == newer.id)
            precondition(review.selection(in: [older, newer], preset: .episodes, suggestedID: older.id) == newer.id)
            precondition(review.selection(in: [older, newer], preset: .movies) == nil)
            precondition(review.selection(in: [], preset: .episodes) == nil)
            review.advance(confirmedID: nil)
            precondition(review.row.id == first.id && !review.hasNext)
            precondition(review.selection(in: [older, newer], preset: .episodes) == newer.id)
            precondition(!MatchReview(startingAt: resolved, in: rows).hasNext)
            let path = "TV Shows/Quantum Leap {tmdb-2022}/Season 01/Quantum Leap - S01E01 - July 13, 1985.mkv"
            let shortlist = try writeScript("shortlist.sh", body: MatcherFixture.script([
                .init(source, matches: [older, newer])
            ]))
            let picked = try writeScript("picked.sh", body: MatcherFixture.script([
                .init(source, path: path, matches: [newer], selectedId: newer.id)
            ]))
            let (queue, defaults, suite) = try makeQueue("remake-picker")
            defer { defaults.removePersistentDomain(forName: suite) }
            queue.preset = .episodes
            await queue.add([source])
            do {
                try await queue.chooseMatch(newer.id, for: source, candidates: [older, newer],
                                            season: nil, episode: nil, executable: picked)
                preconditionFailure("Confirmed a match without a destination")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("Choose a destination folder"))
            }
            precondition(queue.rows[0].path == nil && queue.rows[0].selectedMatchID == nil)
            try queue.setDestination(library)
            let lookup = try await queue.searchMatches(for: source, query: nil, executable: shortlist)
            precondition(lookup.matches == [older, newer] && queue.rows[0].status == .queued)
            queue.skipMatchForNow(source, lookup: nil)
            precondition(queue.rows[0].status == .unmatched && queue.rows[0].needsPickerLookup)
            let empty = MatcherReply.Row(source: source.path, matches: [], selectedId: nil, path: nil, message: nil)
            queue.skipMatchForNow(source, lookup: empty)
            precondition(!queue.rows[0].needsPickerLookup && queue.rows[0].matchMessage == empty.reviewMessage)
            let invalid = MatcherReply.Row(source: source.path, matches: [older, newer], selectedId: older.id,
                                           path: "../outside", message: nil)
            precondition(invalid.suggestedMatchID == nil)
            let suggested = MatcherReply.Row(source: source.path, matches: [older, newer], selectedId: newer.id,
                                             path: path, message: nil)
            queue.skipMatchForNow(source, lookup: suggested)
            let skipped = queue.rows[0]
            precondition(skipped.status == .unmatched && !skipped.skip && skipped.path == nil && skipped.selectedMatchID == nil)
            precondition(skipped.matches == [older, newer] && skipped.suggestedMatchID == newer.id && !skipped.needsPickerLookup)
            await queue.preview(executable: shortlist)
            precondition(queue.rows[0].suggestedMatchID == nil && !queue.rows[0].hasCompletedPickerLookup)
            precondition(queue.rows.first?.matches == [older, newer] && queue.readyCount == 0)
            precondition(queue.rows.first?.matches.first?.poster?.host == "image.tmdb.org")
            try await queue.chooseMatch(newer.id, for: source, candidates: [older, newer],
                                        season: nil, episode: nil, executable: picked)
            precondition(queue.rows.first?.path == path && queue.readyCount == 1)
            precondition(fm.fileExists(atPath: source.path))
            await queue.moveReady()
            let moved = try Data(contentsOf: library.appending(path: path))
            precondition(moved == Data("new series fixture".utf8))
            precondition(!fm.fileExists(atPath: source.path))
        }

        do {
            let source = scratch.appending(path: "Picker.mkv")
            let other = scratch.appending(path: "PickerOther.mkv")
            let added = scratch.appending(path: "PickerAdded.mkv")
            for file in [source, other, added] { try Data("fixture".utf8).write(to: file) }
            let match = MediaMatch(id: 22, title: "Picker", year: nil, posterPath: nil,
                                   imdbId: nil, overview: nil)
            let invalid = try writeScript("mock-picker-warning.sh", body: MatcherFixture.script([
                .init(source, path: "../outside.mkv", matches: [match], selectedId: match.id),
                .init(other, message: "Another file needs attention"),
            ]))
            let selected = try writeScript("mock-picker-selected.sh", body: MatcherFixture.script([
                .init(source, path: "Movies/Picker.mkv", matches: [match], selectedId: match.id),
            ]))
            let (queue, defaults, suite) = try makeQueue("picker-state")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(library)
            await queue.add([source, other])
            await queue.preview(executable: invalid)
            precondition(queue.readyCount == 0 && queue.rows[0].selectedMatchID == nil)
            precondition(queue.rows[0].matchMessage?.contains("invalid destination") == true)
            precondition(queue.message?.contains("invalid destination") == true)

            await queue.skip(source)
            await queue.skip(source)
            precondition(queue.rows[0].status == .unmatched)
            await queue.skip(source)
            try await queue.chooseMatch(match.id, for: source, candidates: [match],
                                        season: nil, episode: nil, executable: selected)
            precondition(queue.rows[0].status == .skipped && queue.readyCount == 0)
            precondition(queue.rows[0].matchMessage == nil)
            precondition(queue.message == "PickerOther.mkv: Another file needs attention")

            let addTask = Task { await queue.add([added]) }
            await Task.yield()
            try await queue.chooseMatch(match.id, for: source, candidates: [match],
                                        season: nil, episode: nil, executable: selected)
            await addTask.value
            precondition(queue.rows.count == 3)
            precondition(queue.rows[0].status == .skipped && queue.rows[0].path == "Movies/Picker.mkv")
            await queue.skip(source)
            precondition(queue.readyCount == 1)

            let slow = try writeScript("mock-picker-search.sh", body: MatcherFixture.script([
                .init(source, matches: [match]),
            ], pause: 5))
            let search = Task {
                try await queue.searchMatches(for: source, query: "Picker", executable: slow)
            }
            while queue.activity == nil { await Task.yield() }
            do {
                _ = try await queue.searchMatches(for: source, query: "Picker", executable: slow)
                preconditionFailure("Expected a busy search error")
            } catch let issue as RenameIssue {
                precondition(issue.message.contains("current Namebot operation"))
            }
            search.cancel()
            do {
                _ = try await search.value
                preconditionFailure("Expected picker search cancellation")
            } catch is CancellationError {}
            precondition(queue.activity == nil && queue.readyCount == 1)
        }

        // The same movie already in the library, in either layout, needs review before moving.
        do {
            let lib = scratch.appending(path: "SameMovie", directoryHint: .isDirectory)
            let movies = lib.appending(path: "Movies", directoryHint: .isDirectory)
            let folderCopy = movies.appending(path: "Avatar (2009) {tmdb-19995}", directoryHint: .isDirectory)
            try fm.createDirectory(at: folderCopy, withIntermediateDirectories: true)
            try Data("old release".utf8).write(to: folderCopy.appending(path: "Avatar (2009).mkv"))
            // A longer ID that starts with the same digits must not match.
            try Data("sequel".utf8).write(to: movies.appending(path: "Avatar 2 (2022) {tmdb-199950}.mkv"))
            let incoming = scratch.appending(path: "Avatar.2009.2160p.mkv")
            let subtitle = scratch.appending(path: "Avatar.2009.en.srt")
            try Data("new release".utf8).write(to: incoming)
            try Data("subs".utf8).write(to: subtitle)
            let flat = "Movies/Avatar (2009) {tmdb-19995}.mkv"
            let script = try writeScript("same-movie.sh", body: MatcherFixture.script([
                .init(incoming, path: flat, selectedId: 19995),
                .init(subtitle, path: "Movies/Avatar (2009) {tmdb-19995}.en.srt", selectedId: 19995),
            ]))
            let (queue, defaults, suite) = try makeQueue("same-movie")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(lib)
            await queue.add([incoming, subtitle])
            await queue.preview(executable: script)
            guard case let .inLibrary(copy) = queue.rows[0].status else {
                preconditionFailure("Expected the folder copy to be flagged, got \(queue.rows[0].status)")
            }
            precondition(copy.url.lastPathComponent == folderCopy.lastPathComponent)
            precondition(queue.rows[1].status == .ready, "Subtitles for a movie in the library are not duplicates")
            precondition(queue.readyCount == 1)

            await queue.keepBoth(incoming)
            precondition(queue.rows[0].status == .ready && queue.readyCount == 2)

            await queue.preview(executable: script)
            precondition(queue.rows[0].status == .inLibrary(copy), "A new preview asks again")
            await queue.replace([incoming: .inLibrary(copy)])
            precondition(queue.rows[0].status == .replacing && queue.readyCount == 2)
            // A backup folder that a failed replacement left in the same folder gets recorded too.
            let stray = movies.appending(path: RenameEngine.previousCopyPrefix + UUID().uuidString, directoryHint: .isDirectory)
                .appending(path: UUID().uuidString)
            try touch([stray])
            await queue.moveReady()
            precondition((try? Data(contentsOf: lib.appending(path: flat))) == Data("new release".utf8))
            precondition(!fm.fileExists(atPath: folderCopy.path))
            let backups = try fm.contentsOfDirectory(atPath: movies.path)
                .filter { $0.hasPrefix(".Namebot Replaced ") && $0 != stray.deletingLastPathComponent().lastPathComponent }
            precondition(backups.count == 1, "Expected one backup folder, got \(backups)")
            let saved = movies.appending(path: backups[0]).appending(path: folderCopy.lastPathComponent)
                .appending(path: "Avatar (2009).mkv")
            precondition((try? Data(contentsOf: saved)) == Data("old release".utf8))
            precondition(queue.message?.contains("Previous copy saved at") == true, queue.message ?? "nil")
            // File › Previous Copies… finds it through the backup folder recorded after the move, below the destination's
            // top level. Both presets point inside the scratch folder, so the listing never reads a real library.
            queue.preset = .episodes
            try queue.setDestination(lib)
            let listed = await queue.previousCopies()
            precondition(Set(listed.map(\.url.lastPathComponent)) == [folderCopy.lastPathComponent, stray.lastPathComponent],
                         "Got \(listed)")
            precondition(listed.first { $0.url.lastPathComponent == folderCopy.lastPathComponent }?.size
                         == Int64("old release".utf8.count))
            precondition(listed.first { $0.isIncoming }?.url.lastPathComponent == stray.lastPathComponent)
            let recorded = defaults.stringArray(forKey: "previousCopyFolders") ?? []
            precondition(recorded.count == 2 && Set(recorded).count == 2, "Recorded \(recorded)")

            // A source already inside its tagged movie folder is reorganized, not flagged as its own copy.
            let heatFolder = movies.appending(path: "Heat (1995) {tmdb-949}", directoryHint: .isDirectory)
            try fm.createDirectory(at: heatFolder, withIntermediateDirectories: true)
            let heat = heatFolder.appending(path: "Heat (1995).mkv")
            try Data("heat".utf8).write(to: heat)
            let show = lib.appending(path: "TV Shows/Firefly {tmdb-1437}/Season 01", directoryHint: .isDirectory)
            try fm.createDirectory(at: show, withIntermediateDirectories: true)
            try Data("ep1".utf8).write(to: show.appending(path: "Firefly - S01E01.mkv"))
            let episode = scratch.appending(path: "Firefly.S01E02.mkv")
            try Data("ep2".utf8).write(to: episode)
            let inside = try writeScript("same-movie-inside.sh", body: MatcherFixture.script([
                .init(heat, path: "Movies/Heat (1995) {tmdb-949}.mkv", selectedId: 949),
            ]))
            let tv = try writeScript("same-movie-tv.sh", body: MatcherFixture.script([
                .init(episode, path: "TV Shows/Firefly {tmdb-1437}/Season 01/Firefly - S01E02.mkv", selectedId: 1437),
            ]))
            let (other, otherDefaults, otherSuite) = try makeQueue("same-movie-inside")
            defer { otherDefaults.removePersistentDomain(forName: otherSuite) }
            try other.setDestination(lib)
            await other.add([heat])
            await other.preview(executable: inside)
            precondition(other.rows[0].status == .ready, "Got \(other.rows[0].status)")
            await other.remove(heat)
            other.preset = .episodes
            try other.setDestination(lib)
            await other.add([episode])
            await other.preview(executable: tv)
            precondition(other.rows[0].status == .ready, "Episodes in a tagged show folder are not duplicates")
        }

        // The naming format reaches the matcher, and a format change blocks moving a stale preview.
        do {
            let source = scratch.appending(path: "Format.Guard.mkv")
            try Data("format".utf8).write(to: source)
            let capture = scratch.appending(path: "format-request.json")
            let body = try MatcherFixture.script([.init(source, path: "Movies/Format Guard.mkv", selectedId: 5)])
                .replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\n/bin/cat > '\(capture.path)'\n")
            let script = try writeScript("format-guard.sh", body: body)
            let (queue, defaults, suite) = try makeQueue("format-guard")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(library)
            await queue.add([source])
            await queue.preview(executable: script)
            let sent = try JSONSerialization.jsonObject(with: Data(contentsOf: capture)) as? [String: Any]
            precondition(sent?["format"] as? String == Preset.movies.defaultFormat, "Sent \(sent ?? [:])")
            precondition(queue.readyCount == 1)
            defaults.set("Movies/{title}", forKey: Preset.movies.formatKey)
            await queue.moveReady()
            precondition(queue.readyCount == 0 && fm.fileExists(atPath: source.path))
            precondition(queue.message?.contains("naming format changed") == true, queue.message ?? "nil")
            await queue.preview(executable: script)
            let resent = try JSONSerialization.jsonObject(with: Data(contentsOf: capture)) as? [String: Any]
            precondition(resent?["format"] as? String == "Movies/{title}")
        }

        // Replacing on the same volume renames the source instead of copying it.
        do {
            let dir = library.appending(path: "SameVolumeReplace", directoryHint: .isDirectory)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let source = dir.appending(path: "incoming.mkv")
            let target = dir.appending(path: "Movie.mkv")
            try Data("new".utf8).write(to: source)
            try Data("old".utf8).write(to: target)
            let sourceStamp = try FileStamp.read(source)!
            let outcome = try RenameEngine.move(source, to: target, in: library, expectedSource: sourceStamp,
                                                replacing: try FileStamp.read(target))
            precondition((try? FileStamp.read(target))?.inode == sourceStamp.inode, "Expected a rename, not a copy")
            precondition(!fm.fileExists(atPath: source.path))
            precondition((try? Data(contentsOf: outcome.backup!)) == Data("old".utf8))

            // When the rename is impossible, nothing changes and no stage folder is left behind.
            let lockedDir = scratch.appending(path: "LockedSource", directoryHint: .isDirectory)
            try fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
            let locked = lockedDir.appending(path: "locked.mkv")
            try Data("locked".utf8).write(to: locked)
            let lockedStamp = try FileStamp.read(locked)!
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }
            let before = try fm.contentsOfDirectory(atPath: dir.path).sorted()
            do {
                _ = try RenameEngine.move(locked, to: target, in: library, expectedSource: lockedStamp,
                                          replacing: try FileStamp.read(target))
                preconditionFailure("Expected the locked source to fail")
            } catch {}
            precondition((try? Data(contentsOf: target)) == Data("new".utf8))
            precondition((try? Data(contentsOf: locked)) == Data("locked".utf8))
            precondition((try? fm.contentsOfDirectory(atPath: dir.path))?.sorted() == before)

            // A failure after the source was renamed into the stage puts it back and leaves no stage.
            let pinned = dir.appending(path: "Pinned.mkv")
            let mover = dir.appending(path: "mover.mkv")
            try Data("pinned".utf8).write(to: pinned)
            try Data("mover".utf8).write(to: mover)
            let pinnedStamp = try FileStamp.read(pinned)!
            let moverStamp = try FileStamp.read(mover)!
            try fm.setAttributes([.immutable: true], ofItemAtPath: pinned.path)
            defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: pinned.path) }
            let beforeFailure = try fm.contentsOfDirectory(atPath: dir.path).sorted()
            do {
                _ = try RenameEngine.move(mover, to: pinned, in: library, expectedSource: moverStamp,
                                          replacing: pinnedStamp)
                preconditionFailure("Expected the immutable target to fail")
            } catch {}
            precondition((try? Data(contentsOf: mover)) == Data("mover".utf8), "The source must be put back")
            precondition((try? Data(contentsOf: pinned)) == Data("pinned".utf8))
            precondition((try? fm.contentsOfDirectory(atPath: dir.path))?.sorted() == beforeFailure)
        }

        // Keep Both on a tagged movie, a copy that holds another queued file, root-level formats, and Skip.
        do {
            let lib = scratch.appending(path: "SameMovieEdges", directoryHint: .isDirectory)
            let movies = lib.appending(path: "Movies", directoryHint: .isDirectory)
            try fm.createDirectory(at: movies, withIntermediateDirectories: true)
            let flat = "Movies/Heat (1995) {tmdb-949}.mkv"
            try Data("old heat".utf8).write(to: lib.appending(path: flat))
            let directors = scratch.appending(path: "Heat.1995.DC.mkv")
            try Data("dc".utf8).write(to: directors)
            let script = try writeScript("same-movie-keepboth.sh", body: MatcherFixture.script([
                .init(directors, path: flat, selectedId: 949),
            ]))
            let (queue, defaults, suite) = try makeQueue("same-movie-edges")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(lib)
            await queue.add([directors])
            await queue.preview(executable: script)
            guard case .existing = queue.rows[0].status else {
                preconditionFailure("Expected the exact flat path to exist, got \(queue.rows[0].status)")
            }
            await queue.keepBoth(directors)
            precondition(queue.rows[0].status == .ready, "Keep Both must not bounce to in-library: \(queue.rows[0].status)")
            precondition(queue.rows[0].target(in: lib)?.lastPathComponent == "Heat (1995) {tmdb-949} (2).mkv")
            await queue.remove(directors)

            // The old movie folder holds a queued subtitle, so it can be kept beside but not replaced.
            let folder = movies.appending(path: "Ronin (1998) {tmdb-8195}", directoryHint: .isDirectory)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("old ronin".utf8).write(to: folder.appending(path: "Ronin (1998).mkv"))
            let oldSubtitle = folder.appending(path: "Ronin (1998).en.srt")
            try Data("subs".utf8).write(to: oldSubtitle)
            let ronin = scratch.appending(path: "Ronin.1998.mkv")
            try Data("new ronin".utf8).write(to: ronin)
            let roninScript = try writeScript("same-movie-holds.sh", body: MatcherFixture.script([
                .init(ronin, path: "Movies/Ronin (1998) {tmdb-8195}.mkv", selectedId: 8195),
                .init(oldSubtitle, path: "Movies/Ronin (1998) {tmdb-8195}.en.srt", selectedId: 8195),
            ]))
            await queue.add([ronin, oldSubtitle])
            await queue.preview(executable: roninScript)
            await queue.skip(oldSubtitle)
            guard case let .inLibrary(copy) = queue.rows[0].status, copy.holdsQueuedFile else {
                preconditionFailure("Expected a copy that holds a queued file, got \(queue.rows[0].status)")
            }
            await queue.replace([ronin: .inLibrary(copy)])
            precondition(queue.rows[0].retire == nil && queue.rows[0].status == .inLibrary(copy))
            await queue.remove(oldSubtitle)
            guard case let .inLibrary(free) = queue.rows[0].status, !free.holdsQueuedFile else {
                preconditionFailure("Expected a replaceable copy, got \(queue.rows[0].status)")
            }
            await queue.replace([ronin: .inLibrary(free)])
            precondition(queue.rows[0].status == .replacing)
            await queue.skip(ronin)
            await queue.skip(ronin)
            precondition(queue.rows[0].status == .inLibrary(free), "Skip must clear a confirmed Replace")
            await queue.remove(ronin)

            // A format with no folders puts movies at the destination root, and copies there are found.
            try Data("old alien".utf8).write(to: lib.appending(path: "Alien (1979) {tmdb-348}.mkv"))
            let alien = scratch.appending(path: "Alien.1979.mkv")
            try Data("new alien".utf8).write(to: alien)
            let rootScript = try writeScript("same-movie-root.sh", body: MatcherFixture.script([
                .init(alien, path: "Alien {tmdb-348}.mkv", selectedId: 348),
            ]))
            await queue.add([alien])
            await queue.preview(executable: rootScript)
            guard case let .inLibrary(rootCopy) = queue.rows[0].status else {
                preconditionFailure("Expected the root-level copy, got \(queue.rows[0].status)")
            }
            precondition(rootCopy.url.lastPathComponent == "Alien (1979) {tmdb-348}.mkv")
        }

        // Each preset keeps its own destination folder, and it survives a relaunch.
        do {
            let movies = scratch.appending(path: "PresetMovies", directoryHint: .isDirectory)
            let shows = scratch.appending(path: "PresetShows", directoryHint: .isDirectory)
            try fm.createDirectory(at: movies, withIntermediateDirectories: true)
            try fm.createDirectory(at: shows, withIntermediateDirectories: true)
            let (queue, defaults, suite) = try makeQueue("preset-roots")
            defer { defaults.removePersistentDomain(forName: suite) }
            precondition(queue.root == nil)
            try queue.setDestination(movies)
            queue.preset = .episodes
            precondition(queue.root == nil && queue.readyCount == 0, "TV took the Movies folder")
            try queue.setDestination(shows)
            queue.preset = .movies
            precondition(queue.root?.path == movies.path)
            let reopened = RenameQueue(defaults: defaults)
            precondition(reopened.root?.path == movies.path)
            reopened.preset = .episodes
            precondition(reopened.root?.path == shows.path)
        }

        // Actions on a selection: Keep Both, Replace, Skip and Remove apply to several rows at once.
        do {
            let lib = scratch.appending(path: "BulkLib", directoryHint: .isDirectory)
            try fm.createDirectory(at: lib, withIntermediateDirectories: true)
            let names = ["Bulk.A.mkv", "Bulk.B.mkv", "Bulk.C.mkv", "Bulk.D.mkv"]
            let sources = try names.map { name in
                let url = scratch.appending(path: name)
                try Data(name.utf8).write(to: url)
                return url
            }
            try Data("old c".utf8).write(to: lib.appending(path: "C.mkv"))
            try Data("old d".utf8).write(to: lib.appending(path: "D.mkv"))
            let script = try writeScript("bulk.sh", body: MatcherFixture.script([
                .init(sources[0], path: "Same.mkv", selectedId: 1),
                .init(sources[1], path: "Same.mkv", selectedId: 1),
                .init(sources[2], path: "C.mkv", selectedId: 3),
                .init(sources[3], path: "D.mkv", selectedId: 4),
            ]))
            let (queue, defaults, suite) = try makeQueue("bulk")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(lib)
            await queue.add(sources)
            await queue.preview(executable: script)
            precondition(queue.rows[0].status == .duplicate && queue.rows[1].status == .duplicate)

            // Keep Both on both duplicates numbers one and leaves the other on the plain name.
            await queue.keepBoth([sources[0], sources[1]])
            let kept = Set(queue.rows[0...1].map { $0.target(in: lib)!.lastPathComponent })
            precondition(kept == ["Same.mkv", "Same (2).mkv"], "Got \(kept)")
            precondition(queue.rows[0].status == .ready && queue.rows[1].status == .ready)

            // Replace confirms only rows whose status is still what was confirmed.
            guard case let .existing(c) = queue.rows[2].status, case let .existing(d) = queue.rows[3].status else {
                preconditionFailure("Expected two existing files, got \(queue.rows[2].status), \(queue.rows[3].status)")
            }
            try Data("changed d".utf8).write(to: lib.appending(path: "D.mkv"))
            await queue.replace([sources[2]: .existing(c), sources[3]: .existing(d)])
            precondition(queue.rows[2].status == .replacing, "Got \(queue.rows[2].status)")
            precondition(queue.rows[3].status != .replacing, "A file that changed after confirming was replaced")

            await queue.setSkip(Set(sources), to: true)
            precondition(queue.rows.allSatisfy { $0.status == .skipped } && queue.readyCount == 0)
            await queue.setSkip([sources[0], sources[2]], to: false)
            precondition(queue.rows[0].status == .ready && queue.rows[2].status == .existing(c),
                         "Skip clears a confirmed Replace; got \(queue.rows[2].status)")
            await queue.remove([sources[1], sources[3]])
            precondition(queue.rows.map(\.id) == [sources[0], sources[2]])
        }

        // Keep Both on duplicates whose plain name is already taken on disk, or whose movie is already in the library.
        do {
            let lib = scratch.appending(path: "DupLib", directoryHint: .isDirectory)
            try fm.createDirectory(at: lib.appending(path: "Heat (1995) {tmdb-949}", directoryHint: .isDirectory),
                                   withIntermediateDirectories: true)
            try Data("old heat".utf8).write(to: lib.appending(path: "Heat (1995) {tmdb-949}/Heat (1995) {tmdb-949}.mkv"))
            try Data("old avatar".utf8).write(to: lib.appending(path: "Avatar (2009) {tmdb-19995}.mkv"))
            let sources = try ["Avatar.1080p.mkv", "Avatar.2160p.mkv", "Heat.1080p.mkv", "Heat.2160p.mkv"].map { name in
                let url = scratch.appending(path: name)
                try Data(name.utf8).write(to: url)
                return url
            }
            let script = try writeScript("dup-taken.sh", body: MatcherFixture.script([
                .init(sources[0], path: "Avatar (2009) {tmdb-19995}.mkv", selectedId: 19995),
                .init(sources[1], path: "Avatar (2009) {tmdb-19995}.mkv", selectedId: 19995),
                .init(sources[2], path: "Heat (1995) {tmdb-949}.mkv", selectedId: 949),
                .init(sources[3], path: "Heat (1995) {tmdb-949}.mkv", selectedId: 949),
            ]))
            let (queue, defaults, suite) = try makeQueue("dup-taken")
            defer { defaults.removePersistentDomain(forName: suite) }
            try queue.setDestination(lib)
            await queue.add(sources)
            await queue.preview(executable: script)
            precondition(queue.rows.allSatisfy { $0.status == .duplicate }, "Got \(queue.rows.map(\.status))")
            await queue.keepBoth(Set(sources))
            let names = queue.rows.map { $0.target(in: lib)!.lastPathComponent }
            precondition(names == ["Avatar (2009) {tmdb-19995} (2).mkv", "Avatar (2009) {tmdb-19995} (3).mkv",
                                   "Heat (1995) {tmdb-949} (2).mkv", "Heat (1995) {tmdb-949}.mkv"], "Got \(names)")
            precondition(queue.readyCount == 4, "Got \(queue.rows.map(\.status))")
        }

        // Previous Copies lists recorded backups, discovers older ones, and can restore or remove them.
        do {
            let lib = scratch.appending(path: "Previous", directoryHint: .isDirectory)
            func backupFolder(in parent: URL) throws -> URL {
                let folder = parent.appending(path: RenameEngine.previousCopyPrefix + UUID().uuidString, directoryHint: .isDirectory)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                return folder
            }
            // A replaced file and a replaced movie folder at the top of the library; a folder's size counts its files.
            let heat = try backupFolder(in: lib).appending(path: "Heat (1995) {tmdb-949}.mkv")
            try Data("heat".utf8).write(to: heat)
            let alien = try backupFolder(in: lib).appending(path: "Alien (1979) {tmdb-348}", directoryHint: .isDirectory)
            try touch([alien.appending(path: "Alien (1979).mkv")])
            try Data("alien!".utf8).write(to: alien.appending(path: "Alien (1979).mkv"))
            // A failed replacement leaves its incoming file under a bare UUID; it's listed so it can be found.
            let failed = try backupFolder(in: lib)
            let incoming = failed.appending(path: UUID().uuidString)
            try touch([incoming, failed.appending(path: ".DS_Store")])
            // A backup folder deep in the library is found only through the recorded folders.
            let season = try backupFolder(in: lib.appending(path: "Show {tmdb-1}/Season 01", directoryHint: .isDirectory))
            let episode = season.appending(path: "Show - S01E01.mkv")
            try Data("old episode".utf8).write(to: episode)
            // A folder that only looks like a backup folder, and a file with the prefix.
            try touch([lib.appending(path: ".Namebot Replaced notes/Moon (2009) {tmdb-17431}.mkv"),
                       lib.appending(path: RenameEngine.previousCopyPrefix + UUID().uuidString)])
            // A movie folder with a part that can't be read has an unknown size, not a smaller one.
            let locked = try backupFolder(in: lib).appending(path: "Locked (2000) {tmdb-2}", directoryHint: .isDirectory)
            try touch([locked.appending(path: "Extras/extra.mkv"), locked.appending(path: "Locked (2000).mkv")])
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.appending(path: "Extras").path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.appending(path: "Extras").path) }

            let top = RenameEngine.previousCopies(folders: [], libraries: [lib])
            precondition(Set(top.map(\.url.path)) == [heat.path, alien.path, incoming.path, locked.path],
                         "Got \(top.map(\.url.lastPathComponent))")
            func entry(_ url: URL, in list: [PreviousCopy]) -> PreviousCopy? { list.first { $0.url.path == url.path } }
            precondition(entry(heat, in: top)?.size == 4 && entry(alien, in: top)?.size == 6 && entry(locked, in: top)?.size == nil)
            precondition(entry(incoming, in: top)?.isIncoming == true && entry(heat, in: top)?.isIncoming == false)
            // A recorded folder deep in the library is found; one recorded through a symlinked path is listed once.
            let alias = scratch.appending(path: "PreviousAlias")
            try fm.createSymbolicLink(at: alias, withDestinationURL: lib)
            let aliased = alias.appending(path: heat.deletingLastPathComponent().lastPathComponent, directoryHint: .isDirectory)
            let all = RenameEngine.previousCopies(folders: [season, aliased], libraries: [lib])
            precondition(all.count == 5 && all.filter { $0.url.lastPathComponent == heat.lastPathComponent }.count == 1,
                         "Got \(all.map(\.url.path))")
            precondition(entry(episode, in: all)?.library.path == season.deletingLastPathComponent().path)

            let seasonTwo = try backupFolder(in: lib.appending(path: "Show {tmdb-1}/Season 02", directoryHint: .isDirectory))
            let episodeTwo = seasonTwo.appending(path: "Show - S02E01.mkv")
            let recoverySibling = failed.appending(path: "Episode.mkv")
            try touch([episodeTwo, recoverySibling])
            let outside = try backupFolder(in: scratch.appending(path: "Outside Library", directoryHint: .isDirectory))
            try touch([outside.appending(path: "Outside.mkv")])
            try fm.createSymbolicLink(at: lib.appending(path: "Library Alias"), withDestinationURL: outside.deletingLastPathComponent())

            let (previousQueue, previousDefaults, previousSuite) = try makeQueue("manage-previous")
            defer { previousDefaults.removePersistentDomain(forName: previousSuite) }
            previousQueue.preset = .episodes
            try previousQueue.setDestination(lib)
            previousQueue.preset = .movies
            try previousQueue.setDestination(lib)
            let scanWarning = try await previousQueue.scanPreviousCopies(in: lib)
            precondition(scanWarning == nil, scanWarning ?? "")
            let reopened = RenameQueue(defaults: previousDefaults)
            let discovered = await reopened.previousCopies()
            precondition(entry(episodeTwo, in: discovered) != nil && entry(episode, in: discovered) != nil,
                         "Scan recorded \(previousDefaults.stringArray(forKey: "previousCopyFolders") ?? []), found \(discovered.map(\.url.path))")
            precondition(!discovered.contains { $0.url.lastPathComponent == "Outside.mkv" })
            let oldEpisode = entry(episode, in: discovered)!
            let currentPath = oldEpisode.original
            try Data("new episode".utf8).write(to: currentPath)
            let stalePlan = try RenameEngine.prepareRestore(oldEpisode)
            try Data("edited episode".utf8).write(to: currentPath)
            do {
                try await reopened.restorePreviousCopy(stalePlan)
                preconditionFailure("Restore must recheck the current copy after confirmation")
            } catch {}
            precondition((try? Data(contentsOf: currentPath)) == Data("edited episode".utf8))
            precondition((try? Data(contentsOf: episode)) == Data("old episode".utf8))

            let plan = try RenameEngine.prepareRestore(oldEpisode)
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: season.path)
            do {
                try await reopened.restorePreviousCopy(plan)
                preconditionFailure("Restore unexpectedly moved a backup from an unwritable folder")
            } catch {}
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: season.path)
            precondition((try? Data(contentsOf: currentPath)) == Data("edited episode".utf8), "Restore must put the current file back on failure")
            precondition((try? Data(contentsOf: episode)) == Data("old episode".utf8))
            try await reopened.restorePreviousCopy(plan)
            let restored = await reopened.previousCopies()
            let editedEpisode = restored.first { $0.original == currentPath }!
            precondition((try? Data(contentsOf: currentPath)) == Data("old episode".utf8))
            precondition((try? Data(contentsOf: editedEpisode.url)) == Data("edited episode".utf8))
            precondition(!editedEpisode.needsReview && editedEpisode.backupFolder == plan.displacedFolder)
            precondition(previousDefaults.stringArray(forKey: "previousCopyFolders")?.contains(plan.displacedFolder.path) == true)
            precondition(!fm.fileExists(atPath: season.path))

            let oldMovie = entry(alien, in: restored)!
            try await reopened.restorePreviousCopy(RenameEngine.prepareRestore(oldMovie))
            precondition((try? Data(contentsOf: oldMovie.original.appending(path: "Alien (1979).mkv"))) == Data("alien!".utf8))

            let protected = restored.filter(\.needsReview)
            precondition(Set(protected.map(\.url.path)) == [incoming.path, recoverySibling.path])
            let secondEpisode = entry(episodeTwo, in: restored)!
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: seasonTwo.path)
            let trashFailures = try await reopened.removePreviousCopies([secondEpisode], permanently: false)
            precondition(trashFailures.count == 1 && trashFailures[0].canDeletePermanently)
            precondition(fm.fileExists(atPath: episodeTwo.path), "A failed Trash attempt must leave the backup in place")
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: seasonTwo.path)

            let heatCopy = entry(heat, in: restored)!
            try Data("changed after selection".utf8).write(to: heat)
            let failedRemovals = try await reopened.removePreviousCopies([editedEpisode, secondEpisode, heatCopy] + protected,
                                                                        permanently: true)
            precondition(Set(failedRemovals.map(\.copy.url.path)) == [heat.path, incoming.path, recoverySibling.path])
            precondition(!fm.fileExists(atPath: editedEpisode.backupFolder.path) && !fm.fileExists(atPath: seasonTwo.path))
            precondition((try? Data(contentsOf: currentPath)) == Data("old episode".utf8), "Cleanup only removes backups")
            precondition((try? Data(contentsOf: heat)) == Data("changed after selection".utf8))
            precondition(protected.allSatisfy { fm.fileExists(atPath: $0.url.path) })

            // A restart after retiring the current episode must show and protect both versions.
            let interruptedFolder = try backupFolder(in: lib.appending(path: "Show {tmdb-1}/Season 03", directoryHint: .isDirectory))
            let interruptedBackup = interruptedFolder.appending(path: "Show - S03E01.mkv")
            try Data("previous episode".utf8).write(to: interruptedBackup)
            let beforeInterrupt = RenameEngine.previousCopies(folders: [interruptedFolder], libraries: [lib])
            let oldCopy = entry(interruptedBackup, in: beforeInterrupt)!
            try Data("displaced episode".utf8).write(to: oldCopy.original)
            let interruptedPlan = try RenameEngine.prepareRestore(oldCopy)
            let recordedFolders = previousDefaults.stringArray(forKey: "previousCopyFolders") ?? []
            previousDefaults.set(recordedFolders + [interruptedFolder.path, interruptedPlan.displacedFolder.path],
                                 forKey: "previousCopyFolders")
            let displaced = try RenameEngine.retire(LibraryCopy(url: oldCopy.original, stamp: interruptedPlan.current!),
                                                     in: oldCopy.library, restoreFolder: interruptedPlan.displacedFolder)
            precondition(!fm.fileExists(atPath: oldCopy.original.path))
            let afterRestart = RenameQueue(defaults: previousDefaults)
            let afterInterrupt = await afterRestart.previousCopies()
            let recovery = afterInterrupt.filter { $0.original == oldCopy.original }
            precondition(Set(recovery.map(\.url)) == [interruptedBackup, displaced] && recovery.allSatisfy(\.needsReview))
            let refusedCleanup = try await afterRestart.removePreviousCopies([oldCopy] + recovery.filter { $0.url == displaced },
                                                                            permanently: true)
            precondition(refusedCleanup.count == 2, "A stale selection must not bypass restore protection")
            precondition((try? Data(contentsOf: displaced)) == Data("displaced episode".utf8))
            precondition((try? Data(contentsOf: interruptedBackup)) == Data("previous episode".utf8))

            try await afterRestart.restorePreviousCopy(RenameEngine.prepareRestore(entry(interruptedBackup, in: recovery)!))
            let recovered = await afterRestart.previousCopies()
            precondition((try? Data(contentsOf: oldCopy.original)) == Data("previous episode".utf8))
            precondition(entry(displaced, in: recovered)?.needsReview == false)

            // A replaced file (not a movie already in the library) records its backup folder too, below the top level.
            let replLib = scratch.appending(path: "PreviousReplace", directoryHint: .isDirectory)
            try touch([replLib.appending(path: "Movies/Old.mkv")])
            let newFile = scratch.appending(path: "Old.2160p.mkv")
            try Data("new".utf8).write(to: newFile)
            let replScript = try writeScript("previous-replace.sh", body: MatcherFixture.script([
                .init(newFile, path: "Movies/Old.mkv", selectedId: 7),
            ]))
            let (replQueue, replDefaults, replSuite) = try makeQueue("previous-replace")
            defer { replDefaults.removePersistentDomain(forName: replSuite) }
            replQueue.preset = .episodes
            try replQueue.setDestination(replLib)
            replQueue.preset = .movies
            try replQueue.setDestination(replLib)
            await replQueue.add([newFile])
            await replQueue.preview(executable: replScript)
            guard case let .existing(file) = replQueue.rows[0].status else { preconditionFailure("Got \(replQueue.rows[0].status)") }
            await replQueue.replace([newFile: .existing(file)])
            // The folder can be written to but not listed while moving, so only the exact path the move reports records it.
            let replMovies = replLib.appending(path: "Movies")
            try fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: replMovies.path)
            await replQueue.moveReady()
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: replMovies.path)
            precondition(replQueue.message?.contains("Previous file saved at") == true, replQueue.message ?? "nil")
            let replListed = await replQueue.previousCopies()
            precondition(replListed.map(\.url.lastPathComponent) == ["Old.mkv"], "Got \(replListed.map(\.url.path))")
        }

        print("Passed all deterministic Namebot regression tests (overlap/stamp, top-down validation, case-only rename + 0300 dir, hardlink no-op, staged cross-volume move, remake picker, preview preservation, concurrent add, mutation guards, keepBoth, saved destination, parent pruning + ENAMETOOLONG, partial diagnostics, owned-pgroup timeout/orphan/cancellation, same movie in library, naming format guard, same-volume replacement, per-preset folders, selection actions, and previous copies).")
    }
}
