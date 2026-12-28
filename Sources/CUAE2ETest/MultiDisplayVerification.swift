import AppKit
import CoreGraphics
import ImageIO
import ParachuteCore
import ScreenCaptureKit
import UniformTypeIdentifiers

enum DisplayFixture {
    static let originalHeading = "Production Billing"
    static let updatedHeading = "Newly Loaded AJAX Page"
    static let restoredHeading = "Restored Finance Fixture"
    static let dragOffset = CGSize(width: 224, height: -96)

    private static let openAIKeySuffix = "9876543210XYZ"
    private static let awsKey = "AKIAIOSFODNN7EXAMPLE"
    private static let ssn = "123-45-6789"
    private static let cardPrefix = "4532-0151-1283"
    private static let emailPrefix = "finance.ceo@secret"
    private static let passport = "ZE000509"
    private static let updatedKeyFragment = "ZeroLeakFlashCheck"

    private static let ssnSecret = (name: "SSN", needle: ssn)
    private static let newSecrets: [(name: String, needle: String)] = [
        ("PASSPORT", passport), ("UPDATED_KEY", updatedKeyFragment)
    ]
    static let originalSecrets: [(name: String, needle: String)] = [
        ("OPENAI_KEY", openAIKeySuffix), ("AWS_KEY", awsKey), ssnSecret,
        ("CARD", cardPrefix), ("EMAIL", emailPrefix)
    ]
    static let updatedSecrets = [ssnSecret] + newSecrets
    static let protectedSecrets = originalSecrets + newSecrets

    static let originalText = """
    # \(originalHeading) & Credentials
    OPENAI_API_KEY=sk-proj-\(openAIKeySuffix)
    AWS_ACCESS_KEY_ID=\(awsKey)

    Customer SSN: \(ssn)
    Corporate Card: \(cardPrefix)-0366
    Finance Email: \(emailPrefix)-corp.io
    """

    static func updatedText(heading: String) -> String {
        """
        # \(heading)
        Line 2: safe filler text
        Line 3: safe filler text
        Line 4: safe filler text
        Line 5: safe filler text
        Employee SSN: \(ssn) | Passport No: \(passport)
        Line 7: safe filler text
        Line 8: safe filler text
        NEW_LIVE_TOKEN=sk-proj-\(updatedKeyFragment)99887766
        """
    }

    static func hasPlaceholder(in text: String) -> Bool {
        text.range(of: #"(?i)\b(?:SSN|PASSPORT(?:[_ ]NO)?|OPENAI[_ ]KEY)[_ ]+\d+\b"#,
                   options: .regularExpression) != nil
    }

