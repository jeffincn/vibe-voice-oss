import AppKit
import QuartzCore
import VibeVoicePinyin

enum CandidateBarMode: Equatable {
    case composing
    case association
}

@MainActor
final class CandidateBarWindow {
    static let shared = CandidateBarWindow()
    private let panel = InputPanel(radius: 9)
    private let leadingBadge = CandidateLeadingBadgeView()
    private let leadingDivider = CandidateDividerView()
    private var select: ((Int) -> Void)?
    private var page: ((Int) -> Void)?
    private var lastAnchor: NSRect = .zero
    private var lastContentSize: NSSize = .zero

    private init() {
        leadingBadge.target = self
        leadingBadge.action = #selector(openHelp)
    }

    func hide() {
        leadingBadge.pauseAnimation()
        panel.orderOut(nil)
        select = nil
        page = nil
        lastAnchor = .zero
        lastContentSize = .zero
    }

    /// Smoothly follow the host editor's caret after `insertText` reflows the
    /// line (e.g. Chromium/Electron chat boxes) without rebuilding buttons.
    func reposition(anchor: NSRect) {
        guard panel.isVisible, lastContentSize.width > 0 else { return }
        if abs(anchor.minX - lastAnchor.minX) < 1 && abs(anchor.minY - lastAnchor.minY) < 1 {
            return
        }
        lastAnchor = anchor
        panel.present(size: lastContentSize, anchor: anchor)
    }

    func show(
        candidates: [RimeCandidate], highlight: Int, anchor: NSRect,
        hasPreviousPage: Bool, hasNextPage: Bool,
        mode: CandidateBarMode = .composing,
        onSelect: @escaping (Int) -> Void, onPage: @escaping (Int) -> Void
    ) {
        ModeSwitchHUD.shared.hide()
        select = onSelect
        page = onPage

        // Only the candidates change between keystrokes. Keep the mark in place.
        if leadingBadge.superview !== panel.items {
            leadingBadge.frame = NSRect(x: 4, y: 4, width: 24, height: 28)
            panel.items.addSubview(leadingBadge)
        }
        if leadingDivider.superview !== panel.items {
            leadingDivider.frame = NSRect(x: 30, y: 11, width: 1, height: 14)
            panel.items.addSubview(leadingDivider)
        }
        for view in panel.items.subviews where view !== leadingBadge && view !== leadingDivider {
            view.removeFromSuperview()
        }

        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        leadingBadge.setMode(mode, animated: animated)

        let entries = candidates.prefix(9).enumerated().map { index, candidate in
            let button = CandidateButton(candidate: candidate, index: index, highlighted: index == highlight)
            button.target = self
            button.action = #selector(choose(_:))
            return button
        }
        let arrows = [hasPreviousPage ? -1 : nil, hasNextPage ? 1 : nil].compactMap { $0 }
        let leadingOffset: CGFloat = 34
        let maxWidth = InputPanel.visibleFrame(at: anchor).width
        var budget = maxWidth - leadingOffset - 4 - CGFloat(arrows.count) * 22 - CGFloat(max(0, entries.count - 1)) * 2
        // Share the available width between long phrases only after short
        // candidates have claimed their natural width. Keep 1…9 on screen.
        var limit = budget
        for (index, width) in entries.map(\.naturalWidth).sorted().enumerated() {
            limit = floor(budget / CGFloat(entries.count - index))
            if width >= limit { break }
            budget -= width
        }
        var x: CGFloat = leadingOffset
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
        let size = NSSize(width: x + 4, height: 36)
        lastAnchor = anchor
        lastContentSize = size
        panel.present(size: size, anchor: anchor)
    }

    @objc private func choose(_ button: NSButton) { select?(button.tag) }
    @objc private func turnPage(_ button: NSButton) { page?(button.tag) }
    @objc private func openHelp() { InputMethodHelpPanel.shared.show() }
}

/// A small, unboxed version of the 墨青印. Only the ink moves; the button
/// and the first candidate keep the same hit targets throughout composition.
private final class CandidateLeadingBadgeView: NSButton {
    private let seal = CAShapeLayer()
    private let brush = CAShapeLayer()
    private let left = CAShapeLayer()
    private let right = CAShapeLayer()
    private var mode: CandidateBarMode?
    private var visible = false
    private var dismissedAt: CFTimeInterval = -.infinity

