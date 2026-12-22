import SwiftUI

/// Poster grid shared by Library and Search. Library's six 260-pt columns and Search's seven 217-pt
/// columns both fill the 1760-pt safe width exactly.
struct PosterGrid: View {
    let items: [BaseAnime]
    /// See `TVFocusGrid`'s `entersAtFirst`.
    var entersAtFirst = false
    /// Search's smaller posters: the results show below the keyboard in about 430 pt, and a card taller
    /// than that is scrolled one way as focus enters it and another on the first move along the row.
    var compact = false
    var subtitle: (BaseAnime) -> String? = { _ in nil }

    static let columns = 6
    static let compactColumns = 7
    static let compactSize = CGSize(width: 217, height: 326)

    var body: some View {
        TVFocusGrid(items, columns: compact ? Self.compactColumns : Self.columns, entersAtFirst: entersAtFirst) { anime in
            PosterLink(anime: anime, subtitle: subtitle(anime),
                       size: compact ? Self.compactSize : TVStyle.posterSize)
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @Environment(AppState.self) private var appState
    @FocusState private var focusedControl: Control?
    @State private var showingFilters = false
    /// Clear All's target: focus moves to a permanent control first, and the filters clear once it is there,
    /// so the Clear button never vanishes while it holds focus (tvOS then drops focus altogether).
    @State private var focusAfterClear: Control?
    /// Set for a moment after clearing, while tvOS may drop focus as the filters rebuild; any move by the
    /// viewer ends it.
    @State private var refocusAfterClear: Control?

    private enum Control: Hashable {
        case filters
        case genre(String)
        case sort(SearchSort)
        case clear
        case result(Int)
        case loadMore
        case retry
        case emptyClear
    }

    private var search: SearchCatalog { appState.search }
    private var filterCount: Int { search.selectedGenres.count + search.criteria.filters.labels.count }

    private var clearTitle: String {
        guard filterCount > 0 else { return "Clear" }
        return search.hasQuery ? "Clear All" : "Clear Filters"
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 22) {
                genreBar

                if !search.isFiltering {
                    if let trending = appState.discovery.shelf(.trending), !trending.items.isEmpty {
                        Text(trending.title)
                            .font(TVStyle.shelfTitle)
                            .foregroundStyle(.white)
                            .padding(.horizontal, TVStyle.edge)
                        PosterGrid(items: Array(trending.items.prefix(14)), compact: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        resultsHeader
                        sortAndClearBar
                    }
                    filteredContent
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 80)
        }
        .scrollIndicators(.never)
        .ignoresSafeArea(edges: .horizontal)
        .background(Theme.canvas.ignoresSafeArea())
        .onChange(of: focusedControl) { _, now in
            if let target = focusAfterClear, now == target { finishClear() }
            // The viewer moved to another control after clearing: never pull focus back from it.
            if let target = refocusAfterClear, let now, now != target { refocusAfterClear = nil }
        }
        #if os(tvOS)
        .onMoveCommand { _ in refocusAfterClear = nil }
        #endif
        .remoteSearchable(
            text: Binding(
                get: { search.query },
                set: { appState.setSearchQuery($0) }
            ),
            prompt: Text("Anime titles")
        )
        .remoteSheet(isPresented: $showingFilters) {
            SearchFilterSheet(filters: search.criteria.filters) { filters in
                showingFilters = false
                if let filters {
                    search.setFilters(filters, using: appState.client)
                } else {
                    appState.clearSearchFilters(includeQuery: false)
                }
            }
        }
    }

    private var genreBar: some View {
        ScrollView(.horizontal) {
            // Room for the 74/66 focus lift of the widest chips ("Psychological" with its checkmark).
            HStack(spacing: 20) {
                Button { showingFilters = true } label: {
                    Label(filterCount == 0 ? "Filters" : "Filters (\(filterCount))", systemImage: "slider.horizontal.3")
                }
                .tvButtonStyle(SearchFilterPillStyle(isSelected: filterCount > 0, filledAtRest: true))
                .tvFocused($focusedControl, equals: .filters)
                .accessibilityIdentifier("search.filters")

                ForEach(AnimeGenre.all, id: \.self) { genre in
                    let isSelected = search.selectedGenres.contains(genre)
                    Button {
                        appState.toggleSearchGenre(genre)
                    } label: {
                        HStack(spacing: 8) {
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 20, weight: .bold))
                            }
                            Text(genre)
                        }
                    }
                    .tvButtonStyle(SearchFilterPillStyle(isSelected: isSelected, filledAtRest: true))
                    .tvFocused($focusedControl, equals: .genre(genre))
                    .accessibilityIdentifier("search.genre.\(genre)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, TVStyle.edge)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.never)
        .scrollClipDisabled()
        .tvFocusSection()
    }

    private var resultsHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            Text(search.resultsHeading)
                .font(TVStyle.shelfTitle)
                .foregroundStyle(.white)
                .lineLimit(1)
                .accessibilityIdentifier("search.heading")
            if !search.results.isEmpty && !search.isLoading {
                Text("\(search.results.count)\(search.hasNextPage ? "+" : "") titles")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(TVStyle.textTertiary)
                    .accessibilityIdentifier("search.count")
            }
        }
        .padding(.horizontal, TVStyle.edge)
    }

    private var sortAndClearBar: some View {
        HStack(spacing: 20) {
            ForEach(search.availableSorts) { option in
                let isSelected = option == search.effectiveSort
                Button(option.title) {
                    appState.setSearchSort(option)
                }
                .tvButtonStyle(SearchFilterPillStyle(isSelected: isSelected, filledAtRest: false))
                .tvFocused($focusedControl, equals: .sort(option))
                .accessibilityIdentifier("search.sort.\(option.rawValue)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }

            Spacer(minLength: 16)

            Button {
                clearAllFilters()
            } label: {
                Label(clearTitle, systemImage: "xmark")
            }
            .tvButtonStyle(SearchFilterPillStyle(isSelected: false, filledAtRest: true))
            .tvFocused($focusedControl, equals: .clear)
            .accessibilityIdentifier("search.clear")
        }
        .padding(.horizontal, TVStyle.edge)
        .tvFocusSection()
    }

    private struct Page: Equatable {
        let number: Int
        let count: Int
    }

    @ViewBuilder
    private var filteredContent: some View {
        if !search.results.isEmpty {
            TVFocusGrid(search.results, columns: PosterGrid.compactColumns) { anime in
                PosterLink(anime: anime, subtitle: subtitle(for: anime), score: Format.score(anime.meanScore),
                           size: PosterGrid.compactSize)
                    .tvFocused($focusedControl, equals: .result(anime.id))
            }
            .opacity(search.isLoading ? 0.5 : 1)
            .onChange(of: Page(number: search.currentPage, count: search.results.count)) { old, new in
                // Don't follow the footer past a whole page, or pull a viewer back who moved away.
                guard focusedControl == .loadMore, new.number > old.number, new.number > 1 else { return }
                if new.count > old.count {
                    focusedControl = .result(search.results[old.count].id)
                } else if !search.hasNextPage, let last = search.results.last {
                    // A final page of duplicates removes the button without appending a card.
                    focusedControl = .result(last.id)
                }
            }

            paginationFooter
        } else if search.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 120)
        } else if let error = search.error {
            VStack(spacing: 16) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(TVStyle.textTertiary)
                Text("Couldn't Load Results")
                    .font(.system(size: 36, weight: .semibold))
                Text(error)
                    .font(.system(size: 26))
                    .foregroundStyle(TVStyle.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 820)
                Button("Try Again") {
                    appState.retrySearch()
                }
                .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                .tvFocused($focusedControl, equals: .retry)
                .accessibilityIdentifier("search.retry")
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 90)
            .tvFocusSection()
        } else {
            VStack(spacing: 14) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(TVStyle.textTertiary)
                Text(search.hasQuery ? "No Results for “\(search.trimmedQuery)”" : "No Matching Anime")
                    .font(.system(size: 36, weight: .semibold))
                Text(emptyHint)
                    .font(.system(size: 27))
                    .foregroundStyle(TVStyle.textSecondary)
                if filterCount > 0 {
                    Button(clearTitle) {
                        clearAllFilters()
                    }
                    .tvButtonStyle(TVPillButtonStyle())
                    .tvFocused($focusedControl, equals: .emptyClear)
                    .padding(.top, 10)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 100)
            .tvFocusSection()
        }
    }

