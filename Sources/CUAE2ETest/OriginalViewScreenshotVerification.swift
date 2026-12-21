import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import ImageIO
import PIIShieldCore
import ScreenCaptureKit

private enum ScreenshotVerificationError: Error {
    case mainDisplayUnavailable
    case cannotMakeVideoFrame(OSStatus)
    case protectedVideoDidNotBecomeReady
    case nativeScreenshotFailed(Int32)
    case unexpectedColor(phase: String, capture: String, rgb: [UInt8])
}

/// Exercises the production original-view overlay above synthetic content. The red control first
/// proves both capture methods can see the upper window. With protected video, both must see green.
@MainActor
func verifyOriginalViewScreenshot() async throws {
    let displayID = CGMainDisplayID()
    guard CGPreflightScreenCaptureAccess(),
          let screen = NSScreen.screens.first(where: {
              $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == displayID
          }),
          let display = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
              .displays.first(where: { $0.displayID == displayID }) else {
        throw ScreenshotVerificationError.mainDisplayUnavailable
    }

    let frame = CGRect(x: (screen.frame.midX - 100).rounded(), y: (screen.frame.midY - 75).rounded(), width: 200, height: 150)
    let bounds = CGRect(origin: .zero, size: frame.size)
    let redacted = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    redacted.level = NSWindow.Level(rawValue: 190)
    redacted.backgroundColor = .green
    redacted.hasShadow = false
    redacted.ignoresMouseEvents = true

    let original = ZeroLeakFullScreenEngine.makeOriginalViewOverlay(
        frame: frame, videoBounds: bounds, scale: screen.backingScaleFactor, supported: true
    )
    guard let video = original.video, let root = original.window.contentView?.layer else {
        throw ScreenshotVerificationError.protectedVideoDidNotBecomeReady
    }
    original.window.level = NSWindow.Level(rawValue: 191)
    redacted.orderFrontRegardless()
    original.window.orderFrontRegardless()
    defer {
        original.window.orderOut(nil)
        redacted.orderOut(nil)
    }

    let captureRect = CGRect(x: frame.minX - screen.frame.minX, y: screen.frame.maxY - frame.maxY,
                             width: frame.width, height: frame.height)
    let config = SCStreamConfiguration()
    config.sourceRect = captureRect
    config.width = Int(frame.width)
    config.height = Int(frame.height)
    config.showsCursor = false
    let filter = SCContentFilter(display: display, excludingWindows: [])

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("parachute-screenshot-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            fputs("Could not remove synthetic screenshot directory \(directory.path): \(error)\n\(Thread.callStackSymbols.joined(separator: "\n"))\n", stderr)
        }
    }

    let captureFile = directory.appendingPathComponent("fixture.png")
    func verifyColor(phase: String, expectedChannel: Int) async throws {
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(250))
        let screenshot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let native = Process()
        native.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        native.arguments = [
            "-x", "-R\(Int(captureRect.minX)),\(Int(captureRect.minY)),\(Int(captureRect.width)),\(Int(captureRect.height))",
            captureFile.path
        ]
        try native.run()
        native.waitUntilExit()
        guard native.terminationStatus == 0,
              let source = CGImageSourceCreateWithURL(captureFile as CFURL, nil),
              let nativeImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ScreenshotVerificationError.nativeScreenshotFailed(native.terminationStatus)
        }
        for (path, image) in [("ScreenCaptureKit", screenshot), ("macOS screenshot", nativeImage)] {
            let rgb = centerColor(in: image)
            guard rgb.count == 3, rgb[expectedChannel] > 192,
                  rgb.enumerated().allSatisfy({ $0.offset == expectedChannel || $0.element < 64 }) else {
                throw ScreenshotVerificationError.unexpectedColor(phase: phase, capture: path, rgb: rgb)
            }
        }
    }

    root.backgroundColor = NSColor.red.cgColor
    try await verifyColor(phase: "visible red control", expectedChannel: 0)
    root.backgroundColor = nil
    ZeroLeakFullScreenEngine.enqueueOriginalFrame(try makeRedVideoFrame(), into: video)
    let deadline = ProcessInfo.processInfo.systemUptime + 4
    while !video.isReadyForDisplay && ProcessInfo.processInfo.systemUptime < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    guard video.isReadyForDisplay else { throw ScreenshotVerificationError.protectedVideoDidNotBecomeReady }
    try await verifyColor(phase: "protected video leaves the underlying green fixture", expectedChannel: 1)
    print("VERIFY_ORIGINAL_VIEW_SCREENSHOT: PASS (macOS screenshot and ScreenCaptureKit)")
}

private func makeRedVideoFrame() throws -> CMSampleBuffer {
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
    let size = 16
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer)
    guard status == kCVReturnSuccess, let pixelBuffer else {
        throw ScreenshotVerificationError.cannotMakeVideoFrame(status)
    }
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    let stride = CVPixelBufferGetBytesPerRow(pixelBuffer) / MemoryLayout<UInt32>.size
    if let pixels = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt32.self) {
        for y in 0..<size {
            for x in 0..<size { pixels[y * stride + x] = UInt32(0xffff0000).littleEndian }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    var format: CMVideoFormatDescription?
    let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer,
                                                                    formatDescriptionOut: &format)
    guard formatStatus == noErr, let format else {
        throw ScreenshotVerificationError.cannotMakeVideoFrame(formatStatus)
    }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer,
                                                                 formatDescription: format, sampleTiming: &timing,
                                                                 sampleBufferOut: &sample)
    guard sampleStatus == noErr, let sample else {
        throw ScreenshotVerificationError.cannotMakeVideoFrame(sampleStatus)
    }
    return sample
}

private func centerColor(in image: CGImage) -> [UInt8] {
    let center = CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)
    guard let pixel = image.cropping(to: center) else { return [] }
    var bytes = [UInt8](repeating: 0, count: 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer in
        guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                      bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return true
    }
    return drawn ? Array(bytes.prefix(3)) : []
}
