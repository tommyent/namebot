import Foundation

enum MatcherFixture {
    struct Row: Encodable {
        let source: String
        let matches: [MediaMatch]
        let selectedId: UInt64?
        let path: String?
        let message: String?

        init(_ source: URL, path: String? = nil, matches: [MediaMatch] = [],
             selectedId: UInt64? = nil, message: String? = nil) {
            self.source = source.path
            self.matches = matches
            self.selectedId = selectedId
            self.path = path
            self.message = message
        }
    }

    private struct Reply: Encodable {
        let rows: [Row]
        let error: String?
    }

    static func data(_ rows: [Row], error: String? = nil) throws -> Data {
        try JSONEncoder().encode(Reply(rows: rows, error: error))
    }

    static func script(_ rows: [Row], pause: Int = 0, error: String? = nil) throws -> String {
        let json = String(decoding: try data(rows, error: error), as: UTF8.self)
        return """
        #!/bin/sh
        \(pause > 0 ? "/bin/sleep \(pause)" : "")
        /bin/cat <<'NAMEBOT_MATCH_RESPONSE'
        \(json)
        NAMEBOT_MATCH_RESPONSE
        """
    }
}
