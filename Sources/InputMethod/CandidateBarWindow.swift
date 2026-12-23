import AppKit
import VibeVoicePinyin

@MainActor
final class CandidateBarWindow {
    static let shared = CandidateBarWindow()
    private let panel = InputPanel(radius: 9)
    private var select: ((Int) -> Void)?
    private var page: ((Int) -> Void)?

    func hide() {
        panel.orderOut(nil)
        select = nil
        page = nil
    }

    func show(
        candidates: [RimeCandidate], highlight: Int, anchor: NSRect,
        hasPreviousPage: Bool, hasNextPage: Bool,
        onSelect: @escaping (Int) -> Void, onPage: @escaping (Int) -> Void
    ) {
        ModeSwitchHUD.shared.hide()
        select = onSelect
        page = onPage
        panel.items.subviews.forEach { $0.removeFromSuperview() }

        let entries = candidates.prefix(9).enumerated().map { index, candidate in
            let button = CandidateButton(candidate: candidate, index: index, highlighted: index == highlight)
            button.target = self
            button.action = #selector(choose(_:))
            return button
        }
        let arrows = [hasPreviousPage ? -1 : nil, hasNextPage ? 1 : nil].compactMap { $0 }
        let maxWidth = InputPanel.visibleFrame(at: anchor).width
        var budget = maxWidth - 8 - CGFloat(arrows.count) * 22 - CGFloat(entries.count - 1) * 2
        // Share the available width between long phrases only after short
        // candidates have claimed their natural width. Keep 1…9 on screen.
        var limit = budget
        for (index, width) in entries.map(\.naturalWidth).sorted().enumerated() {
            limit = floor(budget / CGFloat(entries.count - index))
            if width >= limit { break }
            budget -= width
        }
        var x: CGFloat = 4
        for entry in entries {
            entry.frame = NSRect(x: x, y: 4, width: min(entry.naturalWidth, limit), height: 28)
            panel.items.addSubview(entry)
            x += entry.frame.width + 2
        }
        x -= 2
        for delta in arrows {
            let tip = delta < 0 ? "上一页（↑）" : "下一页（↓）"
            let arrow = NSButton(title: "", target: self, action: #selector(turnPage(_:)))
            arrow.frame = NSRect(x: x, y: 4, width: 22, height: 28)
            arrow.isBordered = false
            arrow.image = NSImage(systemSymbolName: delta < 0 ? "chevron.up" : "chevron.down",
                                  accessibilityDescription: tip)
            arrow.contentTintColor = .secondaryLabelColor
            arrow.toolTip = tip
            arrow.tag = delta
            panel.items.addSubview(arrow)
            x += 22
        }
        panel.present(size: NSSize(width: x + 4, height: 36), anchor: anchor)
    }

    @objc private func choose(_ button: NSButton) { select?(button.tag) }
    @objc private func turnPage(_ button: NSButton) { page?(button.tag) }
}

private final class CandidateButton: NSButton {
    private let selected: Bool
    private let bodyFont = NSFont.systemFont(ofSize: 16)
    var naturalWidth: CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: bodyFont]).width) + 32
    }

    init(candidate: RimeCandidate, index: Int, highlighted: Bool) {
        selected = highlighted
        super.init(frame: .zero)
        isBordered = false
        tag = index
        title = candidate.text
        setAccessibilityLabel("\(index + 1) \(candidate.text)")
        // Keep provenance discoverable without adding a badge to every row.
        switch candidate.source {
        case PersonalVocabulary.candidateSource:
            toolTip = candidate.text + " · 常用词"
        case WritingContext.source:
            toolTip = candidate.text + " · 上下文联想"
        case AssociationPredictor.candidateSource:
            toolTip = candidate.text + " · 联想词"
        case ReasoningCandidate.source:
            toolTip = candidate.text + (candidate.comment == "fuzzy" ? " · 模糊音" : " · 智能组句")
        case PinyinTypoCorrector.typoFixSource:
            toolTip = candidate.text + " · 拼音纠错"
        default:
            toolTip = candidate.text
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let active = selected || isHighlighted
        if active {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        let number = "\(tag + 1)" as NSString
        let numberStyle: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: active ? NSColor.white : NSColor.secondaryLabelColor
        ]
        number.draw(at: NSPoint(x: 8, y: floor((bounds.height - number.size(withAttributes: numberStyle).height) / 2)),
                    withAttributes: numberStyle)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let height = ceil((title as NSString).size(withAttributes: [.font: bodyFont]).height)
        (title as NSString).draw(in: NSRect(x: 22, y: floor((bounds.height - height) / 2),
                                            width: max(0, bounds.width - 28), height: height),
                                 withAttributes: [.font: bodyFont, .paragraphStyle: style,
                                                  .foregroundColor: active ? NSColor.white : NSColor.labelColor])
    }
}
