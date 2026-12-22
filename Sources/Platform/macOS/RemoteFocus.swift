import AppKit
import SwiftUI

// The remote-focus vocabulary shared views use (see `Platform/tvOS/TVRemoteFocus.swift` for the tvOS
// side), backed by `RemoteFocusEngine`. Every control registers a `FocusControl` from inside its
// button style, where the button's action (`configuration.trigger`) is reachable; the modifiers
// applied around a control reach it through the environment.

extension EnvironmentValues {
    /// Controls under a higher layer (a cover, a sheet, a menu) are the only ones focus can reach.
    @Entry var remoteLayer = 0
    /// False in a tab that isn't showing.
    @Entry var remoteActive = true
    @Entry var remoteSection: FocusSection? = nil
    @Entry var remoteControlActions = RemoteControlActions()
}

/// What the modifiers around a control ask of it.
struct RemoteControlActions {
    var playPause: (() -> Void)?
    var longPress: (() -> Void)?
    var contextActions: [MenuAction] = []
    var move: ((MoveCommandDirection) -> Bool)?
    var prefersDefaultFocus = false
    var isSectionEntry = false
    /// The page's `remoteFocused` bindings around this control, told when the engine focuses it or moves on.
    var focusObservers: [(Bool) -> Void] = []
}

// MARK: - Controls

struct RemoteControl<Label: View>: View {
    enum Kind {
        case button(() -> Void)
        case focusable
        case textField
    }

    let kind: Kind
    @ViewBuilder let label: () -> Label

    @Environment(\.remoteLayer) private var layer
    @Environment(\.remoteActive) private var isActive
    @Environment(\.remoteSection) private var section
    @Environment(\.remoteControlActions) private var actions
    @Environment(\.isEnabled) private var isEnabled
    @State private var control = FocusControl()
    @FocusState private var hasSystemFocus: Bool
    private var engine: RemoteFocusEngine { .shared }

    var body: some View {
        let _ = update()
        label()
            // The kit's cards and styles read their focus from here on the Mac.
            .environment(\.tvControlIsFocused, engine.focusedID == control.id)
            .environment(\.remoteControlActions, RemoteControlActions())
            // A text field is focusable itself and must be the one that takes focus, or typing goes nowhere.
            .focusable(!isTextField)
            .focusEffectDisabled()
            .focused($hasSystemFocus)
            .background(FocusAnchor(control: control))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { control.frame = $0 }
            .onAppear {
                let focus = $hasSystemFocus
                control.setSystemFocus = { focus.wrappedValue = $0 }
                engine.register(control)
            }
            .onDisappear { engine.unregister(control) }
            .onChange(of: hasSystemFocus) { _, focused in
                RemoteFocusEngine.log.info("system focus \(focused) \(RemoteFocusEngine.describe(control), privacy: .private) engine=\(engine.focusedID == control.id)")
                if focused { engine.adopt(control) }
            }
    }

    private var isTextField: Bool {
        if case .textField = kind { return true }
        return false
    }

    private func update() {
        control.layer = layer
        control.isActive = isActive
        control.isEnabled = isEnabled
        control.section = section
        control.playPause = actions.playPause
        control.longPress = actions.longPress
        control.contextActions = actions.contextActions
        control.move = actions.move
        control.prefersDefaultFocus = actions.prefersDefaultFocus
        control.isSectionEntry = actions.isSectionEntry
        control.focusObservers = actions.focusObservers
        switch kind {
        case .button(let trigger):
            control.activate = trigger
            control.isTextField = false
        case .focusable:
            control.activate = nil
            control.isTextField = false
        case .textField:
            control.activate = nil
            control.isTextField = true
        }
    }
}

/// The control's AppKit view, so the engine can scroll it into sight.
private struct FocusAnchor: NSViewRepresentable {
    let control: FocusControl
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        control.anchor = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { control.anchor = view }
}

/// A section's AppKit view, so the engine can read where the section is right now.
private struct SectionAnchor: NSViewRepresentable {
    let section: FocusSection
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        section.anchor = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { section.anchor = view }
}

extension View {
    /// A focusable view that is not a button: a scrollable synopsis, whose Up and Down scroll it.
    func remoteFocusable() -> some View {
        RemoteControl(kind: .focusable) { self }
    }

    /// A text field the remote can move to, drawn at TV size. Typing goes to it while it has focus.
    func remoteTextField() -> some View {
        RemoteControl(kind: .textField) { TVTextFieldChrome { self } }
    }

    func remoteFocusSection() -> some View { modifier(RemoteSectionModifier()) }

    func remotePlayPause(_ action: @escaping () -> Void) -> some View {
        transformEnvironment(\.remoteControlActions) { $0.playPause = action }
    }

    /// Up, Down, Left or Right on this control; return true to keep focus where it is.
    func remoteMoveCommand(_ action: @escaping (MoveCommandDirection) -> Bool) -> some View {
        transformEnvironment(\.remoteControlActions) { $0.move = action }
    }