    @ViewBuilder
    private var paginationFooter: some View {
        if search.hasNextPage {
            let error = search.loadMoreError
            HStack(spacing: 24) {
                if let error {
                    Text(error)
                        .font(.system(size: 25))
                        .foregroundStyle(TVStyle.textSecondary)
                }
                // Keep the button in the focus tree throughout the request, including a retry.
                Button(search.isLoadingMore ? "Loading…" : error == nil ? "Load More" : "Try Again") {
                    appState.loadMoreSearchResults()
                }
                .tvButtonStyle(TVPillButtonStyle())
                .tvFocused($focusedControl, equals: .loadMore)
                .accessibilityIdentifier(error == nil ? "search.loadMore" : "search.retryMore")
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, TVStyle.edge)
            .padding(.top, 16)
            .tvFocusSection()
        }
    }

    private var emptyHint: String {
        if search.criteria.filters != SearchFilters() { return "Try removing a filter or lowering the minimum score." }
        if search.hasQuery && !search.selectedGenres.isEmpty {
            return "Try removing a genre, or check the spelling."
        }
        if !search.selectedGenres.isEmpty {
            return "No shows match every selected genre."
        }
        return "Check the spelling, or try the Japanese title."
    }

    private func subtitle(for anime: BaseAnime) -> String? {
        if appState.listEntry(for: anime.id) != nil { return "In your library" }
        return anime.seasonYear.map(String.init)
    }

