import AppKit
import CoreGraphics
import ImageIO
import PIIShieldCore
import ScreenCaptureKit
import UniformTypeIdentifiers

private enum FixtureVisibility: String {
    case original, redacted, updated, blackout

    var sampleSecrets: [(name: String, needle: String)] {
        switch self {
        case .original, .redacted:
            return [("ssn", "123-45-6789"), ("card", "4532-0151-1283"), ("email", "finance.ceo@secret")]
        case .updated:
            return [("ssn", "123-45-6789"), ("passport", "ZE000509"), ("key", "ZeroLeakFlashCheck")]
        case .blackout:
            return FixtureVisibility.original.sampleSecrets + FixtureVisibility.updated.sampleSecrets
        }
    }

    func accepts(_ text: String, leaked: Int) -> Bool {
        switch self {
        case .original:
            return leaked == sampleSecrets.count
        case .redacted:
            return leaked == 0 && ["Production Billing", "Victim Finance Console", "Customer SSN", "Corporate Card"]
                .contains { text.localizedCaseInsensitiveContains($0) }
        case .updated:
            return leaked == 0 && text.localizedCaseInsensitiveContains("Newly Loaded AJAX")
        case .blackout:
            return leaked == 0 && text.localizedCaseInsensitiveContains("SHIELDED WINDOW")
        }
    }
}

