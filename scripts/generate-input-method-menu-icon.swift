#!/usr/bin/env swift
import AppKit

// Legacy IMK sources use the displayed plate, not SCIM's internal 16 pt
// square. A single PDF keeps the counters sharp at both 1x and 2x.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
    ?? root.appendingPathComponent("Resources/InputMethod/LinghanTemplate.pdf").path)
var box = CGRect(x: 0, y: 0, width: 22, height: 16)
guard let pdf = CGContext(output as CFURL, mediaBox: &box, nil) else {
    fatalError("Could not write Linghan input source icon")
}

pdf.beginPDFPage(nil)
pdf.addPath(CGPath(roundedRect: box, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))

// Carve a compact 灵 into the keycap. Three horizontal strokes are spaced
// on the pixel grid so the character remains legible in the menu bar.
pdf.translateBy(x: 0, y: box.height)
pdf.scaleBy(x: 1, y: -1)
let mark = CGMutablePath()
mark.move(to: CGPoint(x: 6.5, y: 2.5))
for (x, y) in [(15.5, 2.5), (15.5, 7.5), (6.5, 7.5), (6.5, 6.5),
               (14, 6.5), (14, 5.5), (7, 5.5), (7, 4.5), (14, 4.5),
               (14, 3.5), (6.5, 3.5)] {
    mark.addLine(to: CGPoint(x: x, y: y))
}
mark.closeSubpath()
mark.move(to: CGPoint(x: 10.25, y: 8))
mark.addLine(to: CGPoint(x: 11.75, y: 8))
mark.addQuadCurve(to: CGPoint(x: 16.5, y: 12.5), control: CGPoint(x: 12, y: 11.25))
mark.addLine(to: CGPoint(x: 16, y: 13.7))
mark.addQuadCurve(to: CGPoint(x: 11, y: 10.7), control: CGPoint(x: 12.5, y: 13))
mark.addQuadCurve(to: CGPoint(x: 6, y: 13.7), control: CGPoint(x: 9.5, y: 13))
mark.addLine(to: CGPoint(x: 5.5, y: 12.5))
mark.addQuadCurve(to: CGPoint(x: 10.25, y: 8), control: CGPoint(x: 10, y: 11.25))
mark.closeSubpath()
for sign: CGFloat in [-1, 1] {
    mark.move(to: CGPoint(x: 11 + sign * 4, y: 8))
    mark.addLine(to: CGPoint(x: 11 + sign * 2.25, y: 10))
    mark.addLine(to: CGPoint(x: 11 + sign * 3.3, y: 10.75))
    mark.addLine(to: CGPoint(x: 11 + sign * 5, y: 8.75))
    mark.closeSubpath()
}
pdf.addPath(mark)
pdf.setFillColor(gray: 0, alpha: 1)
pdf.drawPath(using: .eoFill)
pdf.endPDFPage()
pdf.closePDF()

guard let image = NSImage(contentsOf: output), image.size == box.size,
      image.representations.first is NSPDFImageRep else {
    fatalError("Expected a 22 × 16 pt vector input source template")
}
