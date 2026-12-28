import SwiftUI

/// One visible request for both tabs. Switching from Airing Today to the same
/// day in Schedule keeps even a pending read alive. MainTabView scopes it to a grant.
struct ScheduleTabs: ViewModifier {
    @Environment(AppState.self) private var appState
    @State private var schedule = AiringSchedule()

    private var day: ScheduleDay? {
        guard appState.catalogVisible else { return nil }
        switch appState.selectedTab {
        case .schedule: return schedule.selectedDay
        case .discover where schedule.shelfVisible: return schedule.today
        default: return nil
        }
    }

    func body(content: Content) -> some View {
        let day = self.day
        let client = appState.client
        content
            .environment(schedule)
            .task(id: day != nil) {
                guard day != nil else { return }
                while !Task.isCancelled {
                    schedule.now = .now
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                }
            }
            .task(id: Request(day: day, attempt: schedule.attempt)) {
                guard let day else { return }
                // Skip transient stops when crossing the tab bar or changing dates.
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                while !Task.isCancelled, client === appState.client {
                    await schedule.load(day, using: client)
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                }
            }
    }

    private struct Request: Equatable {
        let day: ScheduleDay?
        let attempt: Int
    }
}

@MainActor @Observable
final class AiringSchedule {
    var now = Date()
    var shelfVisible = false
    var selection: Date?
    var mine = false
    var attempt = 0
    private(set) var pages: [String: SchedulePage] = [:]
    private(set) var failures: [String: String] = [:]
    private(set) var loading: Set<String> = []
    private let calendar: Calendar

    init(calendar: Calendar = .autoupdatingCurrent) {
        self.calendar = calendar
    }

    var today: ScheduleDay { ScheduleDay(now, calendar: calendar) }

    // Keep a UTC day on either side of the local window for time zone offsets.
    var days: [Date] {
        (-6...7).compactMap { calendar.date(byAdding: .day, value: $0, to: now) }.map { calendar.startOfDay(for: $0) }
    }

    var selectedDay: ScheduleDay {
        guard let selection, days.contains(selection) else { return today }
        return ScheduleDay(selection, calendar: calendar)
    }

    var airingToday: [Airing] {
        let items = today.airings(in: pages)
        return items.filter { $0.time > now } + items.filter { $0.time <= now }.reversed()
    }

    func load(_ day: ScheduleDay, using client: SeikaiClient) async {
        await withTaskGroup(of: Void.self) { group in
            for date in day.utcDates {
                if let page = pages[date], page.freshness?.stale != true,
                   Date().timeIntervalSince(page.loadedAt) < 300 { continue }
                group.addTask { await self.load(date, using: client) }
            }
        }
    }

    private func load(_ date: String, using client: SeikaiClient) async {
        loading.insert(date)
        defer { loading.remove(date) }
        do {
            let page = try await client.schedule(utcDate: date)
            guard !Task.isCancelled else { return }
            pages[date] = page
            failures[date] = nil
        } catch {
            guard !Task.isCancelled else { return }
            failures[date] = SeikaiClientError.viewerMessage(for: error, host: client.host)
        }
    }
}

extension Airing {
    var label: String { anime.format == "MOVIE" ? "Movie" : "Episode \(episode)" }

    func slot(at now: Date) -> String {
        let clock = time.formatted(date: .omitted, time: .shortened)
        let minutes = Int(ceil(time.timeIntervalSince(now) / 60))
        if minutes <= 0 { return "\(clock) · Aired" }
        return minutes < 60 ? "\(clock) · in \(minutes) min" : clock
    }
}

struct AiringPoster: View {
    @Environment(AiringSchedule.self) private var schedule
    let airing: Airing

    var body: some View {
        let slot = airing.slot(at: schedule.now)
        PosterLink(anime: airing.anime, subtitle: slot, badge: airing.label)
            .accessibilityLabel("\(airing.anime.displayTitle), \(airing.label), \(slot)")
    }
}

/// A delayed or failed UTC page must not hide the rest of a local day.
struct ScheduleStatus: View {
    @Environment(AiringSchedule.self) private var schedule
    let day: ScheduleDay
    let empty: Bool
    var mine = false

