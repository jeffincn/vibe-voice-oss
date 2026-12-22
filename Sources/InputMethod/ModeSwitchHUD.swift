import AppKit

/// A single neutral, stationary indicator. Changing modes twice quickly
/// replaces the label and postpones dismissal instead of queuing animations.
@MainActor
final class ModeSwitchHUD {
    static let shared = ModeSwitchHUD()
    private let panel = InputPanel(radius: 8)
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?

    private init() {
        panel.ignoresMouseEvents = true
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        panel.items.addSubview(label)
    }

    func play(toEnglish: Bool, anchor: NSRect) {
        hide()
        label.stringValue = toEnglish ? "英" : "中"
        let height = ceil(label.fittingSize.height)
        label.frame = NSRect(x: 0, y: floor((28 - height) / 2), width: 36, height: height)
        panel.present(size: NSSize(width: 36, height: 28), anchor: anchor)
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        panel.orderOut(nil)
    }
}
