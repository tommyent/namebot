import SwiftUI

struct MatchPicker: View {
    @Environment(\.dismiss) private var dismiss
    let queue: RenameQueue
    @State private var review: MatchReview

    init(queue: RenameQueue, row: RenameRow) {
        self.queue = queue
        _review = State(initialValue: MatchReview(startingAt: row, in: queue.rows))
    }

    var body: some View {
        MatchForm(queue: queue, review: review) { confirmedID in
            if review.hasNext {
                review.advance(confirmedID: confirmedID)
            } else {
                dismiss()
            }
        }
        .id(review.row.id)
    }
}

private struct MatchForm: View {
    @Environment(\.dismiss) private var dismiss
    let queue: RenameQueue
    let review: MatchReview
    let advance: (UInt64?) -> Void
    private var row: RenameRow { review.row }

    @State private var lookup: MatcherReply.Row?
    private var matches: [MediaMatch] { lookup?.matches ?? row.matches }
    @State private var selectedID: UInt64?
    @State private var query = ""
    @State private var season = ""
    @State private var episode = ""
    @State private var message: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var choosing = false

    private var busy: Bool { searchTask != nil || choosing }

    init(queue: RenameQueue, review: MatchReview, advance: @escaping (UInt64?) -> Void) {
        self.queue = queue
        self.review = review
        self.advance = advance
        let row = review.row
        let suggestion = review.selection(in: row.matches, preset: queue.preset, suggestedID: row.suggestedMatchID)
        _selectedID = State(initialValue: row.selectedMatchID ?? suggestion)
        _message = State(initialValue: row.matchMessage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Choose Match").font(.title2.bold())
                Spacer()
                if review.rows.count > 1 {
                    Text("File \(review.index + 1) of \(review.rows.count)").foregroundStyle(.secondary)
                }
            }
            Text(row.id.lastPathComponent)
                .lineLimit(2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            HStack {
                TextField("Title, IMDb ID, or IMDb link", text: $query)
                    .accessibilityLabel("Title or IMDb ID")
                    .onSubmit {
                        if canSearch {
                            startSearch(query)
                        } else if !busy && selectedID != nil {
                            Task { await choose() }
                        }
                    }
                Button("Search") { startSearch(query) }
                    .disabled(!canSearch)
            }
            .disabled(busy)

            if matches.isEmpty {
                ContentUnavailableView("No candidates", systemImage: "film",
                                       description: Text("Search by title or paste the IMDb ID."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(matches, selection: $selectedID) { match in
                    HStack(alignment: .top, spacing: 12) {
                        AsyncImage(url: match.poster) { image in
                            image.resizable().scaledToFit()
                        } placeholder: {
                            Image(systemName: "film")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.quaternary)
                        }
                        .frame(width: 54, height: 80)
                        .clipShape(.rect(cornerRadius: 5))
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(match.year.map { "\(match.title) (\($0))" } ?? match.title)
                                .font(.headline)
                            Text("TMDB \(match.id)" + (match.imdbId.map { "  ·  IMDb \($0)" } ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let overview = match.overview {
                                Text(overview)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .tag(match.id)
                }
                .listStyle(.bordered)
                .disabled(busy)
            }

            if queue.preset == .episodes {
                HStack {
                    Text("Optional episode override")
                    TextField("Season", text: $season)
                        .accessibilityLabel("Season number")
                        .frame(width: 68)
                    TextField("Episode", text: $episode)
                        .accessibilityLabel("Episode number")
                        .frame(width: 68)
                }
                .disabled(busy)
            }

            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                if row.needsMatchReview {
                    Button("Skip for Now") { Task { await skip() } }
                        .disabled(choosing)
                }
                Button(review.rows.count > 1 ? "Stop Review" : "Cancel", role: .cancel) {
                    searchTask?.cancel()
                    dismiss()
                }
                    .keyboardShortcut(.cancelAction)
                    .disabled(choosing)
                Button(review.hasNext ? "Use Match & Next" : "Use Match") { Task { await choose() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || selectedID == nil)
            }
        }
        .padding(20)
        .frame(minWidth: 530, idealWidth: 600, minHeight: 420, idealHeight: 540)
        .interactiveDismissDisabled(choosing)
        .onAppear {
            if row.needsPickerLookup { startSearch(nil) }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private var canSearch: Bool {
        !busy && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func startSearch(_ query: String?) {
        guard !busy else { return }
        selectedID = nil
        searchTask = Task {
            defer { searchTask = nil }
            message = nil
            do {
                let result = try await queue.searchMatches(for: row.id, query: query)
                try Task.checkCancellation()
                lookup = result
                selectedID = review.selection(in: result.matches, preset: queue.preset, suggestedID: result.suggestedMatchID)
                message = result.reviewMessage
            } catch is CancellationError {
                return
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func skip() async {
        guard !choosing else { return }
        choosing = true
        if let searchTask {
            searchTask.cancel()
            await searchTask.value
        }
        queue.skipMatchForNow(row.id, lookup: lookup)
        advance(nil)
    }

    private func choose() async {
        guard !busy, let selectedID else { return }
        let season = season.trimmingCharacters(in: .whitespacesAndNewlines)
        let episode = episode.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedSeason = UInt16(season)
        let parsedEpisode = UInt16(episode)
        if !season.isEmpty || !episode.isEmpty {
            guard parsedSeason != nil, let parsedEpisode, parsedEpisode > 0 else {
                message = "Enter a season number and an episode number greater than zero."
                return
            }
        }
        choosing = true
        defer { choosing = false }
        do {
            try await queue.chooseMatch(selectedID, for: row.id, candidates: matches,
                                        season: parsedSeason, episode: parsedEpisode)
            advance(selectedID)
        } catch {
            message = error.localizedDescription
        }
    }
}

struct MatcherSettings: View {
    @State private var credential = ""
    @State private var message: String?

    var body: some View {
        TabView {
            Form {
                Section("TMDB") {
                    SecureField("API key or read access token", text: $credential)
                    Button("Save to Keychain") {
                        do {
                            try TMDBCredential.save(credential)
                            credential = ""
                            message = "Saved to Keychain."
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                    .disabled(credential.isEmpty)
                    if let message { Text(message).foregroundStyle(.secondary) }
                    Link("Get a TMDB API key", destination: URL(string: "https://developer.themoviedb.org/docs/faq#how-do-i-apply-for-an-api-key")!)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Matching", systemImage: "film") }

            NamingSettings()
                .tabItem { Label("Naming", systemImage: "textformat") }

            VStack(alignment: .leading, spacing: 12) {
                if let logo = Bundle.main.url(forResource: "TMDB", withExtension: "png"),
                   let image = NSImage(contentsOf: logo) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 125)
                        .accessibilityLabel("TMDB")
                }
                Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                Link("The Movie Database", destination: URL(string: "https://www.themoviedb.org")!)
                Text("Filename parsing uses the MIT-licensed Rust version of mnamer.")
                    .foregroundStyle(.secondary)
            }
            .padding(22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .tabItem { Label("Credits", systemImage: "info.circle") }
        }
        .frame(width: 600, height: 430)
    }
}

struct NamingSettings: View {
    @AppStorage(Preset.movies.formatKey) private var movieFormat = ""
    @AppStorage(Preset.episodes.formatKey) private var episodeFormat = ""

    var body: some View {
        Form {
            Section {
                formatField("Movies", text: $movieFormat, preset: .movies)
                formatField("TV Episodes", text: $episodeFormat, preset: .episodes)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Each format is a path inside the destination folder. Use / between folders. Namebot adds the file extension and subtitle tags such as .en.forced, and leaves out empty () or a trailing \" - \" when a value is missing.")
                    Text("Tokens for both: {title}  {year}  {tmdb} (becomes {tmdb-12345})")
                    Text("TV only: {season} (01)  {code} (S01E01 or S01E01-E03)  {episode title}")
                    Text("Changes apply at the next Preview.")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }

    private func formatField(_ label: String, text: Binding<String>, preset: Preset) -> some View {
        LabeledContent(label) {
            HStack {
                // Vertical, so the long TV default wraps instead of being cut off.
                TextField(label, text: text, prompt: Text(preset.defaultFormat), axis: .vertical)
                    .labelsHidden()
                    .font(.body.monospaced())
                Button("Reset") { text.wrappedValue = "" }
                    .disabled(text.wrappedValue.isEmpty)
            }
        }
    }
}
