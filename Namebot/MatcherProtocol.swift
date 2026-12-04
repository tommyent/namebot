import Foundation
import Security

struct MediaMatch: Codable, Equatable, Identifiable, Sendable {
    let id: UInt64
    let title: String
    let year: Int?
    let posterPath: String?
    let imdbId: String?
    let overview: String?

    var poster: URL? {
        guard let posterPath, posterPath.hasPrefix("/"),
              RenameEngine.validatedRelativeComponents(of: String(posterPath.dropFirst()))?.count == 1 else {
            return nil
        }
        return URL(string: "https://image.tmdb.org/t/p/w185")?.appending(path: String(posterPath.dropFirst()))
    }
}

struct MatcherRequest: Encodable {
    enum Action: String, Encodable {
        case preview, search, select
    }

    let action: Action
    let preset: String
    let sources: [String]
    var format: String?
    var query: String?
    var id: UInt64?
    var season: UInt16?
    var episode: UInt16?

    init(_ action: Action, preset: Preset, sources: [URL]) {
        self.action = action
        self.preset = preset == .movies ? "movies" : "episodes"
        self.sources = sources.map(\.path)
    }
}

struct MatcherReply: Decodable, Sendable {
    struct Row: Decodable, Equatable, Sendable {
        let source: String
        let matches: [MediaMatch]
        let selectedId: UInt64?
        let path: String?
        let message: String?

        var validatedPath: String? {
            guard let path, RenameEngine.validatedRelativeComponents(of: path) != nil else { return nil }
            return path
        }

        var previewMessage: String? {
            message ?? (path != nil && validatedPath == nil
                ? "The matcher returned an invalid destination." : nil)
        }

        var suggestedMatchID: UInt64? {
            validatedPath == nil ? nil : selectedId
        }

        var reviewMessage: String? {
            previewMessage ?? (matches.isEmpty ? "No titles matched this search." : nil)
        }
    }

    let rows: [Row]
    let error: String?

    func results(for sources: [URL]) -> [URL: Row] {
        let requested = Dictionary(grouping: sources, by: \.path)
        let received = Dictionary(grouping: rows, by: \.source)
        var result: [URL: Row] = [:]
        for (path, entries) in received {
            guard entries.count == 1, let sources = requested[path], sources.count == 1 else { continue }
            result[sources[0]] = entries[0]
        }
        return result
    }
}

enum TMDBCredential {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            // Keep the existing credential accessible after the bundle ID change.
            kSecAttrService as String: "dev.namebot.app.tmdb",
            kSecAttrAccount as String: "API credential"
        ]
    }

    static func read() -> String? {
        if let inherited = ProcessInfo.processInfo.environment["NAMEBOT_TMDB_TOKEN"], !inherited.isEmpty {
            return inherited
        }
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ credential: String) throws {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw RenameIssue("Enter a TMDB API key or read access token without spaces.")
        }
        let values = [kSecValueData as String: Data(trimmed.utf8)]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw RenameIssue("Could not save the TMDB credential to Keychain (\(status)).")
        }
    }
}
