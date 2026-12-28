import AppKit
import ImageIO
import ParachuteCore
import ScreenCaptureKit

/// Checks original Metal presentation and the same synthetic fixture through an active
/// display stream, a native region screenshot, and a fresh ScreenCaptureKit screenshot.
@MainActor
func verifyOriginalViewScreenshot() async throws {
    let displayID = CGMainDisplayID()
    guard CGPreflightScreenCaptureAccess(),
          ZeroLeakFullScreenEngine.supportsExperimentalOriginalView(onBuiltInDisplay: CGDisplayIsBuiltin(displayID) != 0) else {
        throw verificationError("The original-view screenshot test needs Screen Recording access and a supported built-in main display.")
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("parachute-original-view-\(UUID())")
    defer {
        if FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                fputs("Could not remove synthetic screenshot directory \(directory.path): \(error)\n\(Thread.callStackSymbols.joined(separator: "\n"))\n", stderr)
            }
        }
    }

    let executable = try makeFixtureExecutable(in: directory)
    let worker = try VictimWorkerClient(displayID: displayID, executableURL: executable)
    defer { worker.terminate() }
    let observer = try FixtureObserverClient(fixtures: [(displayID, worker)])
    defer { observer.terminate() }
    try await observer.verify([.original])

    let shield = ShieldController()
    do {
        try await shield.start(enableFirewall: false, enableSemanticModel: false)
        let readyDeadline = ProcessInfo.processInfo.systemUptime + 15
        while !shield.protectedDisplayIDs.contains(displayID) && ProcessInfo.processInfo.systemUptime < readyDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard shield.protectedDisplayIDs.contains(displayID),
              let engine = shield.captureEngine(for: displayID) else {
            throw verificationError("Screen Shield did not publish a redacted frame for the fixture display.")
        }
        try await observer.verify([.redacted])

        let presentation = MetalPresentation()
        guard engine.observeOriginalMetalPresentation({ presentation.record($0) }) else {
            throw verificationError("The production overlay could not initialize its Metal original-view renderer.")
        }
        let changedAt = displayCaptureTime()
        shield.setLayer2Enabled(true)
        guard worker.send("flash") == "FLASHED" else {
            throw verificationError("Could not update the synthetic fixture after enabling Original Text.")
        }
        try await observer.verify([.updated], captureFrom: changedAt)
        guard presentation.didPresent else {
            throw verificationError("Original Text was requested, but the production Metal layer presented no drawables.")
        }

        // Take screenshots from the independent observer, so the renderer process never captures itself.
        try await observer.verifySnapshots()
        try await observer.stopAndWait()
    } catch {
        await shield.stop()
        throw error
    }
    await shield.stop()
    print("VERIFY_ORIGINAL_VIEW_SCREENSHOT: PASS (Metal presentation, active display stream, native screenshot, and ScreenCaptureKit)")
}

private final class MetalPresentation: @unchecked Sendable {
    private let lock = NSLock()
    private var shown = false
    var didPresent: Bool { lock.withLock { shown } }

    func record(_ timestamp: CFTimeInterval) {
        if timestamp > 0 { lock.withLock { shown = true } }
    }
}

@MainActor
func verifyOriginalViewSnapshots(
    _ frame: CGRect, screen: NSScreen, displayID: CGDirectDisplayID
) async throws {
    let clipped = frame.intersection(screen.frame).integral
    guard !clipped.isEmpty else { throw verificationError("The synthetic fixture moved outside the display.") }
    let crop = CGRect(x: clipped.minX - screen.frame.minX, y: screen.frame.maxY - clipped.maxY,
                      width: clipped.width, height: clipped.height)
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("parachute-native-\(UUID()).png")
    defer {
        if FileManager.default.fileExists(atPath: output.path) {
            do {
                try FileManager.default.removeItem(at: output)
            } catch {
                fputs("Could not remove synthetic screenshot \(output.path): \(error)\n\(Thread.callStackSymbols.joined(separator: "\n"))\n", stderr)
            }
        }
    }
    let native = Process()
    native.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    native.arguments = ["-x", "-R\(Int(crop.minX)),\(Int(crop.minY)),\(Int(crop.width)),\(Int(crop.height))", output.path]
    try native.run()
    native.waitUntilExit()
    guard native.terminationStatus == 0,
          let source = CGImageSourceCreateWithURL(output as CFURL, nil),
          let nativeImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw verificationError("Could not read the native screenshot (exit status \(native.terminationStatus)).")
    }

    let inventory = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let display = inventory.displays.first(where: { $0.displayID == displayID }) else {
        throw verificationError("ScreenCaptureKit did not list the synthetic fixture display.")
    }
    let configuration = SCStreamConfiguration()
    configuration.sourceRect = crop
    configuration.width = Int(crop.width * screen.backingScaleFactor)
    configuration.height = Int(crop.height * screen.backingScaleFactor)
    configuration.showsCursor = false
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let kitImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)

    for (label, image) in [("macOS screenshot", nativeImage), ("ScreenCaptureKit screenshot", kitImage)] {
        let text = try recognizeText(in: image).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        let leaks = checkLeakedSecrets(in: text, secrets: DisplayFixture.protectedSecrets)
        let hasPlaceholder = DisplayFixture.hasPlaceholder(in: text)
        guard text.localizedCaseInsensitiveContains(DisplayFixture.updatedHeading), hasPlaceholder, leaks.isEmpty else {
            throw verificationError("\(label) did not show the redacted synthetic fixture (placeholder visible: \(hasPlaceholder), visible values: \(leaks)).")
        }
    }
}
