import SwiftUI

/// Discover: a banner about whichever poster has focus, a bar of four categories, and the category's
/// rows. The banner explains why the show is in the row without requesting details for each poster.
struct DiscoverView: View {
    @Environment(AppState.self) private var appState
    @Environment(AiringSchedule.self) private var schedule
    @Environment(\.openShow.collection) private var openCollection
    @FocusState private var focus: Spot?
    @FocusState private var barFocus: DiscoverCategory?
    @FocusState private var retryFocused: Bool
    @FocusState private var archiveRetryFocused: Bool
    @FocusState private var archiveSeasonFocused: Bool
    /// -1 or 1 while a year arrow of the season controls has focus.
    @FocusState private var archiveYearFocus: Int?
    /// The rows on screen when Try Again took focus, while it keeps it. When its note goes away (the
    /// lists came back), focus moves to the first recovered row, or to the category's pill, rather than
    /// being left on a button that is gone. Moving off the button disarms it.
    @State private var retryHandoff: Set<String>?
    /// The same for the season archive's Try Again.
    @State private var archiveRetryArmed = false
    /// A focus handoff in progress (see `handOff`).
    @State private var handoffTask: Task<Void, Never>?

    private struct FocusSnapshot: Equatable {
        let focus: Spot?
        let bar: DiscoverCategory?
        let retry: Bool
        let archiveRetry: Bool
        let season: Bool
    }

    private var focusSnapshot: FocusSnapshot {
        FocusSnapshot(focus: focus, bar: barFocus, retry: retryFocused,
                      archiveRetry: archiveRetryFocused, season: archiveSeasonFocused)
    }
    @State private var category = DiscoverCategory.latest
    /// The show the banner describes. Follows focus after a short pause, so flicking along a row
    /// doesn't flash every poster's details past.
    @State private var inspected: Inspected?
    /// Only for returning to the top: on Back, and when the category changes.
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var archiveSeason = AnimeSeason(containing: Date())
    @State private var archiveAttempt = 0

    private var archiveRequest: String? {
        guard category == .seasonal, appState.selectedTab == .discover, appState.catalogVisible else { return nil }
        return "\(archiveSeason.title)-\(archiveAttempt)"
    }
    #if DEBUG
    @State private var scrollProbe = DiscoverScrollProbe()
    @State private var scrollReport = DiscoverScrollProbe().report
    #endif

    /// A focused poster: the row it sits in and the show.
    private struct Spot: Hashable {
        let row: String
        let anime: Int
        var airingID: String? = nil
    }

    private struct Inspected: Equatable {
        let anime: BaseAnime
        /// Why the show is in the row it was found in.
        let reason: String?
    }

    static let inspectorHeight: CGFloat = 360
    private static let barHeight: CGFloat = 86
    private static let rowSpacing: CGFloat = 18
    /// How far the rows' scroll view reaches up behind the category bar.
    ///
    /// tvOS scrolls a focused poster to the middle of its scroll view, and nothing else scrolls the
    /// rows: a second scroll competing with the system's is what made the page shake. So the scroll
    /// view is sized to make that middle the place where a poster sits when its row is directly under
    /// the bar. From the bar down to the bottom of the screen is more than twice the distance from a
    /// row's top to the middle of its cards; the difference is added above, hidden behind the bar.
    private static let rowOverlap: CGFloat =
        (1080 - inspectorHeight - barHeight) - 2 * (TVStyle.shelfHeaderHeight + Theme.posterCardHeight / 2)
    private static let archiveHeaderID = "archive"
    #if os(macOS)
    /// From the season section's top to the middle of its controls.
    private static let archiveControlsMiddle: CGFloat = 130
    private static let archiveGap = TVStyle.cardGap
    #else
    private static let archiveGap: CGFloat = 64
    #endif
    /// What a row's captions and bottom margin add under its posters, for the loading placeholders.
    private static let skeletonCaption = Theme.posterCardHeight - TVStyle.posterSize.height + TVStyle.shelfBottomInset

    private var catalog: DiscoveryCatalog { appState.discovery }