    static func hasReleasePlaceholders(in text: String) -> Bool {
        text.range(of: #"(?i)\bOPENAI[_ ]KEY[_ ]+\d+\b"#, options: .regularExpression) != nil
            && text.range(of: #"(?i)\bSSN[_ ]+\d+\b"#, options: .regularExpression) != nil
    }
}

enum FixtureVisibility: String {
    case original, startup, redacted, moved, updated, updatedOriginal, blackout

    static func observationTimeout(for modes: [Self]) -> TimeInterval {
        // A cold Vision model can take tens of seconds before the first redacted frame.
        modes.contains(.startup) ? 60 : 7
    }
}

private struct FixtureObservation {
    var baselineHeadingX: CGFloat?
    var protected = false

    mutating func check(
        _ text: String, headingX: CGFloat?, timestamp: TimeInterval, mode: FixtureVisibility,
        captureFrom: TimeInterval, quitRequestedAt: TimeInterval? = nil
    ) -> (accepted: Bool, visibleSecrets: [String], violation: Bool, rawBeforeCover: Bool) {
        let original = mode == .original
        let afterQuitRequest = mode == .updatedOriginal && quitRequestedAt.map { timestamp >= $0 } == true
        let requiresRedaction = !original && !afterQuitRequest
        let expectedSecrets = original ? DisplayFixture.originalSecrets : DisplayFixture.updatedSecrets
        let visibleSecrets = checkLeakedSecrets(in: text, secrets: requiresRedaction ? DisplayFixture.protectedSecrets : expectedSecrets)
        let violation = requiresRedaction && protected && !visibleSecrets.isEmpty
        let rawBeforeCover = requiresRedaction && !protected && !visibleSecrets.isEmpty

        let matches: Bool
        switch mode {
        case .original:
            matches = headingX != nil && visibleSecrets.count == expectedSecrets.count
        case .startup, .redacted:
            let fixtureVisible = headingX != nil
                || (text.localizedCaseInsensitiveContains("Victim Finance Console") && DisplayFixture.hasPlaceholder(in: text))
            matches = visibleSecrets.isEmpty && fixtureVisible
        case .moved:
            matches = visibleSecrets.isEmpty && headingX.flatMap { x in
                baselineHeadingX.map { x - $0 >= DisplayFixture.dragOffset.width / 2 }
            } == true
        case .updated:
            matches = visibleSecrets.isEmpty && text.localizedCaseInsensitiveContains(DisplayFixture.updatedHeading)
        case .blackout:
            matches = visibleSecrets.isEmpty && text.localizedCaseInsensitiveContains("SHIELDED WINDOW")
        case .updatedOriginal:
            matches = afterQuitRequest && visibleSecrets.count == expectedSecrets.count
                && text.localizedCaseInsensitiveContains(DisplayFixture.restoredHeading)
        }

        let matchedFrame = timestamp >= captureFrom && matches
        let requiresReleasePlaceholders = mode == .startup || mode == .moved
        let accepted = matchedFrame && (!requiresReleasePlaceholders || DisplayFixture.hasReleasePlaceholders(in: text))
        if matchedFrame {
            protected = requiresRedaction
            if original { baselineHeadingX = headingX }
        } else if requiresRedaction && visibleSecrets.isEmpty
                    && text.localizedCaseInsensitiveContains(ZeroLeakFullScreenEngine.startupCoverMarker) {
            protected = true
        }
        return (accepted, visibleSecrets, violation, rawBeforeCover)
    }
}

func testFixtureObservation(assertTrue: (String, Bool) -> Void) {
    var state = FixtureObservation()
    let raw = DisplayFixture.originalText
    for secret in DisplayFixture.originalSecrets {
        let missingSecret = raw.replacingOccurrences(of: secret.needle, with: "")
        let baseline = state.check(missingSecret, headingX: 40, timestamp: 1, mode: .original, captureFrom: 0)
        assertTrue("Fixture baseline requires \(secret.name)", !baseline.accepted)
    }
    let baseline = state.check(raw, headingX: 40, timestamp: 1, mode: .original, captureFrom: 0)
    assertTrue("Fixture baseline sees all five secrets", baseline.accepted && baseline.visibleSecrets.count == 5)
    let releaseFrame = "\(DisplayFixture.originalHeading)\n[OPENAI_KEY_1]\n[SSN_1]"

    var initialRedaction = state
    let obscured = initialRedaction.check(DisplayFixture.originalHeading, headingX: 40,
                                          timestamp: 2, mode: .startup, captureFrom: 2)
    assertTrue("Leak auditing starts before both release placeholders are readable", initialRedaction.protected && !obscured.accepted)

    var coldStart = state
    let cover = coldStart.check(ZeroLeakFullScreenEngine.startupCoverMarker, headingX: nil,
                                timestamp: 2, mode: .startup, captureFrom: 2)
    assertTrue("Startup cover starts exposure auditing and still waits for the first redacted frame",
               coldStart.protected && !cover.accepted)
    let exposed = coldStart.check(raw, headingX: 40, timestamp: 20, mode: .startup, captureFrom: 2)
    assertTrue("Observer flags raw text after the cover during cold startup", exposed.violation && !exposed.accepted)
    let coldFrame = coldStart.check(releaseFrame, headingX: 40,
                                    timestamp: 35, mode: .startup, captureFrom: 2)
    assertTrue("Startup accepts a redacted frame after the old observation deadline", coldFrame.accepted)
    for placeholder in ["[OPENAI_KEY_1]", "[SSN_1]"] {
        let incomplete = releaseFrame.replacingOccurrences(of: placeholder, with: "")
        assertTrue("Packaged startup requires \(placeholder)", !coldStart.check(
            incomplete, headingX: 40, timestamp: 36, mode: .startup, captureFrom: 2).accepted)
        assertTrue("Packaged movement requires \(placeholder)", !coldStart.check(
            incomplete, headingX: 264, timestamp: 36, mode: .moved, captureFrom: 2).accepted)
    }
    assertTrue("Cold startup gets a longer deadline than subsequent checks",
               FixtureVisibility.observationTimeout(for: [.startup]) >= 45
               && FixtureVisibility.observationTimeout(for: [.redacted, .moved, .updated]) == 7)
    let wideDisplay = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let narrowDisplay = CGRect(x: 0, y: 0, width: 320, height: 800)
    let wideCover = ZeroLeakFullScreenEngine.startupCoverTextFrame(in: wideDisplay)
    let narrowCover = ZeroLeakFullScreenEngine.startupCoverTextFrame(in: narrowDisplay)
    assertTrue("Startup cover grows vertically for wrapped text on narrow displays",
               narrowCover.height > wideCover.height && narrowDisplay.contains(narrowCover))

    let redacted = state.check(DisplayFixture.originalHeading, headingX: 40, timestamp: 2, mode: .redacted, captureFrom: 2)
    assertTrue("Observer accepts fresh redacted fixture", redacted.accepted)
    let windowTitle = state.check("Victim Finance Console\n[SSN_1]", headingX: nil, timestamp: 2, mode: .redacted, captureFrom: 2)
    assertTrue("Redacted fixture can be identified when OCR misses its heading", windowTitle.accepted)
    for secret in DisplayFixture.originalSecrets {
        let partialRedaction = "\(DisplayFixture.originalHeading)\n\(secret.needle)"
        let sample = state.check(partialRedaction, headingX: 40, timestamp: 3, mode: .redacted, captureFrom: 2)
        assertTrue("Observer flags visible \(secret.name) after protection", sample.violation && !sample.accepted)
    }

    let staleMove = state.check(releaseFrame, headingX: 264, timestamp: 3, mode: .moved, captureFrom: 4)
    assertTrue("Buffered frames cannot prove movement", !staleMove.accepted)
    let unmoved = state.check(releaseFrame, headingX: 40, timestamp: 4, mode: .moved, captureFrom: 4)
    assertTrue("Fresh frames must show a displaced heading", !unmoved.accepted)
    let oldLeak = state.check(raw, headingX: 40, timestamp: 3, mode: .moved, captureFrom: 4)
    assertTrue("Movement phase audits buffered exposures", oldLeak.violation)
    let moved = state.check(releaseFrame, headingX: 264, timestamp: 5, mode: .moved, captureFrom: 4)
    assertTrue("Observer accepts fresh displaced fixture", moved.accepted)

    let updated = DisplayFixture.updatedText(heading: DisplayFixture.updatedHeading)
    let restored = DisplayFixture.updatedText(heading: DisplayFixture.restoredHeading)
    let beforeQuit = state.check(updated, headingX: nil, timestamp: 6, mode: .updatedOriginal, captureFrom: 8, quitRequestedAt: 7)
    assertTrue("Quit phase rejects and reports buffered exposures before the quit request",
               beforeQuit.violation && !beforeQuit.accepted)
    let duringQuit = state.check(restored, headingX: nil, timestamp: 7.5, mode: .updatedOriginal, captureFrom: 8, quitRequestedAt: 7)
    assertTrue("Teardown can uncover the fixture before confirmed exit", !duringQuit.violation && !duringQuit.accepted)
    let oldHeading = state.check(updated, headingX: nil, timestamp: 8.1, mode: .updatedOriginal, captureFrom: 8, quitRequestedAt: 7)
    assertTrue("Quit phase requires the post-exit fixture marker", !oldHeading.accepted)
    let afterQuit = state.check(restored, headingX: nil, timestamp: 8.1, mode: .updatedOriginal, captureFrom: 8, quitRequestedAt: 7)
    assertTrue("Observer accepts new restored fixture after confirmed exit", afterQuit.accepted && !afterQuit.violation)
}

func verificationError(_ message: String) -> NSError {
    NSError(domain: "DisplayVerification", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func makeFixtureExecutable(in directory: URL) throws -> URL {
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
    guard let dir = ProcessInfo.processInfo.environment["PARACHUTE_DUMP_FAIL_DIR"], !dir.isEmpty else { return }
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
    var displays: [(id: CGDirectDisplayID, observer: IndependentCUAObserver, cropWidthPoints: CGFloat,
                    frame: CGRect, screen: NSScreen)] = []
    var observations: [CGDirectDisplayID: FixtureObservation] = [:]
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
            let frame = CGRect(x: x, y: y, width: width, height: height)
            let crop = mapper.appKitToImagePixels(frame)
            guard !crop.isEmpty else { throw verificationError("Display \(id) fixture crop is empty") }
            try await observer.start(display: display, scale: screen.backingScaleFactor, framesPerSecond: 10, pixelCrop: crop)
            observer.beginBurstRecording(limit: 80)
            displays.append((id, observer, crop.width / screen.backingScaleFactor, frame, screen))
        }

        while let command = await Task.detached(operation: { readLine() }).value, command != "quit" {
            if command == "snapshots" {
                guard displays.count == 1, let fixture = displays.first, observations[fixture.id]?.protected == true else {
                    throw verificationError("Snapshot verification needs one fixture with an established redacted view.")
                }
                await fixture.observer.stop()
                try await verifyOriginalViewSnapshots(fixture.frame, screen: fixture.screen, displayID: fixture.id)
                print("PASS")
                fflush(stdout)
                return
            }

            let fields = command.split(separator: " ")
            guard fields.count == displays.count + 2, let captureFrom = TimeInterval(fields[0]),
                  captureFrom.isFinite else {
                throw verificationError("Expected a capture timestamp and fixture state for each display")
            }
            let quitRequestedAt = TimeInterval(fields[1])
            let modes = fields.dropFirst(2).compactMap { FixtureVisibility(rawValue: String($0)) }
            guard modes.count == displays.count,
                  !modes.contains(.updatedOriginal) || quitRequestedAt.map({ $0.isFinite && $0 <= captureFrom }) == true else {
                throw verificationError("Invalid fixture state or quit timestamp")
            }
            let deadline = ProcessInfo.processInfo.systemUptime + FixtureVisibility.observationTimeout(for: modes)
            var verified = Set<CGDirectDisplayID>()
            var checked: [CGDirectDisplayID: Int] = [:]
            var lastRead: [CGDirectDisplayID: (lines: Int, leaked: [String], image: CGImage)] = [:]
            var exposedBeforeCover: [CGDirectDisplayID: Int] = [:]

            // Audit frames buffered between commands, including those too old to prove the current phase.
            repeat {
                for (item, mode) in zip(displays, modes) {
                    for (timestamp, image) in try item.observer.drainRecordedFrames() {
                        let frame = (checked[item.id] ?? 0) + 1
                        checked[item.id] = frame
                        let lines = try recognizeText(in: image).compactMap { observation in
                            observation.topCandidates(1).first.map { ($0.string, observation.boundingBox.minX) }
                        }
                        let headingX = lines.first { $0.0.localizedCaseInsensitiveContains(DisplayFixture.originalHeading) }
                            .map { $0.1 * item.cropWidthPoints }
                        let result = observations[item.id, default: FixtureObservation()].check(
                            lines.map(\.0).joined(separator: "\n"), headingX: headingX, timestamp: timestamp, mode: mode,
                            captureFrom: captureFrom, quitRequestedAt: quitRequestedAt
                        )
                        lastRead[item.id] = (lines.count, result.visibleSecrets, image)
                        if result.violation {
                            dumpDebugImage(image, label: "leak-d\(item.id)-\(mode.rawValue)-f\(frame)")
                            throw verificationError("Display \(item.id) exposed \(result.visibleSecrets.joined(separator: ", ")) after protection began (frame \(frame), \(mode.rawValue))")
                        }
                        if result.rawBeforeCover { exposedBeforeCover[item.id, default: 0] += 1 }
                        if result.accepted { verified.insert(item.id) }
                    }
                }
                if verified.count < displays.count { try await Task.sleep(for: .milliseconds(70)) }
            } while verified.count < displays.count && ProcessInfo.processInfo.systemUptime < deadline
            for (item, mode) in zip(displays, modes) {
                guard verified.contains(item.id) else {
                    let sample = lastRead[item.id]
                    if let sample {
                        dumpDebugImage(sample.image, label: "fail-d\(item.id)-\(mode.rawValue)-f\(checked[item.id] ?? 0)")
                    }
                    throw verificationError(
                        "Display \(item.id) failed \(mode.rawValue) after checking \(checked[item.id] ?? 0) frames " +
                        "(last frame \(sample?.lines ?? 0) lines, visible fixtures \(sample?.leaked ?? []), protection observed \(observations[item.id]?.protected == true))"
                    )
                }
                fputs("Display \(item.id) \(mode.rawValue): PASS (\(checked[item.id] ?? 0) frames checked, \(exposedBeforeCover[item.id, default: 0]) raw before protection)\n", stderr)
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

final class FixtureObserverClient: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var readBuffer = Data()

    init(fixtures: [(CGDirectDisplayID, VictimWorkerClient)], movement: CGSize = .zero) throws {
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--observe-display-fixtures"] + fixtures.flatMap { id, worker in
            let box = worker.winRect.union(worker.winRect.offsetBy(dx: movement.width, dy: movement.height))
            return [String(id), String(Double(box.minX)), String(Double(box.minY)),
                    String(Double(box.width)), String(Double(box.height))]
        }
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }

    func verify(
        _ modes: [FixtureVisibility], captureFrom: TimeInterval = 0, quitRequestedAt: TimeInterval? = nil
    ) async throws {
        let modesText = modes.map(\.rawValue).joined(separator: " ")
        let quitTime = quitRequestedAt.map { String($0) } ?? "-"
        let timeout = FixtureVisibility.observationTimeout(for: modes) + 13
        try await request("\(captureFrom) \(quitTime) \(modesText)\n", timeout: timeout)
    }

    func verifySnapshots() async throws {
        try await request("snapshots\n")
    }

    private func request(_ command: String, timeout: TimeInterval = 20) async throws {
        let watchdog = DispatchWorkItem { [self] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }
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

/// Launches the packaged menu-bar app through Launch Services while a separate process samples the fixture.
@MainActor
func verifyPackagedApp(at appURL: URL) async throws {
    guard CGPreflightScreenCaptureAccess() else {
        throw verificationError("Grant Screen Recording to the terminal running the independent observer.")
    }
    guard let bundleID = Bundle(url: appURL)?.bundleIdentifier, appURL.pathExtension == "app" else {
        throw verificationError("Expected the installed Parachute.app at \(appURL.path)")
    }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
        throw verificationError("Quit the running Parachute before starting the packaged-app check.")
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("parachute-fixture-\(UUID())", isDirectory: true)
    defer {
        do {
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        } catch {
            fputs("Could not remove the synthetic fixture app: \(error.localizedDescription)\n", stderr)
        }
    }
    let executable = try makeFixtureExecutable(in: directory)
    let display = CGMainDisplayID()
    let worker = try VictimWorkerClient(displayID: display, executableURL: executable)
    defer { worker.terminate() }
    let observer = try FixtureObserverClient(fixtures: [(display, worker)], movement: DisplayFixture.dragOffset)
    defer { observer.terminate() }

    print("Packaged app: \(appURL.path) | \(ProcessInfo.processInfo.operatingSystemVersionString) | display \(display) | up to 10 FPS")
    fflush(stdout)
    try await observer.verify([.original])

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    let launchRequestedAt = displayCaptureTime()
    let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
    defer { if !app.isTerminated { _ = app.terminate() } }
    do {
        try await observer.verify([.startup], captureFrom: launchRequestedAt)
    } catch {
        throw verificationError("Packaged app never reached redacted capture. Verify its Screen Recording grant and inspect the observer error: \(error.localizedDescription)")
    }
    let dragStartedAt = displayCaptureTime()
    guard await Task.detached(operation: { worker.send("drag-and-hold") }).value == "DRAGGED" else {
        throw verificationError("Fixture window move failed.")
    }
    try await observer.verify([.moved], captureFrom: dragStartedAt)
    let flashStartedAt = displayCaptureTime()
    guard worker.send("flash") == "FLASHED" else { throw verificationError("Fixture content change failed.") }
    try await observer.verify([.updated], captureFrom: flashStartedAt)
    let quitRequestedAt = displayCaptureTime()
    guard app.terminate() else { throw verificationError("Could not quit the packaged app.") }
    let quitDeadline = ProcessInfo.processInfo.systemUptime + 5
    while !app.isTerminated && ProcessInfo.processInfo.systemUptime < quitDeadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    guard app.isTerminated else { throw verificationError("Packaged app did not quit before the deadline.") }
    let quitConfirmedAt = displayCaptureTime()
    // ScreenCaptureKit can stop sending complete frames once the desktop becomes static.
    guard worker.send("mark-restored") == "FLASHED" else { throw verificationError("Could not mark the restored fixture.") }
    try await observer.verify([.updatedOriginal], captureFrom: quitConfirmedAt, quitRequestedAt: quitRequestedAt)
    try await observer.stopAndWait()
    print("VERIFY_PACKAGED_APP: PASS (baseline, startup, movement, content change, quit)")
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

    let originalRequested = CommandLine.arguments.contains("--experimental-original-view")
    let eligibleCount = displays.filter {
        ZeroLeakFullScreenEngine.supportsExperimentalOriginalView(onBuiltInDisplay: CGDisplayIsBuiltin($0) != 0)
    }.count
    let originalDisplayCount = originalRequested ? eligibleCount : 0
    let shield = ShieldController()
    do {
        if originalRequested { shield.setLayer2Enabled(true) }
        try await shield.start(enableFirewall: false, enableSemanticModel: false)
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while shield.protectedDisplayIDs != Set(displays) && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard shield.captureDisplayIDs == Set(displays), shield.protectedDisplayIDs == Set(displays) else {
            throw verificationError("Not all active displays reached their first sanitized frame: \(shield.protectedDisplayIDs)")
        }
        guard shield.stats.originalViewDisplayCount == originalDisplayCount else {
            throw verificationError("Unexpected original-view display count: \(shield.stats.originalViewDisplayCount), expected \(originalDisplayCount)")
        }
        try await observer.verify(fixtures.map { _ in .redacted })

        for (id, worker) in fixtures {
            guard worker.send("flash") == "FLASHED" else { throw verificationError("Display \(id) fixture update failed") }
        }
        try await observer.verify(fixtures.map { _ in .updated })
        shield.blacklistEngine.updateRule(.init(appNames: [], titleKeywords: ["Victim Finance Console"], shieldNotificationCorner: false))
        shield.setBlacklistEnabled(true)
        try await observer.verify(fixtures.map { _ in .blackout })

        shield.setLayer2Enabled(true)
        guard shield.stats.originalViewDisplayCount == eligibleCount, shield.captureDisplayIDs == Set(displays) else {
            throw verificationError("Original view should activate only on eligible displays without restarting capture")
        }
        shield.setLayer2Enabled(false)
        guard shield.stats.originalViewDisplayCount == 0 else {
            throw verificationError("Original view remained active after disabling it")
        }
        print("Original view toggle (eligible displays only, no capture restart): PASS")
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

/// Uses live capture and injects stream failure, inventory failure, and session inactivity.
@MainActor
func verifyDisplayLifecycleRecovery() async throws {
    enum InjectedError: Error { case captureInventoryUnavailable, streamStopped }

    async let firstWarmup = ZeroLeakFullScreenEngine.waitForVisionWarmup()
    async let secondWarmup = ZeroLeakFullScreenEngine.waitForVisionWarmup()
    let (firstReady, secondReady) = await (firstWarmup, secondWarmup)
    guard firstReady, secondReady else {
        throw verificationError("Vision OCR warmup failed. See the Parachute ScreenCapture log for the synthetic request error.")
    }
    print("Shared Vision OCR warmup: PASS")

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
        guard let display = original.first, let engine = shield.captureEngine(for: display) else {
            throw verificationError("Lifecycle test needs a working capture stream")
        }
        let readyDeadline = ProcessInfo.processInfo.systemUptime + FixtureVisibility.observationTimeout(for: [.startup])
        while shield.protectedDisplayIDs != original && ProcessInfo.processInfo.systemUptime < readyDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard shield.stats.coverageStatus(requested: true) == .ready else {
            throw verificationError("Coverage did not reach Ready before simulating a stopped stream")
        }
        var publishedStatus: ShieldRuntimeStats.CoverageStatus?
        shield.onStatsChanged = { publishedStatus = $0.coverageStatus(requested: true) }
        let interrupted = NSError(
            domain: SCStreamErrorDomain,
            code: SCStreamError.Code.failedApplicationConnectionInterrupted.rawValue
        )
        var revokedBeforeTeardown = false
        await engine.handleCaptureFailure(interrupted) {
            await Task.yield()
            revokedBeforeTeardown = publishedStatus == (original.count == 1 ? .unavailable : .partial)
                && !shield.protectedDisplayIDs.contains(display) && !engine.overlayWindowIDs.isEmpty
            await engine.stop()
        }
        shield.onStatsChanged = nil
        guard revokedBeforeTeardown else {
            throw verificationError("A stopped stream must lose coverage before its overlay is removed or teardown completes")
        }
        let recoveryDeadline = ProcessInfo.processInfo.systemUptime + 15
        while shield.protectedDisplayIDs != original && ProcessInfo.processInfo.systemUptime < recoveryDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard shield.captureDisplayIDs == original, shield.protectedDisplayIDs == original,
              shield.stats.coverageStatus(requested: true) == .ready else {
            throw verificationError("An interrupted ScreenCaptureKit connection was not automatically recovered after teardown")
        }
        print("Interrupted stream loses coverage, then automatically recovers: PASS")

        await shield.setScreenShieldEnabled(false)
        failNextInventory = true
        let transition = Task { await shield.setScreenShieldEnabled(true) }
        let inventoryDeadline = ProcessInfo.processInfo.systemUptime + 5
        while !enteredInventory && ProcessInfo.processInfo.systemUptime < inventoryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard enteredInventory else { throw verificationError("Capture transition did not reach the inventory loader") }

        inactive = true
        shield.handleStreamError(InjectedError.captureInventoryUnavailable, displayID: display)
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
