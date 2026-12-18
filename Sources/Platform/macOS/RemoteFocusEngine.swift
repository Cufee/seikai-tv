import AppKit
import Observation
import os
import SwiftUI

/// A keyboard or game controller action.
enum MacRemoteCommand: String, Sendable {
    case up, down, left, right, select, back, playPause, contextMenu

    var direction: FocusDirection? {
        switch self {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        default: nil
        }
    }

    var moveDirection: MoveCommandDirection? {
        switch self {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        default: nil
        }
    }
}

/// One focusable control on screen. Views keep their box current on every render; the engine reads it.
@MainActor
final class FocusControl {
    let id = UUID()
    var frame: CGRect = .null
    var layer = 0
    var isActive = true
    var isEnabled = true
    var section: FocusSection?
    var isTextField = false
    var activate: (() -> Void)?
    var longPress: (() -> Void)?
    var contextActions: [MenuAction] = []
    var playPause: (() -> Void)?
    var move: ((MoveCommandDirection) -> Bool)?
    var prefersDefaultFocus = false
    var isSectionEntry = false
    var focusObservers: [(Bool) -> Void] = []
    var setSystemFocus: (Bool) -> Void = { _ in }
    weak var anchor: NSView?

    /// Sections this control sits in, innermost first.
    var sections: [FocusSection] {
        var chain: [FocusSection] = []
        var next = section
        while let s = next { chain.append(s); next = s.parent }
        return chain
    }
}

/// A focus section (`remoteFocusSection`): moves stay inside it while they can, and entering it
/// returns to the control last focused there.
@MainActor
final class FocusSection {
    let id = UUID()
    var frame: CGRect = .null
    weak var anchor: NSView?
    weak var parent: FocusSection?
    weak var lastFocused: FocusControl?
}

/// Something that takes Back: a cover's dismissal, a page pop, `remoteExitCommand`.
@MainActor
final class BackHandler {
    enum Kind: Int { case exitCommand, pop, dismiss, tabBar }
    let id = UUID()
    var kind: Kind
    var frame: CGRect = .infinite
    var layer = 0
    var isActive = true
    var handle: () -> Bool = { false }
    init(kind: Kind) { self.kind = kind }
}

/// The Mac's focus engine. tvOS moves focus by direction across the whole screen; SwiftUI on the Mac
/// moves arrow focus only inside one group (and in a Catalyst build not at all), so this engine owns
/// focus: it draws it (`ControlFocus`), moves it spatially with sections and layers as tvOS does,
/// presses the focused control on Select, and runs the Back chain. It mirrors focus into SwiftUI's
/// own focus so text fields take typing and views' `focused()` bindings keep working.
@MainActor
@Observable
final class RemoteFocusEngine {
    static let shared = RemoteFocusEngine()
    /// `log show --info --predicate 'subsystem == "org.example.seikai" AND category == "focus"'`
    static let log = Logger(subsystem: "org.example.seikai", category: "focus")

    private(set) var focusedID: UUID?
    /// The menu `ActionMenu`, `ChoiceMenu` or a held Select opened, drawn by `RemoteMenuHost`.
    var menu: PresentedMenu?

    struct PresentedMenu: Identifiable {
        let id = UUID()
        let title: String?
        let actions: [MenuAction]
    }

    @ObservationIgnored private var controls: [UUID: FocusControl] = [:]
    @ObservationIgnored private var backHandlers: [UUID: BackHandler] = [:]
    /// Offered every command first, newest first; the player host is one. Returns true when it took it.
    @ObservationIgnored private var interceptors: [(id: UUID, layer: Int, handle: (MacRemoteCommand) -> Bool)] = []
    @ObservationIgnored private weak var focused: FocusControl?
    @ObservationIgnored private var lastFrame: CGRect = .null
    @ObservationIgnored private var validateScheduled = false
    /// Controls that had focus, newest last. When Back takes the focused control away (it popped its
    /// page or closed a cover), focus returns to the newest one still on screen: the card that opened
    /// the page, as on tvOS, not that page's default.
    @ObservationIgnored private var history: [Weak] = []
    @ObservationIgnored private var returningFromBack = false
    private struct Weak { weak var control: FocusControl? }
    /// Every command, for Settings › Remote Input Tester and the trace.
    @ObservationIgnored var onCommand: ((MacRemoteCommand) -> Void)?