    var body: some View {
        Group {
            if !catalog.shelves.isEmpty {
                browser
            } else if case .failed(let message) = catalog.phase {
                TVStateMessage(
                    symbol: "wifi.exclamationmark",
                    title: "Can't Load Discover",
                    message: message,
                    actionTitle: "Try Again",
                    action: { appState.loadDiscovery(force: true) }
                )
            } else {
                // Placeholder rows exactly where the first rows will be, right under the inspector and the
                // category bar. Anchored to the top, since they run past the bottom of the screen.
                Color.clear
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: Self.rowSpacing) {
                            Spacer().frame(height: Self.inspectorHeight + Self.barHeight - Self.rowSpacing)
                            TVShelfSkeleton(size: TVStyle.posterSize, count: 7, captionHeight: Self.skeletonCaption)
                            TVShelfSkeleton(size: TVStyle.posterSize, count: 7, captionHeight: Self.skeletonCaption)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .ignoresSafeArea()
            }
        }
        .background(Theme.canvas.ignoresSafeArea())
    }

    // MARK: Browser

    private var browser: some View {
        VStack(spacing: 0) {
            DiscoverInspector(
                anime: inspected?.anime ?? firstShow?.anime,
                reason: inspected == nil ? firstShow?.reason : inspected?.reason,
                listStatus: { appState.listStatus(for: $0.id) }
            )
            .frame(height: Self.inspectorHeight)

            // Opaque and in front: rows that have scrolled up pass behind it.
            categoryBar
                .background(Theme.canvas)
                .zIndex(1)

            ScrollView(.vertical) {
                // Lazy, as before. Laid out all at once, the season grid pushed the banner and the bar
                // in from the screen's edges.
                LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                    let shelves = catalog.shelves(in: category)
                    ForEach(shelves.prefix(1)) { shelf in row(shelf) }
                    if category == .latest { airingToday }
                    ForEach(shelves.dropFirst()) { shelf in row(shelf) }
                    if showsCategoryNote {
                        // Never a blank or silently short page: say that lists failed and offer a retry,
                        // under the rows that did come. The note stays up while a retry runs, so focus
                        // keeps its place on the button.
                        categoryNote
                    } else if shelves.count < category.kinds.count, catalog.isLoading(category) {
                        TVShelfSkeleton(size: TVStyle.posterSize, count: 7, captionHeight: Self.skeletonCaption)
                    }
                    if category == .seasonal {
                        archive
                    }
                }
                .padding(.top, Self.rowOverlap)
                // Room for the last row to come up under the bar.
                .padding(.bottom, 600)
                .id(category)
                .transition(.opacity)
            }
            .scrollPosition($scrollPosition)
            .scrollIndicators(.never)
            #if DEBUG
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, offset in
                scrollProbe.scrolled(to: offset)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .idle { scrollReport = scrollProbe.report }
            }
            #endif
            .padding(.top, -Self.rowOverlap)
            // Coming down from the bar starts a category at its first pick, not at whichever poster
            // happens to sit under the category's name. tvOS only: on the Mac it pulled every move along
            // a row back to the first poster; the bar's pills send Down there themselves.
            #if os(tvOS)
            .defaultFocus($focus, firstSpot, priority: .userInitiated)
            #endif
            // Back from anywhere in the rows returns to the category bar, one press from every other category.
            .remoteExitCommand {
                withAnimation(.easeInOut(duration: 0.3)) { scrollPosition.scrollTo(edge: .top) }
                barFocus = category
            }
        }
        .ignoresSafeArea(edges: [.top, .horizontal, .bottom])
        #if DEBUG
        .onChange(of: focus) { _, spot in
            scrollProbe.focusMoved(toRow: spot?.row)
        }
        .overlay(alignment: .topLeading) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("discover.scrollProbe")
                .accessibilityValue(scrollReport)
        }
        #endif
        .onChange(of: barFocus) { old, new in
            guard let new else { return }
            // Arriving from the tab bar or from the rows lands on the category being shown; only
            // moving along the bar changes it.
            if old == nil, new != category {
                barFocus = category
                return
            }
            guard new != category else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                category = new
                scrollPosition.scrollTo(edge: .top)
            }
        }
        .task(id: InspectionKey(spot: focus, category: category, firstShow: firstShow?.anime.id)) {
            RemoteFocusTrace.note("discover focus=\(focus.map { "\($0.row)/\($0.anime)" } ?? "nil") bar=\(barFocus.map { "\($0)" } ?? "nil")")
            // Inspection also requests neighboring banners. Skip transient focus stops.
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            // On the bar, the header previews the category's first show.
            guard let next = focus.flatMap(inspection(at:)) ?? (barFocus != nil || retryFocused ? firstShow : nil) else {
                // A category with no rows has nothing to describe; the last category's show must not stay.
                if firstShow == nil, inspected != nil, focus == nil { inspected = nil }
                return
            }
            guard next != inspected else { return }
            withAnimation(.easeInOut(duration: 0.25)) { inspected = next }
        }
        .onChange(of: retryFocused) { _, focused in
            if focused {
                retryHandoff = Set(catalog.shelves(in: category).map(\.id.rawValue))
            } else if showsCategoryNote {
                // The viewer moved off Try Again while it is still there.
                retryHandoff = nil
            }
        }
        .onChange(of: showsCategoryNote) { _, shown in
            guard !shown, let before = retryHandoff else { return }
            retryHandoff = nil
            let shelves = catalog.shelves(in: category)
            let recovered = shelves.first { !before.contains($0.id.rawValue) } ?? shelves.first
            guard let shelf = recovered, let anime = shelf.items.first else {
                barFocus = category
                return
            }
            let spot = Spot(row: shelf.id.rawValue, anime: anime.id)
            handOff(isDone: { focus == spot }, apply: { focus = spot })
        }
        #if os(tvOS)
        // The season controls are shorter than a row, so focus scrolling alone stopped with the last row
        // half under the category bar. They stop where a row's title does instead.
        .onChange(of: archiveSeasonFocused || archiveYearFocus != nil) { _, entered in
            // Once on entering the section, from any of its controls; not on moves within it.
            guard entered else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                // The scroll view reaches `rowOverlap` up under the category bar: put the section's top
                // that far down its height, just below the bar.
                let height = 1080 - Self.inspectorHeight - Self.barHeight + Self.rowOverlap
                scrollPosition.scrollTo(id: Self.archiveHeaderID, anchor: UnitPoint(x: 0, y: Self.rowOverlap / height))
            }
        }
        #endif
        .onChange(of: archiveRetryFocused) { _, focused in
            if focused {
                archiveRetryArmed = true
            } else if catalog.archiveFailure[archiveSeason] != nil {
                archiveRetryArmed = false
            }
        }
        .onChange(of: catalog.archiveFailure[archiveSeason] == nil) { _, recovered in
            guard recovered, archiveRetryArmed else { return }
            archiveRetryArmed = false
            if let first = catalog.archive[archiveSeason]?.first {
                let spot = Spot(row: "\(Self.archiveHeaderID)-0", anime: first.id)
                handOff(isDone: { focus == spot }, apply: { focus = spot })
            } else {
                handOff(isDone: { archiveSeasonFocused }, apply: { archiveSeasonFocused = true })
            }
        }
        .onDisappear { handoffTask?.cancel() }
        .task(id: archiveRequest) {
            if archiveRequest != nil { await appState.loadSeasonArchive(archiveSeason) }
        }
    }

    private struct InspectionKey: Hashable {
        let spot: Spot?
        let category: DiscoverCategory
        /// The category's first show, so the header fills in when a category's rows arrive late.
        let firstShow: Int?
    }

    /// The first show of the category on screen.
    private var firstShow: Inspected? {
        guard let shelf = catalog.shelves(in: category).first, let anime = shelf.items.first else { return nil }
        return Inspected(anime: anime, reason: shelf.reason(forItemAt: 0))
    }

    private var firstSpot: Spot? {
        guard let shelf = catalog.shelves(in: category).first, let anime = shelf.items.first else { return nil }
        return Spot(row: shelf.id.rawValue, anime: anime.id)
    }

    // MARK: Categories

    private var categoryBar: some View {
        HStack(spacing: 12) {
            ForEach(DiscoverCategory.allCases) { item in
                Button(item.title) {
                    // Select confirms the category and steps into its first row.
                    focus = firstSpot
                }
                .tvButtonStyle(CategoryPillStyle(isSelected: item == category))
                .tvFocused($barFocus, equals: item)
                #if os(macOS)
                .tvMoveCommand { direction in
                    guard direction == .down, let firstSpot else { return false }
                    focus = firstSpot
                    return true
                }
                #endif
                .accessibilityAddTraits(item == category ? .isSelected : [])
            }

            Spacer(minLength: 0)

            ActionMenu(actions: DiscoverShelfKind.allCases.map { kind in
                let title = kind.title(in: catalog.season)
                return MenuAction(title: title) {
                    openCollection(DiscoverCollection(title: title, request: kind.request(in: catalog.season)))
                }
            }) { Label("All Lists", systemImage: "square.grid.2x2") }
                .tvButtonStyle(CategoryPillStyle(isSelected: false))

            ActionMenu(actions: AnimeGenre.all.map { genre in
                MenuAction(title: genre) {
                    openCollection(DiscoverCollection(title: genre, request: BrowseRequest(sort: .popular, genres: [genre])))
                }
            }) { Label("Genres", systemImage: "tag") }
                .tvButtonStyle(CategoryPillStyle(isSelected: false))
        }
        .padding(.horizontal, TVStyle.edge)
        .padding(.top, 6)
        .frame(height: Self.barHeight, alignment: .top)
        .tvFocusSection()
        .accessibilityIdentifier("discover.categories")
    }

    private func items(inRow row: String) -> [BaseAnime] {
        if row.hasPrefix(Self.archiveHeaderID) { return catalog.archive[archiveSeason] ?? [] }
        return catalog.shelves.first { $0.id.rawValue == row }?.items ?? []
    }

    private func inspection(at spot: Spot) -> Inspected? {
        if let id = spot.airingID, let airing = schedule.airingToday.first(where: { $0.id == id }) {
            let clock = airing.time.formatted(date: .omitted, time: .shortened)
            return Inspected(anime: airing.anime, reason: "\(airing.label) · Today at \(clock)")
        }
        let items = items(inRow: spot.row)
        guard let index = items.firstIndex(where: { $0.id == spot.anime }) else { return nil }
        let banners = [index - 1, index + 1].filter(items.indices.contains).compactMap {
            items[$0].bannerImage.flatMap(URL.init(string:))
        }
        let pipeline = ImagePipeline.shared
        Task { await pipeline.prefetch(urls: banners, maxPixelSize: ArtworkSize.backdrop) }
        return Inspected(anime: items[index], reason: reason(at: spot, index: index))
    }

    private func reason(at spot: Spot, index: Int) -> String? {
        if let shelf = catalog.shelves.first(where: { $0.id.rawValue == spot.row }) {
            return shelf.reason(forItemAt: index)
        }
        guard spot.row.hasPrefix(Self.archiveHeaderID + "-") else { return nil }
        // items(inRow:) returns the entire archive, not just this row of the grid.
        return "#\(index + 1) most followed of \(archiveSeason.title)"
    }

    private func row(_ shelf: DiscoverShelf) -> some View {
        TVShelf(shelf.title, note: shelf.explanation, spacing: shelf.isRanked ? 30 : TVStyle.cardGap) {
            ForEach(Array(shelf.items.enumerated()), id: \.element.id) { index, anime in
                PosterLink(
                    anime: anime,
                    rank: shelf.isRanked && index < 10 ? index + 1 : nil,
                    score: Format.score(anime.meanScore)
                )
                .tvFocused($focus, equals: Spot(row: shelf.id.rawValue, anime: anime.id))
            }
            Button("See All") {
                openCollection(DiscoverCollection(title: shelf.title, request: shelf.id.request(in: shelf.season)))
            }
            .tvButtonStyle(TVPillButtonStyle())
        }
    }

    private var airingToday: some View {
        let items = schedule.airingToday
        return VStack(alignment: .leading, spacing: 0) {
            TVShelf("Airing Today") {
                ForEach(items) { airing in
                    AiringPoster(airing: airing)
                        .tvFocused($focus, equals: Spot(row: "today", anime: airing.anime.id, airingID: airing.id))
                }
                Button("Full Schedule") {
                    schedule.selection = nil
                    schedule.mine = false
                    appState.selectedTab = .schedule
                }
                .tvButtonStyle(TVPillButtonStyle())
            }
            ScheduleStatus(day: schedule.today, empty: items.isEmpty)
        }
        .onAppear { schedule.shelfVisible = true }
        .onDisappear { schedule.shelfVisible = false }
    }

    /// A failure to report, or nothing at all to show once loading is over. A note whose Try Again has
    /// focus stays through that retry, so the handoff waits for the result instead of the skeleton.
    private var showsCategoryNote: Bool {
        if catalog.failure(in: category) != nil { return true }
        let shelves = catalog.shelves(in: category)
        guard shelves.isEmpty else { return false }
        return retryHandoff != nil || !(shelves.count < category.kinds.count && catalog.isLoading(category))
    }

    /// Moves focus to a control that is being built in this same update: focus can only move to what
    /// is on screen, so ask a few times. Stops as soon as the target has it, when anything else moves
    /// focus meanwhile (the viewer pressed something), or when the page goes away.
    private func handOff(isDone: @escaping () -> Bool, apply: @escaping () -> Void) {
        handoffTask?.cancel()
        handoffTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            apply()
            for _ in 0..<6 {
                let before = focusSnapshot
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, !isDone(), focusSnapshot == before else { return }
                apply()
            }
        }
    }

    /// Shown in place of a category's rows when none of them could be shown, or under them when some
    /// failed.
    private var categoryNote: some View {
        let failure = catalog.failure(in: category)
        let partial = !catalog.shelves(in: category).isEmpty
        return VStack(alignment: .leading, spacing: 14) {
            // The button shares the title's line: rows scroll the focused control up under the bar, and
            // a button below the text hid the title and message above it.
            HStack(spacing: 28) {
                Text(failure == nil ? "Nothing in \(category.title) Right Now"
                     : partial ? "Some Lists Didn't Load" : "Couldn't Load \(category.title)")
                    .font(TVStyle.shelfTitle)
                    .foregroundStyle(.white)
                Button(catalog.isLoading(category) ? "Trying Again…" : "Try Again") { appState.reloadDiscovery(category) }
                    .tvButtonStyle(TVPillButtonStyle())
                    .remoteFocused($retryFocused)
                    .accessibilityIdentifier("discover.retry")
            }
            Text(failure ?? "AniList returned no titles for these lists.")
                .font(.system(size: 27))
                .foregroundStyle(TVStyle.textSecondary)
                .frame(maxWidth: 900, alignment: .leading)
        }
        .padding(.horizontal, TVStyle.edge)
        .padding(.top, 8)
        .padding(.bottom, category == .seasonal ? 30 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvFocusSection()
        .accessibilityIdentifier("discover.categoryNote")
    }

    // MARK: Seasonal archive

    @ViewBuilder
    private var archive: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Browse by Season")
                .font(TVStyle.shelfTitle)
                .foregroundStyle(.white)

            HStack(spacing: 40) {
                TabsPicker(
                    title: "Season", selection: $archiveSeason.name,
                    options: Array(AnimeSeason.Name.allCases), label: \.title
                )
                .fixedSize()
                .remoteFocused($archiveSeasonFocused)

                HStack(spacing: 18) {
                    if archiveSeason.year > 1900 {
                        Button {
                            archiveSeason.year -= 1
                            if archiveSeason.year == 1900 { archiveYearFocus = 1 }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .accessibilityLabel("Previous year")
                        .tvFocused($archiveYearFocus, equals: -1)
                    }

                    Text(String(archiveSeason.year))
                        .font(.system(size: 31, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 96)
                        .accessibilityLabel("Year \(archiveSeason.year)")

                    if archiveSeason.year <= catalog.season.year {
                        Button {
                            archiveSeason.year += 1
                            if archiveSeason.year > catalog.season.year { archiveYearFocus = -1 }
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .accessibilityLabel("Next year")
                        .tvFocused($archiveYearFocus, equals: 1)
                    }
                }
                .tvButtonStyle(TVPillButtonStyle())
            }
        }
        .padding(.horizontal, TVStyle.edge)
        .padding(.top, 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvFocusSection()
        #if os(macOS)
        // The section's top just below the category bar, where tvOS scrolls it.
        .tvFocusScroll { control, _ in control.midY - Self.rowOverlap - Self.archiveControlsMiddle }
        #endif
        .overlay(alignment: .top) {
            Color.clear.frame(height: 1).id(Self.archiveHeaderID)
        }

        if let items = catalog.archive[archiveSeason] {
            if items.isEmpty {
                archiveNote("Nothing is listed for \(archiveSeason.title).")
            } else {
                let rows = stride(from: 0, to: items.count, by: PosterGrid.columns).map {
                    Array(items[$0..<min($0 + PosterGrid.columns, items.count)])
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { index, rowItems in
                    let rowID = "\(Self.archiveHeaderID)-\(index)"
                    HStack(alignment: .top, spacing: Self.archiveGap) {
                        ForEach(rowItems) { anime in
                            PosterLink(anime: anime, score: Format.score(anime.meanScore))
                                .tvFocused($focus, equals: Spot(row: rowID, anime: anime.id))
                        }
                    }
                    .padding(.horizontal, TVStyle.edge)
                    // Spaced like a titled row, so each row of the grid stops in the same place under
                    // the bar with the row before it out of sight.
                    .padding(.top, TVStyle.shelfHeaderHeight)
                    .padding(.bottom, TVStyle.shelfBottomInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // A section on the Mac returns to its last poster, so Up and Down changed columns.
                    #if os(tvOS)
                    .focusSection()
                    #endif
                }
            }
        } else if let failure = catalog.archiveFailure[archiveSeason] {
            // One line, so the message stays in view when the button scrolls up under the bar.
            HStack(spacing: 28) {
                Button(catalog.archiveLoading.contains(archiveSeason) ? "Trying Again…" : "Try Again") {
                    if !catalog.archiveLoading.contains(archiveSeason) { archiveAttempt += 1 }
                }
                .tvButtonStyle(TVPillButtonStyle())
                .remoteFocused($archiveRetryFocused)
                Text(failure)
                    .font(.system(size: 27))
                    .foregroundStyle(TVStyle.textSecondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, TVStyle.edge)
            .padding(.vertical, 40)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        }
    }

    private func archiveNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 27))
            .foregroundStyle(TVStyle.textSecondary)
            .padding(.horizontal, TVStyle.edge)
            .padding(.vertical, 60)
    }
}

struct DiscoverCollection: Hashable {
    let title: String
    let request: BrowseRequest
}

/// This page owns its results so opening a list never changes the viewer's Search filters.
struct CollectionView: View {
    let collection: DiscoverCollection
    @Environment(AppState.self) private var appState
    @State private var items: [BaseAnime] = []
    @State private var page = 0
    @State private var hasNext = true
    @State private var loading = true
    @State private var failure: String?
    @FocusState private var moreFocused: Bool
    @FocusState private var focus: Int?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                Text(collection.title)
                    .font(.system(size: 48, weight: .bold))
                    .padding(.horizontal, TVStyle.edge)
                TVFocusGrid(items, columns: PosterGrid.columns) { anime in
                    PosterLink(anime: anime, score: Format.score(anime.meanScore))
                        .tvFocused($focus, equals: anime.id)
                }
                HStack(spacing: 24) {
                    if let failure { Text(failure) }
                    if hasNext, page > 0 || failure != nil {
                        Button(failure == nil ? "Load More" : "Try Again") {
                            loading = true
                        }
                        .tvButtonStyle(TVPillButtonStyle())
                        .remoteFocused($moreFocused)
                    } else if items.isEmpty && !hasNext {
                        Text("No titles in this list yet.").remoteFocusable()
                    }
                    if loading { ProgressView() }
                }
                .padding(.horizontal, TVStyle.edge)
            }
            .padding(.vertical, 60)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .ignoresSafeArea(edges: .horizontal)
        .background(Theme.canvas.ignoresSafeArea())
        .hidesTabBar()
        .task(id: loading) {
            if loading { await load() }
        }
    }

    private func load() async {
        let client = appState.client
        var request = collection.request
        request.page = page + 1
        do {
            let result = try await client.browse(request)
            guard !Task.isCancelled, client === appState.client else { return }
            if result.items.isEmpty, result.freshness?.stale == true {
                throw SeikaiClientError.unavailable("This list is still refreshing.")
            }
            var seen = Set(items.map(\.id))
            let additions = result.items.filter { seen.insert($0.id).inserted }
            items += additions
            hasNext = result.hasNext
            if page == 0 || moreFocused { focus = additions.first?.id ?? items.last?.id }
            page = request.page
            failure = nil
        } catch {
            guard !Task.isCancelled, client === appState.client else { return }
            failure = SeikaiClientError.viewerMessage(for: error, host: client.host)
        }
        loading = false
    }
}