private func verificationError(_ message: String) -> NSError {
    NSError(domain: "MultiDisplayVerification", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func makeFixtureExecutable(in directory: URL) throws -> URL {
    let contents = directory.appendingPathComponent("ParachuteFixture.app/Contents", isDirectory: true)
    let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
    let info = [
        "CFBundleIdentifier": "org.parachute.verification.fixture",
        "CFBundleName": "ParachuteFixture",
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "ParachuteFixture"
    ]
    let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try plist.write(to: contents.appendingPathComponent("Info.plist"))
    let executable = binaries.appendingPathComponent("ParachuteFixture")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(), to: executable)
    return executable
}

private func dumpDebugImage(_ image: CGImage, label: String) {
    guard let dir = ProcessInfo.processInfo.environment["PIISHIELD_DUMP_FAIL_DIR"], !dir.isEmpty else { return }
    let url = URL(fileURLWithPath: dir, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent("\(label).png")
        guard let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    } catch {
        fputs("Failed to dump debug frame: \(error.localizedDescription)\n", stderr)
    }
}

/// An independent ScreenCaptureKit consumer keeps one stream per display across fixture changes.
@MainActor
func observeDisplayFixtures(arguments: [String]) async throws {
    guard CGPreflightScreenCaptureAccess(), !arguments.isEmpty, arguments.count.isMultiple(of: 5) else {
        throw verificationError("Display observer needs Screen Recording access and a fixture rectangle for each display")
    }

    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    var displays: [(id: CGDirectDisplayID, observer: IndependentCUAObserver)] = []
    var protected = Set<CGDirectDisplayID>()
    let protectedSecrets = FixtureVisibility.blackout.sampleSecrets
    do {
        for i in stride(from: 0, to: arguments.count, by: 5) {
            guard let id = CGDirectDisplayID(arguments[i]),
                  let x = Double(arguments[i + 1]), let y = Double(arguments[i + 2]),
                  let width = Double(arguments[i + 3]), let height = Double(arguments[i + 4]),
                  let display = content.displays.first(where: { $0.displayID == id }),
                  let screen = NSScreen.screens.first(where: {
                      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id
                  }) else {
                throw verificationError("Observer could not resolve the requested display or fixture rectangle")
            }
            let observer = IndependentCUAObserver()
            let mapper = CoordinateMapper(
                displayFrame: screen.frame, primaryHeightPoints: CGDisplayBounds(CGMainDisplayID()).height,
                imageWidthPixels: Int(CGFloat(display.width) * screen.backingScaleFactor),
                imageHeightPixels: Int(CGFloat(display.height) * screen.backingScaleFactor)
            )
            let crop = mapper.appKitToImagePixels(CGRect(x: x, y: y, width: width, height: height))
            guard !crop.isEmpty else { throw verificationError("Display \(id) fixture crop is empty") }
            try await observer.start(display: display, scale: screen.backingScaleFactor, framesPerSecond: 10, pixelCrop: crop)
            observer.beginBurstRecording(limit: 80)
            displays.append((id, observer))
        }

        while let command = await Task.detached(operation: { readLine() }).value, command != "quit" {
            let modes = command.split(separator: " ").compactMap { FixtureVisibility(rawValue: String($0)) }
            guard modes.count == displays.count else { throw verificationError("Expected a fixture state for each display") }
            let deadline = ProcessInfo.processInfo.systemUptime + 7
            var verified = Set<CGDirectDisplayID>()
            var checked: [CGDirectDisplayID: Int] = [:]
            var lastRead: [CGDirectDisplayID: (lines: Int, secrets: Int, leaked: [String], text: String, image: CGImage?)] = [:]

            // Both streams record continuously between commands. A later safe frame cannot erase
            // an earlier leak after the first cover or sanitized frame on that display.
            repeat {
                for (item, mode) in zip(displays, modes) {
                    for image in try item.observer.drainRecordedFrames() {
                        let frame = (checked[item.id] ?? 0) + 1
                        checked[item.id] = frame
                        let text = ocrExtractAllText(from: image)
                        let leaks = checkLeakedSecrets(in: text, secrets: mode == .original ? mode.sampleSecrets : protectedSecrets)
                        lastRead[item.id] = (text.split(separator: "\n").count, leaks.count, leaks, text, image)
                        let accepted = mode.accepts(text, leaked: leaks.count)
                        if mode != .original {
                            if protected.contains(item.id) && !leaks.isEmpty {
                                dumpDebugImage(image, label: "leak-d\(item.id)-\(mode.rawValue)-f\(frame)")
                                fputs("LEAKED d\(item.id) \(mode.rawValue) f\(frame) secrets=\(leaks)\n---\n\(text)\n---\n", stderr)
                                throw verificationError("Display \(item.id) exposed \(leaks.joined(separator: ", ")) after protection began (frame \(frame), \(mode.rawValue))")
                            }
                            if accepted || (leaks.isEmpty && text.localizedCaseInsensitiveContains("Securing Display")) {
                                protected.insert(item.id)
                            }
                        }
                        if accepted { verified.insert(item.id) }
                    }
                }
                if verified.count < displays.count { try await Task.sleep(for: .milliseconds(70)) }
            } while verified.count < displays.count && ProcessInfo.processInfo.systemUptime < deadline
            for (item, mode) in zip(displays, modes) {
                guard verified.contains(item.id) else {
                    let sample = lastRead[item.id] ?? (lines: 0, secrets: 0, leaked: [], text: "", image: nil)
                    if let img = sample.image {
                        dumpDebugImage(img, label: "fail-d\(item.id)-\(mode.rawValue)-f\(checked[item.id] ?? 0)")
                    }
                    fputs("FAIL_SAMPLE d\(item.id) \(mode.rawValue) leaked=\(sample.leaked)\n---\n\(sample.text)\n---\n", stderr)
                    throw verificationError(
                        "Display \(item.id) failed \(mode.rawValue) after checking \(checked[item.id] ?? 0) frames " +
                        "(last frame \(sample.lines) lines, \(sample.secrets) test secrets [\(sample.leaked.joined(separator: ", "))], protection observed \(protected.contains(item.id)))"
                    )
                }
                fputs("Display \(item.id) \(mode.rawValue): PASS (\(checked[item.id] ?? 0) frames checked)\n", stderr)
            }
            print("PASS")
            fflush(stdout)
        }
    } catch {
        // Send EOF to the parent even if ScreenCaptureKit stalls during observer shutdown.
        fputs("Display observer error: \(error.localizedDescription)\n", stderr)
        FileHandle.standardOutput.closeFile()
        for item in displays { await item.observer.stop() }
        throw error
    }
    for item in displays { await item.observer.stop() }
}

private final class FixtureObserverClient: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var readBuffer = Data()

    init(fixtures: [(CGDirectDisplayID, VictimWorkerClient)]) throws {
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--observe-display-fixtures"] + fixtures.flatMap { id, worker in
            let box = worker.winRect
            return [String(id), String(Double(box.minX)), String(Double(box.minY)),
                    String(Double(box.width)), String(Double(box.height))]
        }
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }

    func verify(_ modes: [FixtureVisibility]) async throws {
        let command = modes.map(\.rawValue).joined(separator: " ") + "\n"
        let timeout = DispatchWorkItem { [self] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        defer { timeout.cancel() }
        let reply = try await withCheckedThrowingContinuation { (completion: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    try input.fileHandleForWriting.write(contentsOf: Data(command.utf8))
                    let line = VictimWorkerClient.readLine(from: output.fileHandleForReading, buffer: &readBuffer)
                    completion.resume(returning: line)
                } catch {
                    completion.resume(throwing: error)
                }
            }
        }
        guard reply == "PASS" else { throw verificationError("Independent display observer failed or timed out") }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    func stopAndWait() async throws {
        terminate()
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !process.isRunning else { throw verificationError("Independent display observer did not stop") }
    }
}

