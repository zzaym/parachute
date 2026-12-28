import AppKit
import Foundation

/// Draws the Gliding Chute mark inside a normalized 0...100 square (origin bottom-left).
func drawParachuteMark(in context: CGContext, size: CGFloat, color: CGColor) {
    context.saveGState()
    let s = size / 100.0
    context.scaleBy(x: s, y: s)
    context.translateBy(x: 50, y: 50)
    context.rotate(by: -0.22)
    context.translateBy(x: -50, y: -50)

    context.setFillColor(color)
    context.setStrokeColor(color)

    let dome = CGMutablePath()
    dome.move(to: CGPoint(x: 10, y: 52))
    dome.addCurve(to: CGPoint(x: 50, y: 88), control1: CGPoint(x: 11, y: 75), control2: CGPoint(x: 28, y: 88))
    dome.addCurve(to: CGPoint(x: 90, y: 52), control1: CGPoint(x: 72, y: 88), control2: CGPoint(x: 89, y: 75))
    dome.addQuadCurve(to: CGPoint(x: 50, y: 61), control: CGPoint(x: 70, y: 62))
    dome.addQuadCurve(to: CGPoint(x: 10, y: 52), control: CGPoint(x: 30, y: 62))
    dome.closeSubpath()
    context.addPath(dome)
    context.fillPath()

    context.setLineWidth(7.0)
    context.setLineCap(.round)
    let leftChord = CGMutablePath()
    leftChord.move(to: CGPoint(x: 22, y: 52))
    leftChord.addQuadCurve(to: CGPoint(x: 45, y: 21), control: CGPoint(x: 31, y: 31))
    context.addPath(leftChord)
    context.strokePath()

    let rightChord = CGMutablePath()
    rightChord.move(to: CGPoint(x: 78, y: 52))
    rightChord.addQuadCurve(to: CGPoint(x: 55, y: 21), control: CGPoint(x: 69, y: 31))
    context.addPath(rightChord)
    context.strokePath()

    let pill = CGPath(roundedRect: CGRect(x: 41, y: 12, width: 18, height: 12), cornerWidth: 6, cornerHeight: 6, transform: nil)
    context.addPath(pill)
    context.fillPath()
    context.restoreGState()
}

func drawIcon(size: Int) throws -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)

    let tile = CGPath(
        roundedRect: CGRect(x: 68, y: 68, width: 888, height: 888),
        cornerWidth: 206, cornerHeight: 206, transform: nil
    )
    let gradient = CGGradient(colorsSpace: colorSpace, colors: [
        CGColor(red: 0.15, green: 0.17, blue: 0.21, alpha: 1),
        CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    context.saveGState()
    context.addPath(tile)
    context.clip()
    context.drawLinearGradient(
        gradient, start: CGPoint(x: 512, y: 956), end: CGPoint(x: 512, y: 68),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    context.restoreGState()

    let markSize: CGFloat = 600
    context.saveGState()
    context.translateBy(x: (1024 - markSize) / 2, y: (1024 - markSize) / 2 + 8)
    drawParachuteMark(in: context, size: markSize, color: CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))
    context.restoreGState()

    guard let image = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return png
}

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: swift make-icon.swift OUTPUT.iconset")
}
let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try drawIcon(size: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try drawIcon(size: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