/// A category in Discover's bar. The one being shown stays lit when focus is elsewhere; the focused one
/// is solid white like every other focused control.
private struct CategoryPillStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, isSelected: isSelected)
    }

    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let isSelected: Bool
        @TVControlFocus private var isFocused

        var body: some View {
            configuration.label
                .font(.system(size: 27, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(isFocused ? Color.black : (isSelected ? Color.white : TVStyle.textSecondary))
                .padding(.horizontal, 28)
                .frame(height: 58)
                .background(
                    Capsule().fill(isFocused ? Color.white : (isSelected ? Theme.surfaceStrong : Color.clear))
                )
                .scaleEffect(isFocused ? TVStyle.capsuleLift : 1)
                .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: 18, y: 10)
                .animation(TVStyle.focusSpring, value: isFocused)
                .animation(.easeOut(duration: 0.18), value: isSelected)
        }
    }
}

/// The focused show's browse metadata. Each line has a fixed height so focus changes don't shift it.
struct DiscoverInspector: View {
    let anime: BaseAnime?
    var reason: String? = nil
    let listStatus: (BaseAnime) -> String?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            HeroBackdrop(anime: anime, height: DiscoverView.inspectorHeight)

            if let anime {
                let status = listStatus(anime)
                VStack(alignment: .leading, spacing: 0) {
                    Text(anime.displayTitle)
                        .font(.system(size: 42, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: 1040, alignment: .leading)
                        .frame(height: 104, alignment: .bottom)
                        .padding(.bottom, 10)

                    // The line keeps its height when there is no reason.
                    Text(reason ?? " ")
                        .font(.system(size: 27, weight: .semibold))
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .shadow(color: .black.opacity(0.35), radius: 14, y: 3)
                        .frame(maxWidth: 1180, alignment: .leading)
                        .frame(height: 40)
                        .padding(.bottom, 6)

                    HStack(spacing: 18) {
                        if let status {
                            Label(AppState.statusTitle(status), systemImage: "checkmark")
                                .font(.system(size: 23, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Theme.surfaceStrong, in: Capsule())
                        }
                        MetadataLine(parts: Self.facts(for: anime), font: .system(size: 26, weight: .medium))
                    }
                    // As tall as the list chip, so the lines around it don't shift when a show has one.
                    .frame(height: 40)
                }
                .padding(.horizontal, TVStyle.edge)
                .padding(.bottom, 22)
                .id(anime.id)
                .transition(.opacity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    ([reason, anime.displayTitle, status.map(AppState.statusTitle)].compactMap { $0 }
                        + Self.facts(for: anime))
                        .filter { !$0.isEmpty }.joined(separator: ", ")
                )
                .accessibilityIdentifier("discover.inspector")
            }
        }
        .frame(maxWidth: .infinity)
        .clipped()
    }