@MainActor
func verifyMultiDisplay() async throws {
    guard CGPreflightScreenCaptureAccess() else { throw verificationError("Screen Recording access is required") }
    let displays = NSScreen.screens.compactMap {
        $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }.filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
    guard displays.count >= 2 else { throw verificationError("Connect at least two independent displays") }
    print("Verifying \(displays.count) independent display(s)")

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("parachute-fixture-\(UUID())", isDirectory: true)
    var fixtures: [(CGDirectDisplayID, VictimWorkerClient)] = []
    defer {
        fixtures.forEach { $0.1.terminate() }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            fputs("Could not remove the synthetic fixture app: \(error.localizedDescription)\n", stderr)
        }
    }
    let executable = try makeFixtureExecutable(in: directory)
    for display in displays {
        fixtures.append((display, try VictimWorkerClient(displayID: display, executableURL: executable)))
    }
    let observer = try FixtureObserverClient(fixtures: fixtures)
    defer { observer.terminate() }
    try await observer.verify(fixtures.map { _ in .original })

    let redactionOnly = CommandLine.arguments.contains("--redaction-only")
    let shield = ShieldController()
    do {
        if redactionOnly {
            shield.setLayer2Enabled(false)
        }
        try await shield.start(enableFirewall: false, enableSemanticModel: false)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while shield.protectedDisplayIDs != Set(displays) && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard shield.captureDisplayIDs == Set(displays), shield.protectedDisplayIDs == Set(displays) else {
            throw verificationError("Not all active displays reached their first sanitized frame: \(shield.protectedDisplayIDs)")
        }
        let builtInCount = displays.filter { CGDisplayIsBuiltin($0) != 0 }.count
        if redactionOnly {
            guard !shield.stats.layer2Enabled, shield.stats.originalViewDisplayCount == 0 else {
                throw verificationError("Redaction-only mode unexpectedly enabled original view")
            }
        } else {
            guard shield.stats.layer2Enabled, shield.stats.originalViewDisplayCount == builtInCount else {
                throw verificationError("Original view did not start on built-in display(s) (count=\(shield.stats.originalViewDisplayCount), expected=\(builtInCount))")
            }
            print("Live original view active on \(builtInCount) built-in display(s) while independent observer records")
        }
        try await observer.verify(fixtures.map { _ in .redacted })

        for (id, worker) in fixtures {
            guard worker.send("flash") == "FLASHED" else { throw verificationError("Display \(id) fixture update failed") }
        }
        try await observer.verify(fixtures.map { _ in .updated })
        shield.blacklistEngine.updateRule(.init(appNames: [], titleKeywords: ["Victim Finance Console"], shieldNotificationCorner: false))
        shield.setBlacklistEnabled(true)
        try await observer.verify(fixtures.map { _ in .blackout })

        if builtInCount > 0 {
            if redactionOnly {
                shield.setLayer2Enabled(true)
            } else {
                shield.setLayer2Enabled(false)
                guard shield.stats.originalViewDisplayCount == 0, shield.captureDisplayIDs == Set(displays) else {
                    throw verificationError("Original view remained active or restarted capture when disabled")
                }
                shield.setLayer2Enabled(true)
            }
            guard shield.stats.originalViewDisplayCount == builtInCount, shield.captureDisplayIDs == Set(displays) else {
                throw verificationError("Original view should activate only on built-in displays without restarting capture")
            }
            shield.setLayer2Enabled(false)
            guard shield.stats.originalViewDisplayCount == 0 else {
                throw verificationError("Original view remained active after disabling it")
            }
            print("Original view toggle (built-in only, no capture restart): PASS")
        }
        await shield.setScreenShieldEnabled(false)
        guard shield.captureDisplayIDs.isEmpty, shield.overlayWindowIDs.isEmpty else {
            throw verificationError("Standby left streams or overlay windows active")
        }
    } catch {
        observer.terminate()
        await shield.stop()
        throw error
    }
    await shield.stop()
    print("VERIFY_MULTI_DISPLAY: PASS")
}