    // Use a 16 pt, top-down drawing grid for the artwork. Convert once
    // to the unflipped button coordinates when setting each path.
    override var isFlipped: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
        for part in [seal, brush, left, right] {
            layer?.addSublayer(part)
        }
        setShape(seal) { p in
            p.move(to: CGPoint(x: 1.5, y: 0.5))
            p.addLine(to: CGPoint(x: 13, y: 0.5))
            p.addQuadCurve(to: CGPoint(x: 14.5, y: 2), control: CGPoint(x: 14.5, y: 0.5))
            for (x, y) in [(14.5, 7.5), (1.5, 7.5), (1.5, 6), (12.5, 6),
                           (12.5, 4.5), (3, 4.5), (3, 3.25), (12.5, 3.25),
                           (12.5, 2), (1.5, 2)] {
                p.addLine(to: CGPoint(x: x, y: y))
            }
        }
        setShape(brush) { p in
            p.move(to: CGPoint(x: 7, y: 8.5))
            p.addLine(to: CGPoint(x: 9, y: 8.5))
            p.addCurve(to: CGPoint(x: 16, y: 14), control1: CGPoint(x: 9.6, y: 11.6),
                       control2: CGPoint(x: 12.4, y: 13))
            p.addQuadCurve(to: CGPoint(x: 12.5, y: 15), control: CGPoint(x: 14.8, y: 16))
            p.addQuadCurve(to: CGPoint(x: 8, y: 11.5), control: CGPoint(x: 9.5, y: 13.8))
            p.addQuadCurve(to: CGPoint(x: 0, y: 15.5), control: CGPoint(x: 5.5, y: 15))
            p.addCurve(to: CGPoint(x: 7, y: 8.5), control1: CGPoint(x: 0, y: 14),
                       control2: CGPoint(x: 6.4, y: 13.8))
        }
        setShape(left) { p in
            p.move(to: CGPoint(x: 1, y: 8.5))
            p.addQuadCurve(to: CGPoint(x: 5, y: 10.5), control: CGPoint(x: 3.5, y: 8.6))
            p.addLine(to: CGPoint(x: 3.6, y: 12))
            p.addQuadCurve(to: CGPoint(x: 1, y: 8.5), control: CGPoint(x: 1.6, y: 10.7))
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setShape(_ part: CAShapeLayer, draw: (CGMutablePath) -> Void) {
        let path = CGMutablePath()
        draw(path)
        path.closeSubpath()
        var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 4, ty: 22)
        guard let outline = path.copy(using: &transform) else { return }
        let box = outline.boundingBoxOfPath
        part.bounds = box
        part.position = CGPoint(x: box.midX, y: box.midY)
        part.path = outline
    }

    func setMode(_ newMode: CandidateBarMode, animated: Bool) {
        let entering = !visible && CACurrentMediaTime() - dismissedAt > 0.45
        let changed = mode != newMode
        guard !visible || changed else {
            if !animated { stopMotion() }
            return
        }
        visible = true
        mode = newMode
        let suggesting = newMode == .association
        let label = suggesting ? "灵翰 · 连续联想" : "灵翰 · 拼音输入"
        toolTip = label + (suggesting ? "（按空格上屏 · 点击查看快捷键）" : "（点击查看快捷键）")
        setAccessibilityLabel(label + "，查看快捷键")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setShape(right) { p in
            if suggesting {
                p.move(to: CGPoint(x: 13.5, y: 7.8))
                for (x, y) in [(16.1, 10.25), (13.5, 12.7), (10.9, 10.25), (13.5, 7.8)] {
                    p.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: 13.5, y: 10.25))
                }
            } else {
                p.move(to: CGPoint(x: 15, y: 8.5))
                p.addQuadCurve(to: CGPoint(x: 11, y: 10.5), control: CGPoint(x: 12.5, y: 8.6))
                p.addLine(to: CGPoint(x: 12.4, y: 12))
                p.addQuadCurve(to: CGPoint(x: 15, y: 8.5), control: CGPoint(x: 14.4, y: 10.7))
            }
        }
        applyColors()
        CATransaction.commit()
        guard animated else { stopMotion(); return }
        if entering {
            // Stagger the four strokes over 480 ms. Candidates remain interactive throughout.
            reveal(seal, from: CATransform3DMakeTranslation(0, 1.5, 0), delay: 0, duration: 0.26)
            reveal(brush, from: CATransform3DMakeScale(0.42, 0.8, 1), delay: 0.07, duration: 0.33)
            reveal(left, from: CATransform3DMakeScale(0.45, 0.45, 1), delay: 0.14, duration: 0.26)
            reveal(right, from: CATransform3DMakeScale(0.35, 0.35, 1), delay: 0.19, duration: 0.29)
        } else if changed && suggesting {
            reveal(right, from: CATransform3DMakeScale(0.35, 0.35, 1), delay: 0, duration: 0.17)
        } else {
            right.removeAnimation(forKey: "ink")
        }
    }

    private func reveal(_ part: CALayer, from initial: CATransform3D,
                        delay: CFTimeInterval, duration: CFTimeInterval) {
        let motion = CABasicAnimation(keyPath: "transform")
        motion.fromValue = NSValue(caTransform3D: initial)
        motion.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.25
        fade.toValue = 1
        let group = CAAnimationGroup()
        motion.duration = duration
        fade.duration = duration
        group.animations = [motion, fade]
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        group.duration = duration
        group.beginTime = part.convertTime(CACurrentMediaTime(), from: nil) + delay
        group.fillMode = .backwards
        part.add(group, forKey: "ink")
    }

    func pauseAnimation() {
        if visible { dismissedAt = CACurrentMediaTime() }
        visible = false
        stopMotion()
    }

    private func stopMotion() {
        for part in [seal, brush, left, right] { part.removeAnimation(forKey: "ink") }
    }

    @objc private func accessibilityChanged() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { stopMotion() }
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let ink = dark ? NSColor(srgbRed: 0.81, green: 0.92, blue: 0.90, alpha: 1)
                           : NSColor(srgbRed: 0.07, green: 0.30, blue: 0.34, alpha: 1)
            let jade = dark ? NSColor(srgbRed: 0.43, green: 0.87, blue: 0.75, alpha: 1)
                            : NSColor(srgbRed: 0.02, green: 0.49, blue: 0.44, alpha: 1)
            let body = contrast ? NSColor.labelColor : (mode == .association ? jade : ink)
            seal.fillColor = body.cgColor
            brush.fillColor = body.cgColor
            left.fillColor = (contrast ? body : jade).cgColor
            right.fillColor = left.fillColor
        }
        CATransaction.commit()
    }
}

private final class CandidateDividerView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: 1 / (window?.backingScaleFactor ?? 1), height: bounds.height).fill()
    }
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