    /// "Fall 2026 · TV · 12 episodes · Airing · Action, Fantasy"
    static func facts(for anime: BaseAnime) -> [String] {
        var facts: [String] = []
        if let year = anime.seasonYear {
            facts.append([anime.season?.capitalized, String(year)].compactMap { $0 }.joined(separator: " "))
        }
        if let format = Format.mediaFormat(anime.format) { facts.append(format) }
        if anime.format != "MOVIE", let episodes = Format.episodeCount(anime.episodes) { facts.append(episodes) }
        if let status = Format.airingStatus(anime.status) { facts.append(status) }
        if let genres = anime.genres?.prefix(3), !genres.isEmpty { facts.append(genres.joined(separator: ", ")) }
        return facts
    }

}

/// The header's artwork. The picture on screen stays until the next one has loaded, then the new one
/// fades in over it: the header never drops to a blank or a placeholder between two shows. A picture
/// that arrives after focus has moved on is never shown.
struct HeroBackdrop: View {
    let anime: BaseAnime?
    let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Pictures on screen, oldest at the bottom. More than one only while a fade is running.
    @State private var layers: [Layer] = []

    struct Layer: Identifiable {
        let id = UUID()
        let animeID: Int
        let title: String
        let image: PlatformImage?
        let tintHex: String?
        /// Covers stand in when a show has no banner; stretched this wide they are only good blurred.
        let isBanner: Bool
    }