    /// The control a newly shown page starts on, as `defaultFocus` does on tvOS.
    func remoteDefaultFocus() -> some View {
        transformEnvironment(\.remoteControlActions) { $0.prefersDefaultFocus = true }
    }

    /// The control focus lands on whenever it enters this control's section, whatever had focus there
    /// before: the selected tab, as Up into tvOS's tab bar always reaches it.
    func remoteFocused(_ binding: FocusState<Bool>.Binding) -> some View {
        focused(binding)
            .transformEnvironment(\.remoteControlActions) { actions in
                actions.focusObservers.append { isFocused in
                    if binding.wrappedValue != isFocused { binding.wrappedValue = isFocused }
                }
            }
    }

    func remoteSectionEntry(_ isEntry: Bool) -> some View {
        transformEnvironment(\.remoteControlActions) { $0.isSectionEntry = isEntry }
    }

    func remoteLongPress(perform action: @escaping () -> Void) -> some View {
        transformEnvironment(\.remoteControlActions) { $0.longPress = action }
    }

    /// tvOS's hold menu lifts only the artwork; the Mac draws its own menu.
    func remoteMenuPreview(artwork size: CGSize, radius: CGFloat) -> some View { self }

    func remoteContextMenu(_ actions: [MenuAction]) -> some View {
        transformEnvironment(\.remoteControlActions) { $0.contextActions = actions }
    }


    /// Back while focus is inside this view.
    func remoteExitCommand(_ action: @escaping () -> Void) -> some View {
        modifier(BackHandlerModifier(kind: .exitCommand) { action(); return true })
    }

    func remoteCover<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(CoverModifier(isPresented: isPresented, dimmed: false, cover: content))
    }

    func remoteCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        modifier(CoverModifier(
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            dimmed: false,
            onDismiss: onDismiss,
            cover: { if let value = item.wrappedValue { content(value) } }
        ))
    }

    /// A yes-or-cancel question, such as signing out, as a remote menu.
    func remoteConfirm(_ title: String, isPresented: Binding<Bool>, message: String, action: MenuAction) -> some View {
        onChange(of: isPresented.wrappedValue) { _, shown in
            guard shown else { return }
            isPresented.wrappedValue = false
            RemoteFocusEngine.shared.menu = .init(title: title, actions: [action, MenuAction(title: "Cancel") {}])
        }
    }

    /// A text field for a web address. A Mac keyboard needs no hints.
    func urlEntry() -> some View { textContentType(.URL).autocorrectionDisabled() }

    /// Full-screen pages such as the Remote Input Tester. The Mac's bar stays: it is part of the page.
    func hidesTabBar() -> some View { self }

    /// Back pops this navigation stack's top page.
    func remotePopHandler(isEnabled: Bool, pop: @escaping () -> Void) -> some View {
        modifier(BackHandlerModifier(kind: .pop) {
            guard isEnabled else { return false }
            pop()
            return true
        })
    }

    func remoteSheet<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(CoverModifier(isPresented: isPresented, dimmed: true, cover: content))
    }

    /// The search field sits at the top of the page, where tvOS puts its own.
    func remoteSearchable(text: Binding<String>, prompt: Text) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            TextField(text: text, prompt: prompt) { Text("Search") }
                .remoteTextField()
                .frame(width: 900)
                .padding(.top, 20)
                .remoteFocusSection()
        }
    }
}

private struct RemoteSectionModifier: ViewModifier {
    @Environment(\.remoteSection) private var parent
    @State private var section = FocusSection()

    func body(content: Content) -> some View {
        let _ = section.parent = parent
        content
            .environment(\.remoteSection, section)
            .background(SectionAnchor(section: section))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { section.frame = $0 }
    }
}

/// tvOS's text field: a large rounded field that turns white with dark text when focused.
private struct TVTextFieldChrome<Field: View>: View {
    @ViewBuilder let field: () -> Field
    @TVControlFocus private var isFocused

    var body: some View {
        field()
            .textFieldStyle(.plain)
            .font(.system(size: 29, weight: .medium))
            .foregroundStyle(isFocused ? Color.black : Color.white)
            // Light while focused, so the placeholder reads grey on the white field.
            .environment(\.colorScheme, isFocused ? .light : .dark)
            .padding(.horizontal, 28)
            .frame(height: 76)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isFocused ? Color.white : Color.white.opacity(0.12))
            )
            .scaleEffect(isFocused ? 1.03 : 1)
            .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: 18, y: 10)
            .animation(TVStyle.focusSpring, value: isFocused)
    }
}

// MARK: - Back

struct BackHandlerModifier: ViewModifier {
    let kind: BackHandler.Kind
    let handle: () -> Bool
    @Environment(\.remoteLayer) private var layer
    @Environment(\.remoteActive) private var isActive
    @State private var handler: BackHandler

    init(kind: BackHandler.Kind, handle: @escaping () -> Bool) {
        self.kind = kind
        self.handle = handle
        _handler = State(initialValue: BackHandler(kind: kind))
    }

