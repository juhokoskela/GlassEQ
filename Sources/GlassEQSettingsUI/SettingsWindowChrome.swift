import AppKit
import GlassEQSettingsIPC
import SwiftUI

extension Notification.Name {
    static let glassEQBringSettingsToFront = Notification.Name("com.glasseq.bringSettingsToFront")
}

@MainActor
public enum SettingsWindowFocus {
    private static var pendingSection: SettingsSection?

    public static func request(section: SettingsSection? = nil) {
        if let section {
            pendingSection = section
        }
        NotificationCenter.default.post(
            name: .glassEQBringSettingsToFront,
            object: section
        )
    }

    static func consumePendingSection() -> SettingsSection? {
        defer {
            pendingSection = nil
        }
        return pendingSection
    }
}

// Fronts the settings window when it opens and whenever another part of the app asks for it.
// Also takes initial keyboard focus so no text field starts out editing.
struct SettingsWindowFocusBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> FirstResponderSinkView {
        let view = FirstResponderSinkView()
        NotificationCenter.default.addObserver(
            view, selector: #selector(FirstResponderSinkView.bringToFront),
            name: .glassEQBringSettingsToFront, object: nil
        )
        return view
    }

    func updateNSView(_ view: FirstResponderSinkView, context: Context) {}

    final class FirstResponderSinkView: NSView {
        private var didInitialFront = false

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.initialFirstResponder = self
            guard !didInitialFront else { return }
            didInitialFront = true
            // Order the window front after the scene has finished setting it up.
            DispatchQueue.main.async { [weak self] in self?.bringToFront() }
        }

        @objc func bringToFront() {
            guard let window else { return }
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            window.makeFirstResponder(self)
        }
    }
}
