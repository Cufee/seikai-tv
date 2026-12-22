import os
import SwiftUI

// MARK: - Tokens

/// One visual language for every screen: a near-black canvas, white type, and artwork as the only colour.
/// Layout numbers are in points on the 1920×1080 tvOS canvas.
enum Theme {
    static let canvas = Color(red: 16 / 255, green: 17 / 255, blue: 18 / 255)
    static let surfaceStrong = Color.white.opacity(0.13)
    static let hairline = Color.white.opacity(0.10)
    static let progressTrack = Color.white.opacity(0.30)
    static let accent = Color.white

    /// A poster with its two-line title (a subtitle adds a line). `TVCardLabel` keeps 5 % of the
    /// artwork's height plus 8 pt between the two, room for the focused poster to grow.
    static let posterCardHeight: CGFloat = TVStyle.posterSize.height + 28 + TVStyle.cardTitleHeight
}

/// Decode sizes in pixels. Apple TV 4K renders the UI at 2×, and focus scales cards up ~10%.
enum ArtworkSize {
    static let poster: CGFloat = 600
    // Include the focused card's lift. The player panel can reuse the same decode.
    static func thumbnail(scale: CGFloat) -> CGFloat { max(900, TVStyle.thumbSize.width * scale * 1.1) }
    static let backdrop: CGFloat = 1920
}

// MARK: - Artwork

/// Remote artwork with a quiet tinted placeholder so missing or slow images never look broken.
struct Artwork: View {
    let url: String?
    var maxPixelSize: CGFloat = ArtworkSize.poster
    var tintHex: String? = nil
    var placeholderSymbol: String? = nil
    var episodeNumber: Int? = nil

    var body: some View {
        // The image sits in an overlay so an aspect-fill picture can never widen its container;
        // the frame the caller sets is the frame the artwork gets.
        Color.clear
            .overlay {
                CachedArtworkView(urlString: url, maxPixelSize: maxPixelSize, contentMode: .fill) {
                    ArtworkPlaceholder(tintHex: tintHex, symbol: episodeNumber == nil ? placeholderSymbol : nil)
                        .overlay {
                            if let episodeNumber {
                                Text("E\(episodeNumber)")
                                    .font(.title.bold().monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                }
            }
            .clipped()
    }
}

struct ArtworkPlaceholder: View {
    var tintHex: String? = nil
    var symbol: String? = nil

    var body: some View {
        let tint = Color(hex: tintHex) ?? Color(red: 0.30, green: 0.34, blue: 0.46)
        ZStack {
            Color(red: 0.075, green: 0.08, blue: 0.10)
            LinearGradient(
                colors: [tint.opacity(0.42), tint.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(.white.opacity(0.22))
            }
        }
    }
}

/// Thin progress bar drawn inside the bottom edge of a thumbnail.
struct ProgressStrip: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(Theme.progressTrack)
            .frame(height: 5)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Theme.accent)
                    .scaleEffect(x: min(1, max(0.02, fraction)), y: 1, anchor: .leading)
            }
            .clipShape(Capsule())
    }
}

// MARK: - Cards

/// 2:3 poster with a two-line title. Use as the label of a `.borderless` button. The kit's `TVCardLabel`
/// decides focus: only the artwork lifts, and the text moves out of its way without growing.
struct PosterCardLabel: View {
    let anime: BaseAnime
    var subtitle: String? = nil
    /// Short note drawn on the artwork, such as "E7 · Sat".
    var badge: String? = nil
    /// The show's score, such as "★ 8.5", drawn in the artwork's top corner.
    var score: String? = nil
    var size: CGSize = TVStyle.posterSize

