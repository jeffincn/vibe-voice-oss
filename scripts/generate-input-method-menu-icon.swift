#!/usr/bin/env swift
import AppKit
import Foundation

/// Places the canonical toolbar SVG on a macOS-style rounded input-source tile.
/// The calligraphic paths and proportions stay untouched; only the surrounding
/// canvas, neutral background, and inset are added to match Apple's 32×22 pt
/// input-source icons.
let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
let sourceURL = root.appendingPathComponent("Resources/InputMethod/LingHanToolbar.svg")
let outputURL = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
    ?? root.appendingPathComponent("Resources/InputMethod/VibeTypeMenu.png").path)

guard let source = NSImage(contentsOf: sourceURL) else {
    fputs("error: missing toolbar SVG at \(sourceURL.path)\n", stderr)
    exit(1)
}

let pointSize = NSSize(width: 32, height: 22)

func writeVariant(scale: Int, to url: URL) throws {
    let pixelWidth = Int(pointSize.width) * scale
    let pixelHeight = Int(pointSize.height) * scale
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelWidth,
        pixelsHigh: pixelHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "LingHanIcon", code: 1)
    }
    bitmap.size = pointSize

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.clear.setFill()
    NSRect(origin: .zero, size: pointSize).fill()

    // Neutral light gray remains legible on both light and dark menu surfaces,
    // matching the background treatment used by ABC and Apple's Pinyin icon.
    NSColor(deviceWhite: 0.94, alpha: 1).setFill()
    NSBezierPath(
        roundedRect: NSRect(origin: .zero, size: pointSize),
        xRadius: 6,
        yRadius: 6
    ).fill()

    let markSize: CGFloat = 16
    source.draw(
        in: NSRect(
            x: (pointSize.width - markSize) / 2,
            y: (pointSize.height - markSize) / 2,
            width: markSize,
            height: markSize
        ),
        from: .zero,
        operation: .sourceOver,
        fraction: 1,
        respectFlipped: true,
        hints: [.interpolation: NSImageInterpolation.high]
    )
    NSGraphicsContext.restoreGraphicsState()

    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "LingHanIcon", code: 2)
    }
    try png.write(to: url)
}

// The base file carries the 32×22 pt logical size; @2x provides Retina detail.
let retinaURL = outputURL.deletingLastPathComponent().appendingPathComponent(
    "\(outputURL.deletingPathExtension().lastPathComponent)@2x.png"
)
try writeVariant(scale: 1, to: outputURL)
try writeVariant(scale: 2, to: retinaURL)
print(outputURL.path)