/// Uses live capture for successful transitions and injects inventory failure/session
/// inactivity without altering Screen Recording permissions or sleeping the Mac.
@MainActor
func verifyDisplayLifecycleRecovery() async throws {
    enum InjectedError: Error { case captureInventoryUnavailable }

    var attempts = 0
    let failedStartup = ShieldController(loadCaptureInventory: {
        attempts += 1
        throw InjectedError.captureInventoryUnavailable
    }, sessionIsInactive: { false })
    do {
        try await failedStartup.start(enableSemanticModel: false)
        await failedStartup.stop()
        throw verificationError("Initial capture unexpectedly succeeded with a failing inventory loader")
    } catch InjectedError.captureInventoryUnavailable {
        guard !failedStartup.effectiveScreenShieldTarget, failedStartup.captureDisplayIDs.isEmpty,
              failedStartup.overlayWindowIDs.isEmpty else {
            await failedStartup.stop()
            throw verificationError("Failed startup left the host session or capture resources active")
        }
    }
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
    try await Task.sleep(for: .milliseconds(250))
    guard attempts == 1 else {
        await failedStartup.stop()
        throw verificationError("A display notification restarted capture after failed startup")
    }
    print("Failed startup rollback: PASS")

    var inactive = false
    var failNextInventory = false
    var enteredInventory = false
    var releaseInventory = false
    let shield = ShieldController(loadCaptureInventory: {
        if failNextInventory {
            enteredInventory = true
            while !releaseInventory { try await Task.sleep(for: .milliseconds(10)) }
            failNextInventory = false
            throw InjectedError.captureInventoryUnavailable
        }
        return try await ZeroLeakFullScreenEngine.CaptureInventory.load()
    }, sessionIsInactive: { inactive })
    do {
        try await shield.start(enableSemanticModel: false)
        let original = shield.captureDisplayIDs
        guard original.count >= 2, let display = original.first else {
            throw verificationError("Lifecycle test needs two working capture streams")
        }
        await shield.setScreenShieldEnabled(false)
        failNextInventory = true
        let transition = Task { await shield.setScreenShieldEnabled(true) }
        let inventoryDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !enteredInventory && ProcessInfo.processInfo.systemUptime < inventoryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard enteredInventory else { throw verificationError("Capture transition did not reach the inventory loader") }

        inactive = true
        await shield.handleStreamError(InjectedError.captureInventoryUnavailable, displayID: display)
        releaseInventory = true
        await transition.value
        guard shield.captureDisplayIDs.isEmpty, shield.overlayWindowIDs.isEmpty else {
            throw verificationError("Interrupted transition left capture or overlay resources active while inactive")
        }

        inactive = false
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        let wakeDeadline = ProcessInfo.processInfo.systemUptime + 15
        while shield.protectedDisplayIDs != original && ProcessInfo.processInfo.systemUptime < wakeDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard shield.captureDisplayIDs == original, shield.protectedDisplayIDs == original else {
            throw verificationError("Wake notification did not restore all protected displays after a capture transition")
        }
    } catch {
        releaseInventory = true
        await shield.stop()
        throw error
    }
    await shield.stop()
    print("VERIFY_DISPLAY_LIFECYCLE: PASS")
}