    var body: some View {
        TVCardLabel(size: size, cornerRadius: TVStyle.cardRadius) {
            Artwork(
                url: anime.coverImage?.best,
                maxPixelSize: ArtworkSize.poster,
                tintHex: anime.coverImage?.color,
                placeholderSymbol: "film"
            )
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .bottomLeading) {
                if let badge {
                    ArtworkBadge(text: badge)
                        .padding(10)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let score {
                    ArtworkBadge(text: score)
                        .padding(10)
                }
            }
        } caption: {
            VStack(alignment: .leading, spacing: 4) {
                Text(anime.displayTitle)
                    .font(TVStyle.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    // Always two lines tall. A row takes its height from its first card, so a short
                    // first title would otherwise cut every longer title after it down to one line.
                    .frame(height: TVStyle.cardTitleHeight, alignment: .topLeading)
                if let subtitle {
                    Text(subtitle)
                        .font(TVStyle.cardSubtitle)
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// Small dark capsule drawn over artwork.
struct ArtworkBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 23, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.68), in: Capsule())
    }
}

/// A poster with its chart position: a large outlined numeral tucked behind the poster's left edge.
struct RankedPosterLabel: View {
    let rank: Int
    let anime: BaseAnime
    var subtitle: String? = nil
    var badge: String? = nil
    var score: String? = nil

    var body: some View {
        let numeral = RankNumeral(text: "\(rank)")
        HStack(alignment: .top, spacing: -30) {
            numeral
                .stroke(Color.white.opacity(0.5), style: StrokeStyle(lineWidth: 3, lineJoin: .round))
                .frame(width: numeral.width(forHeight: RankNumeral.height), height: RankNumeral.height)
                // The numeral stands on the poster's bottom edge, whatever sits below the poster.
                .frame(height: TVStyle.posterSize.height - 6, alignment: .bottom)
                .accessibilityHidden(true)

            PosterCardLabel(anime: anime, subtitle: subtitle, badge: badge, score: score)
        }
    }
}

/// The outline of a number set in the heavy system face, scaled so its digits are exactly as tall as
/// the frame it is given.
struct RankNumeral: Shape {
    let text: String

    static let height: CGFloat = 190
    private static let referenceSize: CGFloat = 100
    private static let tracking: CGFloat = -6

    private var line: (CTLine, PlatformFont) {
        let font = PlatformFont.systemFont(ofSize: Self.referenceSize, weight: .heavy)
        let string = NSAttributedString(string: text, attributes: [.font: font, .kern: Self.tracking])
        return (CTLineCreateWithAttributedString(string), font)
    }

    func width(forHeight height: CGFloat) -> CGFloat {
        let (line, font) = line
        let scale = height / font.capHeight
        return (CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) - Self.tracking) * scale
    }

    func path(in rect: CGRect) -> Path {
        let (line, font) = line
        let scale = rect.height / font.capHeight
        let glyphs = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var runGlyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &runGlyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            for (glyph, position) in zip(runGlyphs, positions) {
                guard let outline = CTFontCreatePathForGlyph(font as CTFont, glyph, nil) else { continue }
                glyphs.addPath(outline, transform: CGAffineTransform(translationX: position.x, y: position.y))
            }
        }
        // Glyph outlines have y pointing up from the baseline; the frame's baseline is its bottom edge.
        let transform = CGAffineTransform(translationX: rect.minX, y: rect.maxY).scaledBy(x: scale, y: -scale)
        // The heavy face draws some digits ("2") as overlapping pieces. Stroked as they are, the seams
        // show as a knot inside the numeral; merged, only the outer outline is left.
        return Path(glyphs.normalized(using: .winding)).applying(transform)
    }
}

/// 16:9 episode thumbnail with optional progress, a watched mark, and two text lines.
struct EpisodeCardLabel: View {
    @Environment(\.displayScale) private var displayScale
    let episode: AnimeEpisode
    var tintHex: String? = nil
    let title: String
    var subtitle: String? = nil
    var detail: String? = nil
    var progress: Double? = nil
    var isWatched = false
    var badge: String? = nil
    var size: CGSize = TVStyle.thumbSize

    var body: some View {
        TVCardLabel(size: size, cornerRadius: TVStyle.cardRadius) {
            Artwork(
                url: episode.thumbnailURL,
                maxPixelSize: ArtworkSize.thumbnail(scale: displayScale),
                tintHex: tintHex,
                episodeNumber: episode.episodeNumber
            )
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .bottom) {
                if let progress, progress > 0 {
                    ZStack(alignment: .bottom) {
                        LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                            .frame(height: 64)
                        ProgressStrip(fraction: progress)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 12)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if isWatched {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.55))
                        .padding(12)
                }
            }
            .overlay(alignment: .topLeading) {
                if let badge {
                    ArtworkBadge(text: badge)
                        .padding(12)
                }
            }
        } caption: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(TVStyle.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(TVStyle.cardSubtitle)
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(1)
                }
                if let detail {
                    Text(detail)
                        .font(TVStyle.cardSubtitle)
                        .foregroundStyle(TVStyle.textTertiary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                }
            }
        }
    }
}

