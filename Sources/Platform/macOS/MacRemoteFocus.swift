import SwiftUI
import TVPlayerKit

// The remote-focus vocabulary shared views use, on TV Kit's focus engine and presentations.
// `Platform/tvOS/TVRemoteFocus.swift` gives the same names the system's own modifiers.

extension View {
    func remoteFocusable() -> some View { tvFocusable() }
    func remoteExitCommand(_ action: @escaping () -> Void) -> some View { tvExitCommand(action) }
    func remotePlayPause(_ action: @escaping () -> Void) -> some View { tvPlayPauseCommand(action) }
    func remoteFocused(_ binding: FocusState<Bool>.Binding) -> some View { tvFocused(binding) }
    func remoteDefaultFocus() -> some View { tvDefaultFocus() }

    /// The kit's cards tell the menu which part of them is the artwork.
    func remoteMenuPreview(artwork size: CGSize, radius: CGFloat) -> some View { tvMenuShowsArtworkOnly() }

    func remoteContextMenu(_ actions: @autoclosure @escaping () -> [MenuAction]) -> some View {
        tvContextMenu { actions().map(\.kit) }
    }

    func remoteConfirm(_ title: String, isPresented: Binding<Bool>, message: String, action: MenuAction) -> some View {
        tvConfirm(title, isPresented: isPresented, message: message, actions: [action.kit])
    }

    func remoteSheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        tvSheet(isPresented: isPresented, content: content)
    }

    func remoteCover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        tvCover(isPresented: isPresented, content: content)
    }

    func remoteCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        tvCover(isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }), onDismiss: onDismiss) {
            if let value = item.wrappedValue { content(value) }
        }
    }

    func remoteSearchable(text: Binding<String>, prompt: String) -> some View { tvSearchable(text: text, prompt: prompt) }
    func remotePage<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        // A page pushed inside a tab starts where the tab's own page does.
        tvCover(isPresented: isPresented) { content().safeAreaPadding(.top, 97) }
    }

    /// The kit's stack pops its own pages.
    func remotePopHandler(isEnabled: Bool, pop: @escaping () -> Void) -> some View { self }
    func hidesTabBar() -> some View { tvHidesTabBar() }
}

private extension MenuAction {
    var kit: TVMenuAction {
        TVMenuAction(title: title, systemImage: systemImage, isChecked: isChecked, isDestructive: isDestructive, action: action)
    }
}

/// What holding Select on a poster offers, as `PosterMenu` does on tvOS.
@MainActor
func posterMenu(for anime: BaseAnime, in appState: AppState, about: @escaping (BaseAnime) -> Void) -> [TVMenuAction] {
    let status = appState.listStatus(for: anime.id)
    var actions: [TVMenuAction] = []
    if anime.status != "NOT_YET_RELEASED" {
        actions.append(TVMenuAction(title: appState.playTitle(for: anime), systemImage: "play.fill") {
            Task { await appState.play(anime: anime) }
        })
    }
    var statuses = AppState.statusOrder.map { option in
        TVMenuAction(title: AppState.statusTitle(option), isChecked: status == option) {
            appState.setListStatus(mediaId: anime.id, status: option)
        }
    }
    if status != nil {
        statuses.append(TVMenuAction(title: "Remove from List", systemImage: "trash", isDestructive: true) {
            appState.setListStatus(mediaId: anime.id, status: nil)
        })
    }
    actions.append(TVMenuAction(title: status.map(AppState.statusTitle) ?? "Add to List",
                                systemImage: status == nil ? "plus" : "checkmark.circle", children: statuses))
    if let text = anime.description?.strippingHTMLTags(), !text.isEmpty {
        actions.append(TVMenuAction(title: "Description", systemImage: "text.alignleft") { about(anime) })
    }
    return actions
}

struct NumberField: View {
    let title: String
    @Binding var text: String

    var body: some View { TVTextField(title, text: $text) }
}

/// One value out of a few, behind a single button: the Library's sort order.
struct ChoiceMenu<Value: Hashable>: View {
    let title: String
    let systemImage: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        TVMenu(options.map { option in
            TVMenuAction(title: label(option), isChecked: option == selection, isOption: true) { selection = option }
        }) { Image(systemName: systemImage) }
    }
}

/// A button that opens a menu of choices, such as a show's list status.
struct ActionMenu<Label: View>: View {
    let actions: [MenuAction]
    @ViewBuilder let label: () -> Label

    var body: some View { TVMenu(actions.map(\.kit), label: label) }
}

/// tvOS's row of tabs in one glass capsule, such as the Library's lists or a show's episode ranges. Moving
/// along it selects. Tabs are equally wide.
struct TabsPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        HStack(spacing: 31) {
            ForEach(options, id: \.self) { option in
                Button { selection = option } label: {
                    ZStack {
                        // As wide as the longest.
                        ForEach(options, id: \.self) { Text(label($0)).hidden() }
                        Text(label(option))
                    }
                }
                .tvButtonStyle(TabsPickerStyle(isSelected: option == selection) {
                    if TVFocusEngine.shared.hasUserInput { selection = option }
                })
                .tvSectionEntry(option == selection)
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 80)
        .tvGlass(in: Capsule())
        .tvFocusSection()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

private struct TabsPickerStyle: ButtonStyle {
    let isSelected: Bool
    let onFocus: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        Tab(label: configuration.label, isSelected: isSelected, onFocus: onFocus)
    }

    private struct Tab<Label: View>: View {
        let label: Label
        let isSelected: Bool
        let onFocus: () -> Void
        @TVControlFocus private var isFocused

        var body: some View {
            label
                .font(.tv(.body, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .foregroundStyle(isFocused ? .black : .white)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(height: 62)
                .background {
                    Capsule().fill(.white.opacity(isFocused ? 1 : isSelected ? 0.2 : 0))
                        .padding(.horizontal, isFocused ? -6 : 0)
                        .padding(.vertical, isFocused ? -4 : 0)
                }
                .animation(TVStyle.focusSpring, value: isFocused)
                .animation(TVStyle.focusSpring, value: isSelected)
                .onChange(of: isFocused) { _, focused in if focused, !isSelected { onFocus() } }
        }
    }
}