    private init() {}

    // MARK: Registration

    func register(_ control: FocusControl) {
        controls[control.id] = control
        scheduleValidate()
    }

    func unregister(_ control: FocusControl) {
        controls[control.id] = nil
        // The control a search for the next row started from left the screen: put the page back.
        if probe?.control === control { endProbe(restoring: true) }
        if focused === control { lastFrame = control.frame; focused = nil }
        scheduleValidate()
    }

    func register(_ handler: BackHandler) { backHandlers[handler.id] = handler }
    func unregister(_ handler: BackHandler) { backHandlers[handler.id] = nil }

    func pushInterceptor(_ id: UUID, layer: Int, _ handle: @escaping (MacRemoteCommand) -> Bool) {
        interceptors.removeAll { $0.id == id }
        interceptors.append((id, layer, handle))
    }

    func removeInterceptor(_ id: UUID) { interceptors.removeAll { $0.id == id } }

    /// SwiftUI moved its focus (a view set its `@FocusState`, `defaultFocus`, or a click): follow it.
    func adopt(_ control: FocusControl) {
        guard control !== focused, isCandidate(control), control.layer >= topLayer else { return }
        Self.log.info("adopt \(Self.describe(control), privacy: .private) from \(Self.describe(self.focused), privacy: .private)")
        focus(control, mirror: false)
    }

    func isFocused(_ control: FocusControl) -> Bool { focusedID == control.id }

    var focusedControl: FocusControl? { focused }

    // MARK: Commands

    /// False until the first remote press. Focus the engine places on its own at launch (the bar's first
    /// tab, before any page has laid out) must not act like a viewer's move.
    private(set) var hasUserInput = false

    func handle(_ command: MacRemoteCommand) {
        hasUserInput = true
        if let search = probe, command.direction != search.direction { endProbe(restoring: true) }
        Self.log.info("command \(command.rawValue, privacy: .private) at \(Self.describe(self.focused), privacy: .private)")
        onCommand?(command)
        let top = topLayer
        if menu == nil, let i = interceptors.lastIndex(where: { $0.layer >= top }), interceptors[i].handle(command) { return }
        if focused == nil || !isCandidate(focused!) { validate() }
        let current = focused

        switch command {
        case .up, .down, .left, .right:
            if let move = current?.move, let d = command.moveDirection, move(d) { return }
            if let current, current.activate == nil, !current.isTextField, command == .up || command == .down,
               let scroll = current.anchor?.enclosingScrollView {
                // A focusable that isn't a control (a long synopsis): Up and Down read through it.
                let clip = scroll.contentView
                var origin = clip.bounds.origin
                let doc = scroll.documentView?.frame ?? clip.bounds
                let step: CGFloat = command == .down ? 220 : -220
                let flipped = clip.isFlipped ? step : -step
                origin.y = min(max(origin.y + flipped, doc.minY), max(doc.minY, doc.maxY - clip.bounds.height))
                if origin != clip.bounds.origin {
                    clip.scroll(to: origin)
                    scroll.reflectScrolledClipView(clip)
                    return
                }
            }
            move(command.direction!)
        case .select:
            current?.activate?()
        case .contextMenu:
            if let longPress = current?.longPress {
                longPress()
            } else if let actions = current?.contextActions, !actions.isEmpty {
                menu = PresentedMenu(title: nil, actions: actions)
            } else {
                current?.activate?()
            }
        case .playPause:
            current?.playPause?()
        case .back:
            back()
        }
    }

    private func back() {
        let top = topLayer
        let point = focused.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        let handlers = backHandlers.values
            .filter { $0.isActive && $0.layer == top }
            .filter { $0.kind != .exitCommand || (point.map($0.frame.contains) ?? false) }
            .sorted { ($0.kind.rawValue, $0.frame.width * $0.frame.height) < ($1.kind.rawValue, $1.frame.width * $1.frame.height) }
        for handler in handlers where handler.handle() {
            returningFromBack = true
            return
        }
    }