/// A poster that opens its detail screen. Play/Pause starts the next episode straight away, and holding
/// Select opens the quick-detail card.
struct PosterLink: View {
    @Environment(AppState.self) private var appState
    @Environment(\.showQuickDetail) private var showQuickDetail
    let anime: BaseAnime
    var subtitle: String? = nil
    var badge: String? = nil
    var rank: Int? = nil
    var score: String? = nil
    var size: CGSize = TVStyle.posterSize

    /// "Title, caption or badge, score".
    private var accessibilityLabel: String {
        [anime.displayTitle, subtitle ?? badge, score].compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        Button { showQuickDetail.details(anime) } label: {
            if let rank {
                RankedPosterLabel(rank: rank, anime: anime, subtitle: subtitle, badge: badge, score: score)
            } else {
                PosterCardLabel(anime: anime, subtitle: subtitle, badge: badge, score: score, size: size)
            }
        }
        .tvButtonStyle(.borderless)
        .remotePlayPause {
            guard appState.playPauseStartsPlayback else { return }
            Task { await appState.play(anime: anime) }
        }
        #if os(tvOS)
        // tvOS 27's card menu beside the lifted poster. Back closes it, as it does every system menu.
        .remoteMenuPreview(artwork: size, radius: TVStyle.cardRadius)
        .contextMenu { PosterMenu(anime: anime) }
        #else
        // A held Select opens the card and never also the page.
        .remoteLongPress { showQuickDetail(anime) }
        #endif
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Hold for quick actions")
    }
}

// MARK: - Shelves

struct PosterShelf: View {
    let title: String
    let items: [BaseAnime]
    var ranked = false
    var subtitle: (BaseAnime) -> String? = { _ in nil }
    var badge: (BaseAnime) -> String? = { _ in nil }

    var body: some View {
        TVShelf(title, spacing: ranked ? 28 : TVStyle.cardGap) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, anime in
                PosterLink(
                    anime: anime, subtitle: subtitle(anime), badge: badge(anime),
                    rank: ranked && index < 10 ? index + 1 : nil
                )
            }
        }
    }
}

// MARK: - Buttons



// MARK: - Text helpers

/// Small metadata line such as "TV · 2023 · Adventure, Drama".
struct MetadataLine: View {
    let parts: [String]
    var font: Font = .system(size: 25, weight: .medium)
    var color: Color = TVStyle.textSecondary

