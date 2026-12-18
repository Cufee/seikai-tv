import GameController
import SwiftUI
import UIKit

// The player's host (`PlayerHostView`, `PlayerHostViewController`) lives in TVPlayerKit.

// MARK: - Remote Input Tester capture

/// Records every press, media command, and touch-surface value for Settings › Remote Input Tester.
/// Back is recorded and then handled normally, so the tester can always be left.
struct RemoteCaptureView: UIViewControllerRepresentable {
    let onEvent: (RecordedRemoteEvent) -> Void

    func makeUIViewController(context: Context) -> RemoteCaptureViewController {
        let vc = RemoteCaptureViewController()
        vc.onEvent = onEvent
        return vc
    }

    func updateUIViewController(_ vc: RemoteCaptureViewController, context: Context) {
        vc.onEvent = onEvent
    }
}

@MainActor
final class RemoteCaptureViewController: UIViewController {
    var onEvent: ((RecordedRemoteEvent) -> Void)?
    private var pressStart: [UIPress.PressType: TimeInterval] = [:]
    private var gcObserver: NSObjectProtocol?
    private var lastDpadReport = Date.distantPast

    override func loadView() {
        view = FocusCatcherView()
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] { [view] }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        attachGamepads()
        gcObserver = NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.attachGamepads() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        for controller in GCController.controllers() {
            controller.microGamepad?.dpad.valueChangedHandler = nil
        }
        if let gcObserver { NotificationCenter.default.removeObserver(gcObserver) }
        gcObserver = nil
    }

    private func attachGamepads() {
        for controller in GCController.controllers() {
            guard let pad = controller.microGamepad else { continue }
            pad.reportsAbsoluteDpadValues = true
            pad.dpad.valueChangedHandler = { [weak self] _, x, y in
                Task { @MainActor [weak self] in self?.reportDpad(x: x, y: y) }
            }
        }
    }

    private func reportDpad(x: Float, y: Float) {
        // The touch surface reports continuously; sample it so the log stays readable.
        guard hypotf(x, y) > 0.05, Date().timeIntervalSince(lastDpadReport) > 0.25 else { return }
        lastDpadReport = Date()
        onEvent?(RecordedRemoteEvent(
            timestamp: Date(), channel: "Touch Surface", name: "Touch",
            detail: String(format: "x %.2f  y %.2f", x, y)
        ))
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            pressStart[press.type] = press.timestamp
            let key = press.key?.charactersIgnoringModifiers
            onEvent?(RecordedRemoteEvent(
                timestamp: Date(), channel: key == nil ? "Button" : "Keyboard",
                name: key.map { "Key “\($0)”" } ?? PlayerHostViewController.describe(press.type),
                detail: "Pressed"
            ))
        }
        // Everything except Back stays here so the focus engine can't leave the tester.
        let passthrough = presses.filter { $0.type == .menu }
        if !passthrough.isEmpty { super.pressesBegan(passthrough, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            let held = pressStart.removeValue(forKey: press.type).map { Int((press.timestamp - $0) * 1000) } ?? 0
            let key = press.key?.charactersIgnoringModifiers
            onEvent?(RecordedRemoteEvent(
                timestamp: Date(), channel: key == nil ? "Button" : "Keyboard",
                name: key.map { "Key “\($0)”" } ?? PlayerHostViewController.describe(press.type),
                detail: held >= 500 ? "Held \(held) ms" : "Released after \(held) ms"
            ))
        }
        let passthrough = presses.filter { $0.type == .menu }
        if !passthrough.isEmpty { super.pressesEnded(passthrough, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { pressStart.removeValue(forKey: press.type) }
        super.pressesCancelled(presses, with: event)
    }
}