    // MARK: Moving

    private var candidates: [FocusControl] {
        let live = controls.values.filter(isCandidate)
        guard let top = live.map(\.layer).max() else { return [] }
        return live.filter { $0.layer == top }
    }

    var topLayer: Int { controls.values.filter(isCandidate).map(\.layer).max() ?? 0 }

    private func isCandidate(_ c: FocusControl) -> Bool {
        guard c.isActive, c.isEnabled, !c.frame.isNull, c.frame.width > 1, c.frame.height > 1 else { return false }
        // A page under a pushed one stays mounted on the Mac; its controls are hidden, not gone.
        if let anchor = c.anchor, anchor.window == nil || anchor.isHiddenOrHasHiddenAncestor { return false }
        return true
    }

    /// A search for a target that isn't built yet. One at a time: a held or repeated arrow joins it, and
    /// any other press ends it.
    private final class Probe {
        let direction: FocusDirection
        weak var control: FocusControl?
        let scroll: NSScrollView
        /// Where the scroll was before the search, for putting it back when nothing turns up.
        let origin: CGPoint
        var ticks = 0
        var idleTicks = 0
        init(_ direction: FocusDirection, _ control: FocusControl, _ scroll: NSScrollView, _ origin: CGPoint) {
            self.direction = direction; self.control = control; self.scroll = scroll; self.origin = origin
        }
    }
    @ObservationIgnored private var probe: Probe?

    private func move(_ direction: FocusDirection) {
        if probe?.direction == direction { return }
        guard let current = focused, !moveWithin(direction) else { return }
        // Nothing that way yet: lazy stacks build rows only as they scroll into view, so the next row
        // may not exist. Scroll toward the move, half a screen at a time, until a target is laid out;
        // with nothing there (the real end), put the scroll back where it was. Only up and down: a row
        // keeps its next card on screen (see `reveal`), and probing at a row's end shook the row.
        guard direction == .up || direction == .down,
              let anchor = current.anchor, let (scroll, before) = Self.scroll(toward: direction, from: anchor) else {
            Self.log.info("no move \(String(describing: direction), privacy: .private), nothing to scroll")
            return
        }
        Self.log.info("scrolled toward \(String(describing: direction), privacy: .private) to find a target")
        let search = Probe(direction, current, scroll, before)
        probe = search
        continueProbe(search)
    }