    var body: some View {
        ZStack {
            Theme.canvas

            ForEach(layers) { layer in
                Color.clear
                    .overlay {
                        if let image = layer.image {
                            Image(platformImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            ArtworkPlaceholder(tintHex: layer.tintHex)
                        }
                    }
                    .clipped()
                    .blur(radius: layer.isBanner ? 0 : 40)
                    .clipped()
                    // The picture underneath stays whole while this one fades in, so the header never
                    // dims in the middle of a change; it is removed, unseen, once it is covered.
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }

            HeroScrim()
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .task(id: anime?.id) { await load() }
        .accessibilityElement()
        .accessibilityIdentifier("show.backdrop")
        .accessibilityLabel("Artwork")
        .accessibilityValue(layers.last?.title ?? "")
    }

    private func load() async {
        guard let anime else {
            layers.removeAll()
            return
        }
        guard anime.id != layers.last?.animeID else { return }
        let pipeline = ImagePipeline.shared
        var image: PlatformImage?
        if let url = anime.bannerImage.flatMap(URL.init(string:)) {
            image = await pipeline.image(for: url, maxPixelSize: ArtworkSize.backdrop)
        }
        let isBanner = image != nil
        if !isBanner, !Task.isCancelled, let cover = anime.coverImage?.best.flatMap(URL.init(string:)) {
            image = await pipeline.image(for: cover, maxPixelSize: ArtworkSize.poster)
        }
        // Focus has moved on while this was loading: the picture is for a show no longer selected.
        guard !Task.isCancelled else { return }
        show(Layer(
            animeID: anime.id, title: anime.displayTitle, image: image, tintHex: anime.coverImage?.color,
            isBanner: isBanner
        ))
    }

    private func show(_ layer: Layer) {
        guard layers.last?.animeID != layer.animeID else { return }
        guard !layers.isEmpty else {
            layers = [layer]
            return
        }
        // Reduce Motion keeps the change a dissolve, as the system does, but a brief one.
        withAnimation(.easeInOut(duration: reduceMotion ? 0.15 : 0.5)) {
            layers.append(layer)
        } completion: {
            if let index = layers.firstIndex(where: { $0.id == layer.id }), index > 0 {
                layers.removeFirst(index)
            }
        }
    }
}

#if DEBUG
/// Simulator and UI tests: counts the two ways the rows' scrolling has gone wrong. The page must not
/// move at all while focus goes along a row, and when it moves to another row it must go one way,
/// never back and forth. Both happened when the app scrolled the rows as well as tvOS.
@MainActor
final class DiscoverScrollProbe {
    private var offset: CGFloat = 0
    private var direction: CGFloat = 0
    private var changedAt: TimeInterval = 0
    private var focusedRow: String?
    /// When focus last moved from one poster to another in the same row.
    private var movedAlongRowAt: TimeInterval?
    private var scrollsAlongRow = 0
    private var reversals = 0

    var report: String { "alongRow=\(scrollsAlongRow) reversals=\(reversals)" }

    func focusMoved(toRow row: String?) {
        // Focus leaves a poster (nil) before it lands in another row; a scroll from then on belongs
        // to the change of row.
        guard let row else {
            movedAlongRowAt = nil
            return
        }
        movedAlongRowAt = row == focusedRow ? CACurrentMediaTime() : nil
        focusedRow = row
    }

    func scrolled(to newOffset: CGFloat) {
        let now = CACurrentMediaTime()
        let newDirection: CGFloat = newOffset > offset ? 1 : -1
        if now - changedAt < 0.3, direction != 0, newDirection != direction { reversals += 1 }
        if let movedAlongRowAt, now - movedAlongRowAt < 1 { scrollsAlongRow += 1 }
        (offset, direction, changedAt) = (newOffset, newDirection, now)
    }
}
#endif