    var body: some View {
        Text(parts.filter { !$0.isEmpty }.joined(separator: "  ·  "))
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

enum Format {
    static func episodeCount(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return count == 1 ? "1 episode" : "\(count) episodes"
    }

    static func mediaFormat(_ raw: String?) -> String? {
        switch raw {
        case "TV": return "TV"
        case "TV_SHORT": return "TV Short"
        case "MOVIE": return "Movie"
        case "SPECIAL": return "Special"
        case "OVA": return "OVA"
        case "ONA": return "ONA"
        case "MUSIC": return "Music"
        case .some(let other) where !other.isEmpty: return other.capitalized
        default: return nil
        }
    }

    static func airingStatus(_ raw: String?) -> String? {
        switch raw {
        case "RELEASING": return "Airing"
        case "NOT_YET_RELEASED": return "Coming Soon"
        case "CANCELLED": return "Cancelled"
        case "HIATUS": return "On Hiatus"
        default: return nil
        }
    }

    static func score(_ meanScore: Int?) -> String? {
        guard let meanScore, meanScore > 0 else { return nil }
        return "★ \(String(format: "%.1f", Double(meanScore) / 10))"
    }

    /// "TV · 2023 · 28 episodes · ★ 9.1". Years are formatted without a grouping separator.
    static func metadata(for anime: BaseAnime, includeEpisodes: Bool = true) -> [String] {
        var parts: [String] = []
        if let format = mediaFormat(anime.format) { parts.append(format) }
        if let year = anime.seasonYear { parts.append(String(year)) }
        if includeEpisodes, anime.format != "MOVIE", let eps = episodeCount(anime.episodes) { parts.append(eps) }
        if let status = airingStatus(anime.status) { parts.append(status) }
        if let score = score(anime.meanScore) { parts.append(score) }
        return parts
    }

    /// "Today", "Yesterday", "3 days ago" for an episode that has aired.
    static func airedAgo(_ date: Date, now: Date = Date()) -> String {
        let hours = now.timeIntervalSince(date) / 3600
        if hours < 1 { return "Just now" }
        if hours < 20 { return "\(Int(hours.rounded())) hr ago" }
        let days = max(1, Int((hours / 24).rounded()))
        return days == 1 ? "Yesterday" : "\(days) days ago"
    }

    /// "E7 today", "E7 tomorrow", "E7 in 3 days" for a show's next episode; nil when none is scheduled.
    static func nextAiring(_ anime: BaseAnime, now: Date = Date()) -> String? {
        guard let next = anime.nextAiringEpisode, let episode = next.episode, let airingAt = next.airingAt else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(airingAt))
        guard date > now else { return nil }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "E\(episode) today" }
        if calendar.isDateInTomorrow(date) { return "E\(episode) tomorrow" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        return days <= 7 ? "E\(episode) in \(days) days" : "E\(episode) · \(date.formatted(.dateTime.month(.abbreviated).day()))"
    }

    /// "Jan 9" for a show that hasn't started, "Jan 2027" when the day isn't set yet; nil when unknown.
    static func startDate(_ anime: BaseAnime) -> String? {
        guard let start = anime.startDate, let year = start.year, let month = start.month else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: start.day ?? 1)) else { return nil }
        if start.day == nil { return date.formatted(.dateTime.month(.abbreviated).year()) }
        let sameYear = calendar.component(.year, from: Date()) == year
        return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
    }

}

extension Color {
    init?(hex: String?) {
        guard let hex else { return nil }
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard clean.count == 6, let value = UInt64(clean, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }
}

extension String {
    /// AniList descriptions are HTML fragments. Returns readable plain text.
    func strippingHTMLTags() -> String {
        var text = replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities = [
            "&quot;": "\"", "&#39;": "'", "&#039;": "'", "&apos;": "'", "&amp;": "&",
            "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…",
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        // AniList appends "(Source: …)" and notes after the synopsis.
        text = text.replacingOccurrences(of: "(?s)\\s*\\(Source:.*$", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Single-paragraph form for clamped previews.
    func collapsingWhitespace() -> String {
        replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
}

/// Focus notes from shared views, next to the Mac focus engine's own in the unified log:
/// `log show --info --predicate 'subsystem == "org.example.seikai"'`.
enum RemoteFocusTrace {
    private static let log = Logger(subsystem: "org.example.seikai", category: "focus")
    static func note(_ text: String) { log.info("\(text, privacy: .private)") }
}

#if os(tvOS)
/// What holding Select on a poster offers: play it, its list status, and its full description.
private struct PosterMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(\.showQuickDetail) private var showQuickDetail
    let anime: BaseAnime

    var body: some View {
        let status = appState.listStatus(for: anime.id)
        if anime.status != "NOT_YET_RELEASED" {
            Button {
                Task { await appState.play(anime: anime) }
            } label: {
                Label(QuickDetailCard.playTitle(for: anime, in: appState), systemImage: "play.fill")
            }
        }
        Menu {
            ForEach(AppState.statusOrder, id: \.self) { option in
                Button {
                    appState.setListStatus(mediaId: anime.id, status: option)
                } label: {
                    if status == option {
                        Label(AppState.statusTitle(option), systemImage: "checkmark")
                    } else {
                        Text(AppState.statusTitle(option))
                    }
                }
            }
            if status != nil {
                Button(role: .destructive) {
                    appState.setListStatus(mediaId: anime.id, status: nil)
                } label: {
                    Label("Remove from List", systemImage: "trash")
                }
            }
        } label: {
            if let status {
                Label(AppState.statusTitle(status), systemImage: "checkmark.circle")
            } else {
                Label("Add to List", systemImage: "plus")
            }
        }
        if let text = anime.description?.strippingHTMLTags(), !text.isEmpty {
            Button {
                showQuickDetail.about(anime)
            } label: {
                Label("Description", systemImage: "text.alignleft")
            }
        }
    }
}
#endif