    private func continueProbe(_ search: Probe) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [self] in
            MainActor.assumeIsolated {
                guard probe === search else { return }
                // The control the search started from went away (its lazy row unloaded): nothing to move
                // from, so put the page back.
                // Focus went elsewhere: keep the page where that put it. Lost altogether: put it back.
                guard let origin = search.control, focused === origin else {
                    endProbe(restoring: focused == nil)
                    return
                }
                // Only what scrolled into view: the scrolled rows can pass behind a bar outside the scroll
                // (Discover's categories), which then looked like the next thing down.
                if moveWithin(search.direction, inside: search.scroll.documentView) { return }
                search.ticks += 1
                if Self.step(search.scroll, toward: search.direction) {
                    search.idleTicks = 0
                } else {
                    search.idleTicks += 1
                }
                // At the end of the content, a few more looks for rows still laying out, then give up.
                if search.idleTicks >= 3 || search.ticks >= 20 {
                    endProbe(restoring: true)
                    // Nothing more in the page that way: now a move may leave it, as Up from Discover's
                    // first row to its category bar (the page never scrolls quite to its top there).
                    moveWithin(search.direction, leavingScroll: true)
                } else {
                    continueProbe(search)
                }
            }
        }
    }

    /// Ends the search; `restoring` puts the scroll back where it started.
    private func endProbe(restoring: Bool) {
        guard let search = probe else { return }
        probe = nil
        if restoring { Self.setOrigin(search.origin, of: search.scroll) }
    }

    /// Scrolls the innermost scroll view around `view` that can move in `direction` by half a screen.
    /// Returns it and its origin before, or nil when none can.
    private static func scroll(toward direction: FocusDirection, from view: NSView) -> (NSScrollView, CGPoint)? {
        var next = view.enclosingScrollView
        while let scroll = next {
            let before = scroll.contentView.bounds.origin
            if step(scroll, toward: direction) { return (scroll, before) }
            next = scroll.enclosingScrollView
        }
        return nil
    }

    /// The outermost scroll view around `view` that scrolls along that axis.
    private static func outermostScroll(around view: NSView, vertical: Bool) -> NSScrollView? {
        var found: NSScrollView?
        var next = view.enclosingScrollView
        while let scroll = next {
            let doc = scroll.documentView?.frame ?? .zero
            let visible = scroll.contentView.bounds
            if vertical ? doc.height > visible.height + 1 : doc.width > visible.width + 1 { found = scroll }
            next = scroll.enclosingScrollView
        }
        return found
    }

    /// Whether `scroll` can move toward `direction` (it isn't at that end).
    private static func canStep(_ scroll: NSScrollView, toward direction: FocusDirection) -> Bool {
        let clip = scroll.contentView
        let visible = clip.bounds
        let doc = scroll.documentView?.frame ?? visible
        switch direction {
        case .up, .down:
            let forward = (direction == .down) == clip.isFlipped
            return forward ? visible.origin.y < doc.maxY - visible.height - 0.5 : visible.origin.y > doc.minY + 0.5
        case .left:
            return visible.origin.x > doc.minX + 0.5
        case .right:
            return visible.origin.x < doc.maxX - visible.width - 0.5
        @unknown default:
            return false
        }
    }

    /// Scrolls `scroll` half a screen toward `direction`. False when it is already at that end.
    private static func step(_ scroll: NSScrollView, toward direction: FocusDirection) -> Bool {
        let clip = scroll.contentView
        let visible = clip.bounds
        let doc = scroll.documentView?.frame ?? visible
        var origin = visible.origin
        switch direction {
        case .up, .down:
            // Down means larger y in a flipped clip view, smaller y otherwise.
            let forward = (direction == .down) == clip.isFlipped
            origin.y += (forward ? 1 : -1) * visible.height / 2
            origin.y = min(max(origin.y, doc.minY), max(doc.minY, doc.maxY - visible.height))
        case .left, .right:
            origin.x += (direction == .right ? 1 : -1) * visible.width / 2
            origin.x = min(max(origin.x, doc.minX), max(doc.minX, doc.maxX - visible.width))
        @unknown default:
            return false
        }
        guard abs(origin.x - visible.origin.x) > 0.5 || abs(origin.y - visible.origin.y) > 0.5 else { return false }
        setOrigin(origin, of: scroll)
        return true
    }

    static func describe(_ c: FocusControl?) -> String {
        guard let c else { return "nil" }
        // The frame as is: it is .null (infinite origin) until the control has laid out.
        return "\(c.id.uuidString.prefix(4)) \(String(describing: c.frame)) L\(c.layer)"
    }

    private static func setOrigin(_ origin: CGPoint, of scroll: NSScrollView) {
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Moves focus to the best control in `direction` among those on screen. False when there is none.
    @discardableResult
    private func moveWithin(_ direction: FocusDirection, inside container: NSView? = nil, leavingScroll: Bool = false) -> Bool {
        refreshFrames()
        let all = candidates
        guard let current = focused, all.contains(where: { $0 === current }) else {
            guard let first = defaultControl(in: all) else { return false }
            focus(first)
            return true
        }
        var others = all.filter { $0 !== current }
        if let container {
            others = others.filter { $0.anchor.map { $0.isDescendant(of: container) } ?? false }
        }
        // Up and Down leave the page (for the tab bar) only once its scroll is at that end: rows of a lazy
        // stack that scrolled away aren't built, so the bar would otherwise be the nearest thing above.
        if !leavingScroll, direction == .up || direction == .down, let anchor = current.anchor,
           let page = Self.outermostScroll(around: anchor, vertical: true), Self.canStep(page, toward: direction),
           let content = page.documentView {
            others = others.filter { $0.anchor.map { $0.isDescendant(of: content) } ?? true }
        }
        let origin = current.frame
        // Innermost section outward: first a move inside the section, then into a neighbouring group.
        var levels: [FocusSection?] = current.sections
        levels.append(nil)
        var searched: AnyObject = current
        for level in levels {
            let scope = others.filter { level == nil || $0.sections.contains { $0 === level } }
            // Groups at this level: each child section of `level` is one target, each loose control another.
            var groups: [(frame: CGRect, members: [FocusControl], section: FocusSection?)] = []
            var bySection: [ObjectIdentifier: Int] = [:]
            for control in scope {
                if let child = Self.child(of: level, in: control) {
                    if child === searched { continue }
                    if let i = bySection[ObjectIdentifier(child)] {
                        groups[i].members.append(control)
                    } else {
                        bySection[ObjectIdentifier(child)] = groups.count
                        groups.append((child.frame.isNull ? control.frame : child.frame, [control], child))
                    }
                } else {
                    groups.append((control.frame, [control], nil))
                }
            }
            if let i = FocusGeometry.best(from: origin, direction, among: groups.map(\.frame)) {
                let group = groups[i]
                if let section = group.section {
                    if let entry = group.members.first(where: \.isSectionEntry) {
                        focus(entry)
                    } else if let last = section.lastFocused, group.members.contains(where: { $0 === last }) {
                        focus(last)
                    } else if let j = FocusGeometry.entry(from: origin, direction, among: group.members.map(\.frame)) {
                        focus(group.members[j])
                    }
                } else {
                    focus(group.members[0])
                }
                return true
            }
            if let level { searched = level }
        }
        return false
    }

    /// The section directly under `level` that `control` sits in, or nil when it sits in `level` itself.
    private static func child(of level: FocusSection?, in control: FocusControl) -> FocusSection? {
        let chain = control.sections
        if let level {
            guard let i = chain.firstIndex(where: { $0 === level }), i > 0 else { return nil }
            return chain[i - 1]
        }
        return chain.last
    }

    /// Re-reads every control's frame from its AppKit view. The frames SwiftUI reports arrive a layout
    /// pass after a scroll, so during a search for an unbuilt row the cached ones disagree with each other
    /// (a row that scrolled up still looked below the origin, and Down skipped it).
    private func refreshFrames() {
        for control in controls.values {
            if let rect = Self.liveFrame(control.anchor) { control.frame = rect }
            for section in control.sections {
                if let rect = Self.liveFrame(section.anchor) { section.frame = rect }
            }
        }
    }

    /// `view`'s frame in the window, top-left origin, as SwiftUI's global frames are.
    private static func liveFrame(_ view: NSView?) -> CGRect? {
        guard let view, let root = view.window?.contentView, !view.isHiddenOrHasHiddenAncestor else { return nil }
        var rect = view.convert(view.bounds, to: root)
        if !root.isFlipped { rect.origin.y = root.bounds.height - rect.maxY }
        return rect
    }

    private func defaultControl(in all: [FocusControl]) -> FocusControl? {
        if let preferred = all.first(where: \.prefersDefaultFocus) { return preferred }
        if !lastFrame.isNull, let i = FocusGeometry.entry(from: lastFrame, .down, among: all.map(\.frame)) {
            return all[i]
        }
        return all.min { ($0.frame.minY.rounded(), $0.frame.minX) < ($1.frame.minY.rounded(), $1.frame.minX) }
    }

    func focus(_ control: FocusControl, mirror: Bool = true) {
        let previous = focused
        Self.log.info("focus \(Self.describe(control), privacy: .private) from \(Self.describe(previous), privacy: .private) mirror=\(mirror)")
        if let previous, previous !== control {
            history.removeAll { $0.control == nil || $0.control === previous }
            history.append(Weak(control: previous))
            if history.count > 32 { history.removeFirst() }
        }
        returningFromBack = false
        probe = nil
        focused = control
        focusedID = control.id
        lastFrame = control.frame
        for section in control.sections { section.lastFocused = control }
        // The page's bindings: the new control first, so a binding the two share goes straight from one
        // value to the other. Through nil, pages took the move as focus arriving from elsewhere and sent
        // it back (Discover's category bar returned to the shown category on every Right).
        if previous !== control {
            control.focusObservers.forEach { $0(true) }
            previous?.focusObservers.forEach { $0(false) }
        }
        if mirror {
            // Only the new control is told: SwiftUI takes focus from the old one itself. Telling the old one
            // too made its `false` land after the new `true` when both share a `@FocusState` (the cards of
            // one row), leaving the row's binding at nil, so the spotlight stopped following focus.
            control.setSystemFocus(true)
        }
        if let anchor = control.anchor { Self.reveal(anchor) }
        if control.isTextField {
            // SwiftUI's focus binding doesn't reach a text field wrapped in a control on the Mac, so the
            // field's own AppKit view takes keyboard focus directly, once it has laid out.
            DispatchQueue.main.async { MainActor.assumeIsolated { Self.beginEditing(control) } }
        } else if previous?.isTextField == true, let window = previous?.anchor?.window {
            window.makeFirstResponder(window.contentView)
        }
    }

    /// Makes the text field under `control` the first responder, so typing goes into it.
    private static func beginEditing(_ control: FocusControl) {
        guard let anchor = control.anchor, let window = anchor.window, let root = window.contentView else { return }
        let centre = anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable,
               field.convert(field.bounds, to: nil).insetBy(dx: -40, dy: -20).contains(centre) {
                return field
            }
            for sub in view.subviews { if let f = find(sub) { return f } }
            return nil
        }
        if let field = find(root), window.firstResponder !== field.currentEditor() {
            window.makeFirstResponder(field)
        }
    }

    /// Focus the control last focused in `section`, or its first one.
    func focus(section: FocusSection) -> Bool {
        let members = candidates.filter { $0.sections.contains { $0 === section } }
        guard !members.isEmpty, !members.contains(where: { $0 === focused }) else { return false }
        if let entry = members.first(where: \.isSectionEntry) {
            focus(entry)
        } else if let last = section.lastFocused, members.contains(where: { $0 === last }) {
            focus(last)
        } else if let first = defaultControl(in: members) {
            focus(first)
        }
        return true
    }

    /// After views come and go: when the focused control left or a cover opened above it, focus the
    /// control SwiftUI focused there, or the one nearest where focus was.
    private func scheduleValidate() {
        guard !validateScheduled else { return }
        validateScheduled = true
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                validateScheduled = false
                validate()
            }
        }
    }

    private func validate() {
        let all = candidates
        if let f = focused, all.contains(where: { $0 === f }) { return }
        if returningFromBack, focused == nil || !isCandidate(focused!),
           let back = history.last(where: { entry in entry.control.map { c in all.contains { $0 === c } } ?? false })?.control {
            focus(back)
            return
        }
        guard let next = defaultControl(in: all) else {
            if focused != nil, !isCandidate(focused!) { focused = nil; focusedID = nil }
            return
        }
        focus(next)
    }

    /// Scrolls every enclosing scroll view so the focused control and room for its lift are visible.
    private static func reveal(_ view: NSView) {
        var rect = view.bounds.insetBy(dx: -70, dy: -90)
        var current: NSView = view
        while let scroll = current.enclosingScrollView {
            let clip = scroll.contentView
            let r = clip.convert(rect, from: current)
            let visible = clip.bounds
            var origin = visible.origin
            if r.width >= visible.width || r.minX < visible.minX { origin.x = r.minX } else if r.maxX > visible.maxX { origin.x = r.maxX - visible.width }
            if r.height >= visible.height || r.minY < visible.minY { origin.y = r.minY } else if r.maxY > visible.maxY { origin.y = r.maxY - visible.height }
            if let doc = scroll.documentView?.frame {
                origin.x = min(max(origin.x, doc.minX), max(doc.minX, doc.maxX - visible.width))
                origin.y = min(max(origin.y, doc.minY), max(doc.minY, doc.maxY - visible.height))
            }
            if origin != visible.origin {
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            }
            rect = scroll.convert(r, from: clip).intersection(scroll.bounds)
            if rect.isNull { break }
            current = scroll
        }
    }
}
