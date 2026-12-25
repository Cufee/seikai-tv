import SwiftUI

// The remote-focus vocabulary shared views use. On tvOS every piece is the system focus engine's own
// modifier; `Platform/macOS/RemoteFocus.swift` gives the same names a directional focus engine.

extension View {
    /// A focusable view that is not a button, such as a scrollable synopsis.
    func remoteFocusable() -> some View { focusable() }

    /// Back while focus is inside this view.
    func remoteExitCommand(_ action: @escaping () -> Void) -> some View { onExitCommand(perform: action) }

    /// The part of a card its hold menu lifts: the artwork alone, `size` at the card's top trailing
    /// corner. Left to the system, the menu enlarged the whole card, its caption too.
    func remoteMenuPreview(artwork size: CGSize, radius: CGFloat) -> some View {
        contentShape(.contextMenuPreview, ArtworkPreviewShape(size: size, radius: radius))
    }

    /// What holding Select on this control offers.
    func remoteContextMenu(_ actions: [MenuAction]) -> some View {
        contextMenu {
            ForEach(actions) { MenuActionButton(action: $0) }
        }
    }

    /// A yes-or-cancel question, such as signing out.
    func remoteConfirm(_ title: String, isPresented: Binding<Bool>, message: String, action: MenuAction) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
            Button(action.title, role: action.isDestructive ? .destructive : nil, action: action.action)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(message)
        }
    }

    func remoteSheet<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented) {
            content().onExitCommand { isPresented.wrappedValue = false }
        }
        .closesModalOnBack(isPresented.wrappedValue) { isPresented.wrappedValue = false }
    }

    /// Back while a modal is up closes the modal, wherever the press lands. Left to the system, a Back
    /// that reached the page under the modal moved focus to the tab bar or out of the app.
    private func closesModalOnBack(_ isPresented: Bool, close: @escaping () -> Void) -> some View {
        onExitCommand(perform: isPresented ? close : nil)
    }

    func remoteFocused(_ binding: FocusState<Bool>.Binding) -> some View { focused(binding) }

    /// The control a newly shown page starts on. tvOS gets this from the page's `defaultFocus`.
    func remoteDefaultFocus() -> some View { self }

    /// A text field for a web address: the URL keyboard, no autocorrection or capitals.
    func urlEntry() -> some View {
        textContentType(.URL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
    }

    /// Full-screen pages such as the Remote Input Tester.
    func hidesTabBar() -> some View { toolbar(.hidden, for: .tabBar) }

    /// During a push the destination doesn't own focus yet. Without a handler on the
    /// stack, a quick Back reaches the system and backgrounds the entire app.
    func remotePopHandler(isEnabled: Bool, pop: @escaping () -> Void) -> some View {
        onExitCommand(perform: isEnabled ? pop : nil)
    }

    func remotePlayPause(_ action: @escaping () -> Void) -> some View { onPlayPauseCommand(perform: action) }



    func remoteCover<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        fullScreenCover(isPresented: isPresented, content: content)
    }

    func remoteCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        fullScreenCover(item: item, onDismiss: onDismiss) { shown in
            content(shown).onExitCommand { item.wrappedValue = nil }
        }
        .closesModalOnBack(item.wrappedValue != nil) { item.wrappedValue = nil }
    }

    func remoteSearchable(text: Binding<String>, prompt: String) -> some View {
        searchable(text: text, prompt: Text(prompt))
    }

    /// A page of its own over this one.
    func remotePage<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        navigationDestination(isPresented: isPresented, destination: content)
    }
}

/// A field for a number that can be left empty.
struct NumberField: View {
    let title: String
    @Binding var text: String

    var body: some View { TextField(title, text: $text, prompt: Text("Any")).keyboardType(.numberPad) }
}

/// A row of choices the remote moves along, such as the Library's lists or a show's episode ranges.
struct TabsPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { option in
                Text(label(option)).tag(option)
            }
        }
        .pickerStyle(.tabs)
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
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { option in
                    Text(label(option)).tag(option)
                }
            }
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
        Menu {
            ForEach(actions) { MenuActionButton(action: $0) }
        } label: {
            label()
        }
    }
}

private struct MenuActionButton: View {
    let action: MenuAction

    var body: some View {
        Button(role: action.isDestructive ? .destructive : nil, action: action.action) {
            if action.isChecked {
                Label(action.title, systemImage: "checkmark")
            } else if let image = action.systemImage {
                Label(action.title, systemImage: image)
            } else {
                Text(action.title)
            }
        }
    }
}

struct ArtworkPreviewShape: Shape {
    let size: CGSize
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(roundedRect: CGRect(x: rect.maxX - size.width, y: rect.minY, width: size.width, height: size.height),
             cornerRadius: radius, style: .continuous)
    }
}
