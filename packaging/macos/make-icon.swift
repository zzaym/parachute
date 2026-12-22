import AppKit
import Foundation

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
        CGColor(red: 0.08, green: 0.32, blue: 0.36, alpha: 1),
        CGColor(red: 0.06, green: 0.12, blue: 0.21, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    context.saveGState()
    context.addPath(tile)
    context.clip()
    context.drawLinearGradient(
        gradient, start: CGPoint(x: 180, y: 980), end: CGPoint(x: 850, y: 60),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    context.restoreGState()

    let canopy = CGMutablePath()
    canopy.move(to: CGPoint(x: 237, y: 515))
    canopy.addQuadCurve(to: CGPoint(x: 512, y: 773), control: CGPoint(x: 255, y: 755))
    canopy.addQuadCurve(to: CGPoint(x: 787, y: 515), control: CGPoint(x: 769, y: 755))
    canopy.addQuadCurve(to: CGPoint(x: 606, y: 515), control: CGPoint(x: 696, y: 579))
    canopy.addQuadCurve(to: CGPoint(x: 418, y: 515), control: CGPoint(x: 512, y: 579))
    canopy.addQuadCurve(to: CGPoint(x: 237, y: 515), control: CGPoint(x: 328, y: 579))
    canopy.closeSubpath()
    context.setFillColor(CGColor(red: 0.68, green: 1, blue: 0.87, alpha: 1))
    context.addPath(canopy)
    context.fillPath()

    context.setStrokeColor(CGColor(red: 0.68, green: 1, blue: 0.87, alpha: 1))
    context.setLineWidth(30)
    context.setLineCap(.round)
    for (start, end) in [(252, 450), (425, 481), (599, 543), (772, 574)] {
        context.move(to: CGPoint(x: start, y: 514))
        context.addLine(to: CGPoint(x: end, y: 343))
    }
    context.strokePath()

    let payload = CGRect(x: 421, y: 249, width: 182, height: 112)
    context.addPath(CGPath(roundedRect: payload, cornerWidth: 35, cornerHeight: 35, transform: nil))
    context.fillPath()
    context.setFillColor(CGColor(red: 0.10, green: 0.24, blue: 0.29, alpha: 1))
    for x in [472, 512, 552] {
        context.fillEllipse(in: CGRect(x: x - 11, y: 294, width: 22, height: 22))
    }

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
