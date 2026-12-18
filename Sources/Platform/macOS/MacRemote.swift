import AppKit
import GameController

/// Maps keyboard and game controller input to remote commands. Hold Select for the context menu.
@MainActor
final class MacRemote {
    static let shared = MacRemote()

    private var keyMonitor: Any?
    private var selectDown: Date?
    private var selectHoldTask: Task<Void, Never>?
    private var selectFired = false
    private let selectHold: Duration = .milliseconds(600)

    private enum Button { case up, down, left, right, select, back, playPause }

    // keyCodes: arrows, Return, keypad Enter, Escape, Delete, Space, F8 (play).
    private static let keyMap: [UInt16: Button] = [
        126: .up, 125: .down, 123: .left, 124: .right, 36: .select, 76: .select,
        53: .back, 51: .back, 49: .playPause, 100: .playPause,
    ]

    func start() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            nonisolated(unsafe) let e = event
            let taken = MainActor.assumeIsolated { MacRemote.shared.handleKey(e) }
            return taken ? nil : event
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { note in
            nonisolated(unsafe) let controller = note.object as? GCController
            MainActor.assumeIsolated { if let controller { MacRemote.shared.bind(controller) } }
        }
        GCController.controllers().forEach(bind)
        GCController.startWirelessControllerDiscovery {}
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let button = Self.keyMap[event.keyCode] else { return false }
        // While a text field has focus, typing keys belong to it; Up, Down and Escape still move on.
        if RemoteFocusEngine.shared.isEditingText,
           !(button == .up || button == .down || (button == .back && event.keyCode == 53)) {
            return false
        }
        let pressed = event.type == .keyDown
        if pressed, event.isARepeat {
            // Held arrows repeat, as a held remote ring does; the other buttons press once.
            return [.up, .down, .left, .right].contains(button) ? feed(button, pressed: true, isRepeat: true) : true
        }
        return feed(button, pressed: pressed)
    }

    @discardableResult
    private func feed(_ button: Button, pressed: Bool, isRepeat: Bool = false) -> Bool {
        let engine = RemoteFocusEngine.shared
        switch button {
        case .select:
            if pressed {
                guard selectDown == nil else { return true }
                selectDown = Date()
                selectFired = false
                selectHoldTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(for: self.selectHold)
                    guard !Task.isCancelled, self.selectDown != nil else { return }
                    self.selectFired = true
                    engine.handle(.contextMenu)
                }
            } else {
                selectHoldTask?.cancel()
                let wasDown = selectDown != nil
                selectDown = nil
                if wasDown, !selectFired { engine.handle(.select) }
            }
        default:
            guard pressed else { return true }
            let command: MacRemoteCommand = switch button {
            case .up: .up
            case .down: .down
            case .left: .left
            case .right: .right
            case .back: .back
            default: .playPause
            }
            engine.handle(command)
        }
        return true
    }

    private func button(_ input: GCControllerButtonInput?, _ button: Button) {
        input?.pressedChangedHandler = { _, _, pressed in
            MainActor.assumeIsolated { MacRemote.shared.feed(button, pressed: pressed) }
        }
    }

    private func dpad(_ pad: GCControllerDirectionPad?) {
        guard let pad else { return }
        button(pad.up, .up); button(pad.down, .down); button(pad.left, .left); button(pad.right, .right)
    }

    private func bind(_ controller: GCController) {
        if let g = controller.extendedGamepad {         // Xbox, DualSense, 8BitDo
            dpad(g.dpad); dpad(g.leftThumbstick)
            button(g.buttonA, .select); button(g.buttonB, .back)
            button(g.buttonMenu, .playPause)
        } else if let m = controller.microGamepad {      // Siri Remote
            let profile = controller.physicalInputProfile
            if let ring = profile.dpads[GCInputDirectionalCardinalDpad] { dpad(ring) } else {
                m.reportsAbsoluteDpadValues = false
                dpad(m.dpad)
            }
            button(profile.buttons[GCInputDirectionalCenterButton] ?? m.buttonA, .select)
            button(m.buttonMenu, .back)
            button(m.buttonX, .playPause)
        }
    }
}

extension RemoteFocusEngine {
    /// True while a text field holds focus, so the keyboard types into it.
    var isEditingText: Bool { focusedControl?.isTextField == true }
}