    func body(content: Content) -> some View {
        let _ = update()
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if kind == .exitCommand { handler.frame = frame }
            }
            .onAppear { RemoteFocusEngine.shared.register(handler) }
            .onDisappear { RemoteFocusEngine.shared.unregister(handler) }
    }

    private func update() {
        handler.layer = layer
        handler.isActive = isActive
        handler.handle = handle
    }
}

/// tvOS's full-screen cover and sheet, drawn over the window: the window already fills the TV.
private struct CoverModifier<Cover: View>: ViewModifier {
    @Binding var isPresented: Bool
    let dimmed: Bool
    var onDismiss: (() -> Void)? = nil
    @ViewBuilder let cover: () -> Cover
    @Environment(\.remoteLayer) private var layer

    func body(content: Content) -> some View {
        content
            .overlay {
                if isPresented {
                    ZStack {
                        if dimmed {
                            Color.black.opacity(0.6)
                            cover()
                                .background(RoundedRectangle(cornerRadius: 36, style: .continuous).fill(TVStyle.surface))
                        } else {
                            cover()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .environment(\.remoteLayer, layer + 1)
                    .environment(\.remoteSection, nil)
                    .modifier(BackHandlerModifier(kind: .dismiss) { isPresented = false; return true })
                    .environment(\.remoteLayer, layer + 1)
                    .onDisappear { onDismiss?() }
                }
            }
    }
}

// MARK: - Menus and pickers

/// A row of choices the remote moves along, such as the Library's lists or a show's episode ranges.
struct TabsPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        HStack(spacing: 12) {
            ForEach(options, id: \.self) { option in
                Button(label(option)) { selection = option }
                    .tvButtonStyle(TabsPickerStyle(isSelected: option == selection))
            }
        }
        .remoteFocusSection()
        .accessibilityLabel(title)
    }
}

struct TabsPickerStyle: ButtonStyle {
    let isSelected: Bool
    func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration, isSelected: isSelected) }

    struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let isSelected: Bool
        @TVControlFocus private var isFocused

        var body: some View {
            configuration.label
                .font(.system(size: 29, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(isFocused ? Color.black : (isSelected ? Color.white : TVStyle.textSecondary))
                .padding(.horizontal, 30)
                .frame(height: 62)
                .background(Capsule().fill(isFocused ? Color.white : (isSelected ? Color.white.opacity(0.2) : Color.clear)))
                .scaleEffect(isFocused ? 1.06 : 1)
                .animation(TVStyle.focusSpring, value: isFocused)
        }
    }
}

/// One value out of a few, behind a single button: the Library's sort order.
struct ChoiceMenu<Value: Hashable>: View {
    let title: String
    let systemImage: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        Button {
            RemoteFocusEngine.shared.menu = .init(title: title, actions: options.map { option in
                MenuAction(title: label(option), isChecked: option == selection) { selection = option }
            })
        } label: {
            Image(systemName: systemImage)
        }
    }
}

/// A button that opens a menu of choices, such as a show's list status.
struct ActionMenu<Label: View>: View {
    let actions: [MenuAction]
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button {
            RemoteFocusEngine.shared.menu = .init(title: nil, actions: actions)
        } label: {
            label()
        }
    }
}

/// Draws the engine's open menu above everything, as tvOS draws a context menu.
struct RemoteMenuHost: ViewModifier {
    @State private var engine = RemoteFocusEngine.shared

    private struct RowLabel: View {
        let action: MenuAction
        @Environment(\.tvRowIsFocused) private var isFocused

        var body: some View {
            HStack(spacing: 18) {
                if let icon = action.isChecked ? "checkmark" : action.systemImage {
                    Image(systemName: icon).frame(width: 32)
                } else {
                    Color.clear.frame(width: 32, height: 1)
                }
                Text(action.title)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isFocused ? Color.black : (action.isDestructive ? Color(red: 1, green: 0.45, blue: 0.4) : .white))
        }
    }

    func body(content: Content) -> some View {
        content.overlay {
            if let menu = engine.menu {
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 10) {
                        if let title = menu.title {
                            Text(title.uppercased())
                                .font(.system(size: 21, weight: .bold))
                                .tracking(1.8)
                                .foregroundStyle(TVStyle.textTertiary)
                                .padding(.leading, 28)
                        }
                        let rows = ForEach(menu.actions) { action in
                            Button {
                                engine.menu = nil
                                action.action()
                            } label: {
                                RowLabel(action: action)
                            }
                            .tvButtonStyle(TVRowButtonStyle())
                        }
                        ViewThatFits(in: .vertical) {
                            VStack(spacing: 10) { rows }
                            ScrollView {
                                VStack(spacing: 10) { rows }.padding(.vertical, 8)
                            }
                        }
                    }
                    .frame(width: 640)
                    .frame(maxHeight: 860)
                    .padding(30)
                    .background(RoundedRectangle(cornerRadius: 32, style: .continuous).fill(.ultraThinMaterial))
                }
                .environment(\.remoteLayer, 1000)
                .environment(\.remoteSection, nil)
                .modifier(BackHandlerModifier(kind: .dismiss) { engine.menu = nil; return true })
                .environment(\.remoteLayer, 1000)
            }
        }
    }
}