    private func clearAllFilters() {
        let target = search.selectedGenres.first.map(Control.genre) ?? .filters
        focusAfterClear = target
        focusedControl = target
        Task { @MainActor in
            // Focus normally arrives within a frame; a busy Apple TV can take longer.
            try? await Task.sleep(for: .milliseconds(400))
            finishClear()
        }
    }

    private func finishClear() {
        guard let target = focusAfterClear else { return }
        focusAfterClear = nil
        appState.clearSearchFilters(includeQuery: true)
        focusedControl = target
        #if os(tvOS)
        // Clearing the title also resets the search field, and tvOS can drop focus while the filters
        // rebuild: for a second, put it back on the target whenever it is lost. A move by the viewer (an
        // arrow, or focus on another control) ends this, so it never takes focus from where they went.
        refocusAfterClear = target
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(200))
                guard refocusAfterClear == target else { return }
                if focusedControl == nil { focusedControl = target }
            }
            if refocusAfterClear == target { refocusAfterClear = nil }
        }
        #endif
    }
}

private struct SearchFilterSheet: View {
    @State private var filters: SearchFilters
    @State private var year: String
    @State private var score: String
    let apply: (SearchFilters?) -> Void

    init(filters: SearchFilters, apply: @escaping (SearchFilters?) -> Void) {
        self.filters = filters
        year = filters.year.map(String.init) ?? ""
        score = filters.minScore.map(String.init) ?? ""
        self.apply = apply
    }

    var body: some View {
        VStack(spacing: 40) {
            Text("Filters").font(.title2.bold())
            HStack(spacing: 28) {
                menu("Format", $filters.format, SearchFilters.formats)
                menu("Status", $filters.status, SearchFilters.statuses)
                menu("Season", $filters.season, AnimeSeason.Name.allCases.map { ($0, $0.title) })
            }
            .tvFocusSection()

            // Left and Right edit the text on Mac; Up and Down move between fields.
            numberField("Year (1900–2100)", text: $year)
            numberField("Minimum score (0–100)", text: $score)

            let valid = (year.isEmpty || (1900...2100).contains(Int(year) ?? -1))
                && (score.isEmpty || (0...100).contains(Int(score) ?? -1))
            HStack(spacing: 32) {
                Button("Clear Filters") { apply(nil) }
                    .tvButtonStyle(TVPillButtonStyle())
                Button("Apply Filters") {
                    guard valid else { return }
                    filters.year = Int(year)
                    filters.minScore = Int(score)
                    apply(filters)
                }
                .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                .disabled(!valid)
                .opacity(valid ? 1 : 0.4)
            }
            .tvFocusSection()
        }
        .padding(64)
    }

    private func menu<Value: Equatable>(_ title: String, _ selection: Binding<Value?>,
                                        _ options: [(Value, String)]) -> some View {
        let choices = [(nil as Value?, "Any")] + options.map { (Optional($0.0), $0.1) }
        let actions = choices.map { value, label in
            MenuAction(title: label, isChecked: selection.wrappedValue == value) { selection.wrappedValue = value }
        }
        let value = options.first { $0.0 == selection.wrappedValue }?.1 ?? "Any"
        return ActionMenu(actions: actions) {
            Label("\(title): \(value)", systemImage: "chevron.down")
        }
        .tvButtonStyle(SearchFilterPillStyle(isSelected: selection.wrappedValue != nil, filledAtRest: true))
    }

    private func numberField(_ title: String, text: Binding<String>) -> some View {
        HStack(spacing: 32) {
            Text(title).font(.system(size: 26, weight: .medium))
            Spacer()
            TextField(title, text: text, prompt: Text("Any"))
                #if os(tvOS)
                .keyboardType(.numberPad)
                #endif
                .remoteTextField()
                .frame(width: 400)
        }
        .frame(width: 800)
        .tvFocusSection()
    }
}

/// Compact capsule pill for Search's genre strip, sort bar, and Clear button. Matches Discover's
/// category pills so monochrome focus and selected states read identically across tabs.
private struct SearchFilterPillStyle: ButtonStyle {
    let isSelected: Bool
    let filledAtRest: Bool

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, isSelected: isSelected, filledAtRest: filledAtRest)
    }

    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let isSelected: Bool
        let filledAtRest: Bool
        @TVControlFocus private var isFocused

        var body: some View {
            configuration.label
                .font(.system(size: 25, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isFocused ? Color.black : (isSelected ? Color.white : TVStyle.textSecondary))
                .padding(.horizontal, 24)
                .frame(height: 54)
                .background(
                    Capsule().fill(
                        isFocused ? Color.white
                            : (isSelected ? Theme.surfaceStrong : (filledAtRest ? TVStyle.surface : Color.clear))
                    )
                )
                .overlay {
                    if isSelected && !isFocused {
                        Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 1.5)
                    }
                }
                .scaleEffect(configuration.isPressed ? 0.97 : (isFocused ? TVStyle.capsuleLift : 1))
                .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: 18, y: 10)
                .animation(TVStyle.focusSpring, value: isFocused)
                .animation(.easeOut(duration: 0.16), value: isSelected)
        }
    }
}