    var body: some View {
        let dates = day.utcDates
        let failure = dates.compactMap { schedule.failures[$0] }.first
        let missing = dates.contains { schedule.pages[$0] == nil }
        let stale: CatalogFreshness? = dates.reduce(nil) { CatalogFreshness.oldest($0, schedule.pages[$1]?.freshness) }
        if failure != nil || missing || empty || stale?.stale == true {
            HStack(spacing: 24) {
                if let failure {
                    Text(empty ? "Couldn't load the schedule. \(failure)" : "Some airings couldn't load. \(failure)")
                    // Stays through a retry, so focus keeps its place.
                    let isRetrying = !schedule.loading.isDisjoint(with: dates)
                    Button(isRetrying ? "Trying Again…" : "Try Again") { if !isRetrying { schedule.attempt += 1 } }
                        .tvButtonStyle(TVPillButtonStyle())
                } else if missing {
                    ProgressView()
                    Text("Loading schedule…")
                } else if empty {
                    Text(mine ? "Nothing on your list airs this day." : "No episodes scheduled for this day.")
                } else if let date = stale?.asOf {
                    Text("Last updated \(date.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("Showing a saved schedule.")
                }
            }
            .font(.system(size: 26))
            .foregroundStyle(TVStyle.textSecondary)
            .padding(.horizontal, TVStyle.edge)
            .padding(.vertical, 12)
            .tvFocusRow()
        }
    }
}

struct ScheduleView: View {
    @Environment(AppState.self) private var appState
    @Environment(AiringSchedule.self) private var schedule

    private enum Period: String, CaseIterable {
        case morning = "Morning", afternoon = "Afternoon", evening = "Evening"

        init(_ date: Date) {
            let hour = Calendar.current.component(.hour, from: date)
            self = hour < 12 ? .morning : hour < 18 ? .afternoon : .evening
        }
    }

    var body: some View {
        let day = schedule.selectedDay
        let items = day.airings(in: schedule.pages).filter { item in
            guard schedule.mine else { return true }
            guard let status = appState.listStatus(for: item.anime.id) else { return false }
            return status != CatalogListStatus.dropped.viewStatus
        }
        let periods = Dictionary(grouping: items) { Period($0.time) }
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 32) {
                header(day.start)
                if schedule.mine, appState.library.isEmpty, appState.libraryPhase != .loaded {
                    if case .failed(let message) = appState.libraryPhase {
                        HStack {
                            Text(message)
                            Button("Retry Library") { Task { await appState.refreshAll() } }
                                .tvButtonStyle(TVPillButtonStyle())
                        }
                        .padding(.horizontal, TVStyle.edge)
                        .tvFocusRow()
                    } else {
                        ProgressView("Loading your list…").padding(.horizontal, TVStyle.edge)
                    }
                } else {
                    ScheduleStatus(day: day, empty: items.isEmpty, mine: schedule.mine)
                }
                ForEach(Period.allCases, id: \.self) { period in
                    if let airings = periods[period] {
                        Text(period.rawValue)
                            .font(TVStyle.shelfTitle)
                            .padding(.horizontal, TVStyle.edge)
                            .accessibilityAddTraits(.isHeader)
                        TVFocusGrid(airings, columns: PosterGrid.columns) { airing in
                            AiringPoster(airing: airing)
                        }
                    }
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 80)
        }
        .scrollIndicators(.never)
        .ignoresSafeArea(edges: .horizontal)
        .background(Theme.canvas.ignoresSafeArea())
    }

    private func header(_ selected: Date) -> some View {
        @Bindable var schedule = schedule
        let days = schedule.days
        let index = days.firstIndex(of: selected) ?? 6
        let first = min(max(index - 2, 0), days.count - 7)
        let selection = Binding(get: { selected }, set: { schedule.selection = $0 == schedule.today.start ? nil : $0 })
        return VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 26) {
                Text(selected.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                    .font(.system(size: 40, weight: .bold))
                Text(TimeZone.current.localizedName(for: .generic, locale: .current) ?? TimeZone.current.identifier)
                    .font(.system(size: 24))
                    .foregroundStyle(TVStyle.textSecondary)
                Spacer()
                TabsPicker(title: "Show airings", selection: $schedule.mine, options: [false, true]) { $0 ? "My List" : "All" }
                    .fixedSize()
            }
            .tvFocusRow()
            HStack(spacing: 24) {
                Button { selection.wrappedValue = days[index - 1] } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Previous day")
                    .disabled(index == 0)
                    .tvButtonStyle(TVPillButtonStyle())
                TabsPicker(title: "Day", selection: selection, options: Array(days[first..<(first + 7)])) { day in
                    day == schedule.today.start ? "Today" : day.formatted(.dateTime.weekday(.abbreviated).day())
                }
                Button { selection.wrappedValue = days[index + 1] } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Next day")
                    .disabled(index == days.count - 1)
                    .tvButtonStyle(TVPillButtonStyle())
            }
            .tvFocusRow()
        }
        .padding(.horizontal, TVStyle.edge)
    }
}
