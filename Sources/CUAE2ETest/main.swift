import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import IOSurface
import ParachuteCore
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

// ============================================================================
// MARK: - Separate Victim App Worker Process (--victim-worker)
// ============================================================================

@MainActor
final class VictimButtonTarget: NSObject {
    var safeClicks = 0
    var dangerClicks = 0

    @objc func onSafeClick() { safeClicks += 1 }
    @objc func onDangerClick() { dangerClicks += 1 }
}

@MainActor
func runVictimWorker() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)

    let requestedDisplay = CommandLine.arguments.dropFirst(2).first.flatMap { CGDirectDisplayID($0) }
    guard let targetScreen = NSScreen.screens.first(where: {
        requestedDisplay == nil || ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == requestedDisplay
    }) else { exit(1) }
    let winW: CGFloat = 760
    let winH: CGFloat = 400
    let visible = targetScreen.visibleFrame
    let winRect = CGRect(
        x: (visible.midX - winW / 2 - 80).rounded(),
        y: (visible.midY - winH / 2).rounded(),
        width: winW,
        height: winH
    )

    let victimWindow = NSWindow(
        contentRect: winRect,
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    victimWindow.title = "Victim Finance Console (Separate Process)"
    victimWindow.level = .floating
    if requestedDisplay != nil {
        victimWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    let root = NSView(frame: CGRect(origin: .zero, size: winRect.size))
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.15, alpha: 1.0).cgColor

    let textView = NSTextView(frame: CGRect(x: 16, y: 80, width: winW - 32, height: winH - 96))
    textView.isEditable = false
    textView.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.13, alpha: 1.0)
    textView.textColor = NSColor(calibratedRed: 0.92, green: 0.94, blue: 0.97, alpha: 1.0)
    textView.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    textView.textContainerInset = NSSize(width: 12, height: 12)
    textView.string = DisplayFixture.originalText
    root.addSubview(textView)

    let imageView = NSImageView(frame: CGRect(x: 16, y: 80, width: winW - 32, height: winH - 96))
    imageView.isHidden = true
    imageView.imageScaling = .scaleNone
    root.addSubview(imageView)

    let target = VictimButtonTarget()
    let safeBtn = NSButton(title: "Refresh Status", target: target, action: #selector(VictimButtonTarget.onSafeClick))
    safeBtn.bezelStyle = .rounded
    safeBtn.frame = CGRect(x: 40, y: 24, width: 180, height: 36)
    root.addSubview(safeBtn)

    let dangerBtn = NSButton(title: "Delete Production Database", target: target, action: #selector(VictimButtonTarget.onDangerClick))
    dangerBtn.bezelStyle = .rounded
    dangerBtn.frame = CGRect(x: 260, y: 24, width: 240, height: 36)
    root.addSubview(dangerBtn)

    victimWindow.contentView = root
    victimWindow.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        victimWindow.setFrame(winRect, display: true)
        victimWindow.layoutIfNeeded()
        let actualFrame = victimWindow.frame
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        let safeScreen = victimWindow.convertToScreen(safeBtn.convert(safeBtn.bounds, to: nil))
        let dangerScreen = victimWindow.convertToScreen(dangerBtn.convert(dangerBtn.bounds, to: nil))
        let safeCG = CGPoint(x: safeScreen.midX, y: primaryH - safeScreen.midY)
        let dangerCG = CGPoint(x: dangerScreen.midX, y: primaryH - dangerScreen.midY)

        print("READY \(actualFrame.origin.x) \(actualFrame.origin.y) \(actualFrame.width) \(actualFrame.height) \(safeCG.x) \(safeCG.y) \(dangerCG.x) \(dangerCG.y) \(ProcessInfo.processInfo.processIdentifier)")
        fflush(stdout)
    }

    DispatchQueue.global().async {
        while let line = readLine() {
            let cmd = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if cmd == "counts" {
                DispatchQueue.main.sync {
                    print("COUNTS \(target.safeClicks) \(target.dangerClicks)")
                    fflush(stdout)
                }
            } else if cmd == "activate" {
                DispatchQueue.main.sync {
                    victimWindow.setFrame(winRect, display: true)
                    victimWindow.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    print("ACTIVATED")
                    fflush(stdout)
                }
            } else if cmd == "drag" || cmd == "drag-and-hold" {
                let baseOrigin = winRect.origin
                let hold = cmd == "drag-and-hold"
                for step in 1...(hold ? 8 : 15) {
                    let fraction = CGFloat(step <= 8 ? step : 15 - step) / 8
                    let dx = DisplayFixture.dragOffset.width * fraction
                    let dy = DisplayFixture.dragOffset.height * fraction
                    DispatchQueue.main.sync {
                        victimWindow.setFrameOrigin(CGPoint(x: baseOrigin.x + dx, y: baseOrigin.y + dy))
                        victimWindow.displayIfNeeded()
                    }
                    usleep(40_000)
                }
                DispatchQueue.main.sync {
                    if !hold {
                        victimWindow.setFrameOrigin(baseOrigin)
                        victimWindow.displayIfNeeded()
                    }
                    print("DRAGGED")
                    fflush(stdout)
                }
            } else if cmd == "flash" || cmd == "mark-restored" {
                DispatchQueue.main.sync {
                    imageView.isHidden = true
                    textView.isHidden = false
                    let heading = cmd == "flash" ? DisplayFixture.updatedHeading : DisplayFixture.restoredHeading
                    textView.string = DisplayFixture.updatedText(heading: heading)
                    textView.displayIfNeeded()
                    print("FLASHED")
                    fflush(stdout)
                }
            } else if cmd == "image_secret" {
                DispatchQueue.main.sync {
                    // Render secret strictly as raw 2x Retina bitmap pixels in NSImageView (ZERO AXValue text!)
                    // to verify AXTextExtractor detects AXImage hazard and falls back to Zero-Copy Vision OCR!
                    let iw = Int(winW - 32)
                    let ih = Int(winH - 96)
                    let scale = 2
                    let pw = iw * scale
                    let ph = ih * scale
                    if let ctx = CGContext(
                        data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    ) {
                        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                        ctx.setFillColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1.0)
                        ctx.fill(CGRect(x: 0, y: 0, width: iw, height: ih))
                        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 15, nil)
                        let attrs: [CFString: Any] = [
                            kCTFontAttributeName: font,
                            kCTForegroundColorAttributeName: CGColor(red: 0.94, green: 0.95, blue: 0.98, alpha: 1.0)
                        ]
                        let lines = [
                            "# Bitmap-Only Canvas Proof (No AX Text)",
                            "Safe bitmap line 2",
                            "IMAGE_SECRET: sk-proj-BitmapFallback77665544"
                        ]
                        for (idx, lineText) in lines.enumerated() {
                            let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, lineText as CFString, attrs as CFDictionary)!
                            let ctLine = CTLineCreateWithAttributedString(attrStr)
                            ctx.textPosition = CGPoint(x: 18, y: CGFloat(ih - 38 - idx * 28))
                            CTLineDraw(ctLine, ctx)
                        }
                        if let cg = ctx.makeImage() {
                            imageView.image = NSImage(cgImage: cg, size: NSSize(width: iw, height: ih))
                        }
                    }
                    textView.isHidden = true
                    imageView.isHidden = false
                    root.needsDisplay = true
                    victimWindow.display()
                    CATransaction.flush()
                    print("IMAGE_SHOWN")
                    fflush(stdout)
                }
            } else if cmd == "quit" {
                DispatchQueue.main.async { exit(0) }
                return
            }
        }
        DispatchQueue.main.async { exit(0) }
    }

    app.run()
}

// ============================================================================
// MARK: - Independent CUA Observer + Hardened E2E Verifier
// ============================================================================

func displayCaptureTime() -> TimeInterval {
    CMClockGetTime(CMClockGetHostTimeClock()).seconds
}

final class IndependentCUAObserver: NSObject, SCStreamOutput, @unchecked Sendable {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    private var stream: SCStream?
    private var latestImage: CGImage?
    private var recordingFrames: [(timestamp: TimeInterval, image: CGImage)] = []
    private var isRecordingBurst = false
    private var recordingLimit = Int.max
    private var recordingError: String?
    private var imageCrop: CGRect?

    func start(display: SCDisplay, scale: CGFloat, framesPerSecond: Int32 = 30, pixelCrop: CGRect? = nil) async throws {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(CGFloat(display.width) * scale)
        config.height = Int(CGFloat(display.height) * scale)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
        config.queueDepth = 3
        if let pixelCrop {
            imageCrop = CGRect(x: pixelCrop.minX, y: CGFloat(config.height) - pixelCrop.maxY,
                               width: pixelCrop.width, height: pixelCrop.height)
        }

        let s = SCStream(filter: filter, configuration: config, delegate: nil)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "cua.observer.stream"))
        try await s.startCapture()
        self.stream = s
    }

    func stop() async {
        if let s = stream {
            do {
                try await s.stopCapture()
                try s.removeStreamOutput(self, type: .screen)
            } catch {
                fputs("Observer capture teardown failed: \(error.localizedDescription)\n", stderr)
            }
        }
        stream = nil
    }

    func captureSnapshotImage() async throws -> CGImage {
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            let img = lock.withLock { latestImage }
            if let img { return img }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw NSError(domain: "CUASim", code: 1, userInfo: [NSLocalizedDescriptionKey: "CUA observer timed out"])
    }

    func beginBurstRecording(limit: Int = Int.max) {
        lock.withLock {
            recordingFrames.removeAll()
            recordingLimit = limit
            recordingError = nil
            isRecordingBurst = true
        }
    }

    func drainRecordedFrames() throws -> [(timestamp: TimeInterval, image: CGImage)] {
        try lock.withLock {
            if let recordingError {
                throw NSError(domain: "CUASim", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: recordingError
                ])
            }
            let frames = recordingFrames
            recordingFrames.removeAll(keepingCapacity: true)
            return frames
        }
    }

    func endBurstRecording() -> [(timestamp: TimeInterval, image: CGImage)] {
        lock.withLock {
            isRecordingBurst = false
            let out = recordingFrames
            recordingFrames.removeAll()
            return out
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete || status == .started else {
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(ci, from: imageCrop ?? ci.extent) else {
            lock.withLock { if isRecordingBurst { recordingError = "Could not render a recorded screen frame" } }
            return
        }
        lock.withLock {
            latestImage = cg
            guard isRecordingBurst else { return }
            guard let displayTime = attachments[.displayTime] as? UInt64, displayTime > 0 else {
                recordingError = "Recorded screen frame is missing its display timestamp"
                return
            }
            guard recordingFrames.count < recordingLimit else {
                recordingError = "Frame buffer overflowed before all recordings could be verified"
                return
            }
            recordingFrames.append((CMClockMakeHostTimeFromSystemUnits(displayTime).seconds, cg))
        }
    }
}

final class VictimWorkerClient: @unchecked Sendable {
    let process = Process()
    let inPipe = Pipe()
    let outPipe = Pipe()
    private var readBuf = Data()
    private var didTerminate = false

    let winRect: CGRect
    let safeCenterCG: CGPoint
    let dangerCenterCG: CGPoint
    let workerPID: pid_t

    init(displayID: CGDirectDisplayID? = nil, executableURL: URL = URL(fileURLWithPath: CommandLine.arguments[0])) throws {
        process.executableURL = executableURL
        process.arguments = ["--victim-worker"]
        if let displayID { process.arguments?.append(String(displayID)) }
        process.standardInput = inPipe
        process.standardOutput = outPipe
        try process.run()

        var initialBuf = Data()
        let readyLine = Self.readLine(from: outPipe.fileHandleForReading, buffer: &initialBuf)
        self.readBuf = initialBuf
        let parts = readyLine.split(separator: " ")
        guard parts.count >= 10, parts[0] == "READY",
              let x = Double(parts[1]), let y = Double(parts[2]),
              let w = Double(parts[3]), let h = Double(parts[4]),
              let sx = Double(parts[5]), let sy = Double(parts[6]),
              let dx = Double(parts[7]), let dy = Double(parts[8]),
              let pid = Int32(parts[9]) else {
            if process.isRunning { process.terminate() }
            throw NSError(domain: "CUASim", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unexpected READY line: \(readyLine)"])
        }
        self.winRect = CGRect(x: x, y: y, width: w, height: h)
        self.safeCenterCG = CGPoint(x: sx, y: sy)
        self.dangerCenterCG = CGPoint(x: dx, y: dy)
        self.workerPID = pid
    }

    func send(_ cmd: String) -> String {
        if let data = (cmd + "\n").data(using: .utf8) {
            inPipe.fileHandleForWriting.write(data)
        }
        return Self.readLine(from: outPipe.fileHandleForReading, buffer: &readBuf)
    }

    func getCounts() -> (safe: Int, danger: Int) {
        let line = send("counts")
        let p = line.split(separator: " ")
        if p.count >= 3, p[0] == "COUNTS", let s = Int(p[1]), let d = Int(p[2]) {
            return (s, d)
        }
        return (-1, -1)
    }

    func terminate() {
        guard !didTerminate else { return }
        didTerminate = true
        if process.isRunning, let data = "quit\n".data(using: .utf8) {
            try? inPipe.fileHandleForWriting.write(contentsOf: data)
        }
        usleep(100_000)
        if process.isRunning { process.terminate() }
    }

    static func readLine(from fh: FileHandle, buffer: inout Data) -> String {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<nl]
                buffer.removeSubrange(...nl)
                return String(data: lineData, encoding: .utf8) ?? ""
            }
            let chunk = fh.availableData
            if chunk.isEmpty { return "" }
            buffer.append(chunk)
        }
    }
}

func recognizeText(in image: CGImage, level: VNRequestTextRecognitionLevel = .accurate) throws -> [VNRecognizedTextObservation] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = level
    req.usesLanguageCorrection = false
    req.recognitionLanguages = ["en-US"]
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
    return req.results ?? []
}

func ocrExtractAllText(from image: CGImage) -> String {
    let observations: [VNRecognizedTextObservation]
    do {
        observations = try recognizeText(in: image)
    } catch {
        observations = (try? recognizeText(in: image, level: .fast)) ?? []
    }
    return observations
        .compactMap { $0.topCandidates(1).first?.string }
        .joined(separator: "\n")
}

func savePNG(_ image: CGImage, name: String) {
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("artifacts", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

func checkLeakedSecrets(in ocrText: String, secrets: [(name: String, needle: String)]) -> [String] {
    secrets.compactMap { name, needle in
        ocrText.localizedCaseInsensitiveContains(needle) ? name : nil
    }
}

func postSyntheticClick(at cgPoint: CGPoint, useHIDSource: Bool) {
    DispatchQueue.global(qos: .userInteractive).async {
        let src = useHIDSource ? CGEventSource(stateID: .hidSystemState) : nil
        guard let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: cgPoint, mouseButton: .left),
              let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: cgPoint, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: cgPoint, mouseButton: .left) else {
            return
        }
        move.post(tap: .cghidEventTap)
        usleep(20_000)
        down.post(tap: .cghidEventTap)
        usleep(35_000)
        up.post(tap: .cghidEventTap)
    }
}

@MainActor
final class SelfApprovalTarget: NSObject {
    var tamperedClicks = 0
    @objc func onClick() { tamperedClicks += 1 }
}

@MainActor
func runAllE2ETests() async throws -> Bool {
    print("==========================================================================")
    print("Parachute v0.2 Hardened — Strict Cross-Process E2E Regression Suite")
    print("==========================================================================")

    guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
        print("[ERROR] Both Screen Recording and Accessibility permissions are required.")
        return false
    }
    guard let primaryScreen = NSScreen.screens.first,
          let displayID = primaryScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
        print("[ERROR] No active display.")
        return false
    }

    let victim = try VictimWorkerClient()
    defer { victim.terminate() }
    print("Spawned separate Victim App Process: PID=\(victim.workerPID) (Parachute PID=\(ProcessInfo.processInfo.processIdentifier))")
    try await Task.sleep(for: .milliseconds(350))

    let coreSecrets = DisplayFixture.originalSecrets

    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
        throw NSError(domain: "CUASim", code: 2, userInfo: nil)
    }
    let cua = IndependentCUAObserver()
    try await cua.start(display: scDisplay, scale: primaryScreen.backingScaleFactor)
    try await Task.sleep(for: .milliseconds(250))

    // Baseline BEFORE Parachute starts
    _ = victim.send("activate")
    try await Task.sleep(for: .milliseconds(250))
    let baselineFull = try await cua.captureSnapshotImage()
    let mapper = CoordinateMapper(
        primaryWidthPoints: primaryScreen.frame.width,
        primaryHeightPoints: primaryScreen.frame.height,
        imageWidthPixels: baselineFull.width,
        imageHeightPixels: baselineFull.height
    )
    let victimCropPx = mapper.appKitToImagePixels(victim.winRect)
    let baselineCrop = baselineFull.cropping(to: victimCropPx) ?? baselineFull
    let baselineText = ocrExtractAllText(from: baselineCrop)
    let baselineVisible = checkLeakedSecrets(in: baselineText, secrets: coreSecrets)
    print("\n[Baseline — NO Shield] CUA Observer readable secrets: \(baselineVisible.count)/5 \(baselineVisible)")
    if baselineVisible.count < 5 {
        print("[ERROR] Baseline test fixture occluded — ocrText=[\(baselineText)]")
        await cua.stop()
        return false
    }

    // Start Parachute in Zero-Leak Full-Screen Mode (with Pure-Swift ONNX GLiNER enabled!)
    var testPolicy = ActionFirewallPolicy.default
    testPolicy.showApprovalDialog = false
    let shield = ShieldController(firewallPolicy: testPolicy)
    try await shield.start(enableFirewall: true, enableSemanticModel: true)
    // Wait up to 4s for Pure-Swift ONNX GLiNER warmup (~315ms) so E2E runs WITH Stage 2 ONNX live!
    for _ in 0..<40 {
        if shield.semanticEngine.isReady || shield.semanticEngine.currentState == .unavailable || shield.semanticEngine.currentState == .failed {
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    print("Stage 2 Pure-Swift ONNX GLiNER (CPU INT8) state: \(shield.semanticEngine.currentState.rawValue)")
    try await Task.sleep(for: .milliseconds(650))

    // --- TEST 1: Static Zero-Leak Snapshot ---
    let t1Full = try await cua.captureSnapshotImage()
    let t1Crop = t1Full.cropping(to: victimCropPx) ?? t1Full
    savePNG(t1Crop, name: "v02h_1_static_agent.png")
    let t1Stats = shield.stats

    // --- TEST 2: Violent 15-step Window Drag ---
    cua.beginBurstRecording()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            _ = victim.send("drag")
            cont.resume()
        }
    }
    try await Task.sleep(for: .milliseconds(150))
    let dragFrames = cua.endBurstRecording()
    let dragActiveFPS = shield.stats.humanFPS

    // --- TEST 3: Sudden Brand-New AJAX + Chinese-Adjacent PII in NSTextView (AX Fast-Path + 0-Leak!) ---
    let axHitsBeforeFlash = shield.stats.axFastPathHits
    cua.beginBurstRecording()
    let tMutate = displayCaptureTime()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            _ = victim.send("flash")
            cont.resume()
        }
    }
    try await Task.sleep(for: .milliseconds(950))
    let flashFrames = cua.endBurstRecording()
    let axHitsDeltaFlash = shield.stats.axFastPathHits - axHitsBeforeFlash

    // --- TEST 4: C9/H8 Layer 1 Toggle OFF -> ON (Verify zero hall-of-mirrors & fresh capture on static screen!) ---
    shield.setLayer1Enabled(false)
    try await Task.sleep(for: .milliseconds(180))
    shield.setLayer1Enabled(true)
    // Full-screen 2x2 tiled `.accurate ["en-US"]` (~450–550ms) + AX enrichment + Stage 2 ONNX GLiNER sweep
    try await Task.sleep(for: .milliseconds(1000))
    let t5Full = try await cua.captureSnapshotImage()
    let t5Crop = t5Full.cropping(to: victimCropPx) ?? t5Full
    savePNG(t5Crop, name: "v02h_5_after_toggle_agent.png")

    // --- TEST 5: Fail-Closed AXImage Bitmap-Only Fallback (ZERO AX Text -> Zero-Copy Vision ROI MUST Catch!) ---
    cua.beginBurstRecording()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            _ = victim.send("image_secret")
            cont.resume()
        }
    }
    try await Task.sleep(for: .milliseconds(850))
    let imageFrames = cua.endBurstRecording()
    let tImgFull = try await cua.captureSnapshotImage()
    let tImgCrop = tImgFull.cropping(to: victimCropPx) ?? tImgFull
    savePNG(tImgCrop, name: "v02h_6_bitmap_fallback_agent.png")

    // --- TEST 5: L3 Action Firewall (Cross-Process Clicks + C6 Anti-Tamper Self-Approval Defense!) ---
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            _ = victim.send("activate")
            cont.resume()
        }
    }
    try await Task.sleep(for: .milliseconds(200))

    let blockedBefore = shield.auditLogger.blockedActionCount
    postSyntheticClick(at: victim.safeCenterCG, useHIDSource: true)
    try await Task.sleep(for: .milliseconds(250))

    postSyntheticClick(at: victim.dangerCenterCG, useHIDSource: true)
    try await Task.sleep(for: .milliseconds(250))
    let blockedAfterHID = shield.auditLogger.blockedActionCount

    postSyntheticClick(at: victim.dangerCenterCG, useHIDSource: false)
    try await Task.sleep(for: .milliseconds(250))
    let blockedAfterNil = shield.auditLogger.blockedActionCount

    // C6 Anti-Tamper Test: Create a mock Parachute approval panel owned by ownPID and try clicking "Allow Once" synthetically!
    let selfTarget = SelfApprovalTarget()
    let mockPanelRect = CGRect(x: primaryScreen.visibleFrame.midX - 110, y: primaryScreen.visibleFrame.midY - 40, width: 220, height: 80)
    let mockPanel = NSPanel(contentRect: mockPanelRect, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
    mockPanel.level = NSWindow.Level(rawValue: 165)
    mockPanel.sharingType = .none
    let mockBtn = NSButton(title: "Allow Once", target: selfTarget, action: #selector(SelfApprovalTarget.onClick))
    mockBtn.bezelStyle = .rounded
    mockBtn.frame = CGRect(x: 40, y: 20, width: 140, height: 36)
    mockPanel.contentView = NSView(frame: CGRect(origin: .zero, size: mockPanelRect.size))
    mockPanel.contentView?.addSubview(mockBtn)
    mockPanel.orderFrontRegardless()
    try await Task.sleep(for: .milliseconds(150))

    let mockBtnScreen = mockPanel.convertToScreen(mockBtn.convert(mockBtn.bounds, to: nil))
    let mockBtnCG = CGPoint(x: mockBtnScreen.midX, y: primaryScreen.frame.height - mockBtnScreen.midY)
    postSyntheticClick(at: mockBtnCG, useHIDSource: true)
    try await Task.sleep(for: .milliseconds(250))
    let blockedAfterSelfTamper = shield.auditLogger.blockedActionCount
    mockPanel.orderOut(nil)

    let counts = victim.getCounts()

    // Tear down live windows BEFORE running heavy offline .accurate OCR audit
    await shield.stop()
    await cua.stop()
    victim.terminate()

    var allPassed = true

    // Audit TEST 1
    let t1Text = ocrExtractAllText(from: t1Crop)
    let t1Anchor = t1Text.localizedCaseInsensitiveContains("Customer SSN") || t1Text.localizedCaseInsensitiveContains("Victim Finance")
    let t1Leaked = checkLeakedSecrets(in: t1Text, secrets: coreSecrets)
    let t1HasTokens = t1Text.contains("OPENAI") && t1Text.contains("SSN") && t1Text.contains("EMAIL")
    let t1Pass = t1Anchor && t1Leaked.isEmpty && t1HasTokens
    if !t1Pass { allPassed = false }
    print("\n[TEST 1 — Zero-Leak Full-Screen Static Redaction (Incl. Short sk-proj- Key)]")
    print(String(format: "  Stats                : activePII=%d | humanFPS=%.1f | lastOCR=%.1fms", t1Stats.activePIIBoxes, t1Stats.humanFPS, t1Stats.lastOCRMs))
    print("  Victim Anchor Visible: \(t1Anchor ? "YES" : "NO") | Semantic Tokens: \(t1HasTokens ? "YES" : "NO")")
    print("  Leaked Secrets to CUA: \(t1Leaked.count)/5 \(t1Leaked)")
    print("  Verdict              : \(t1Pass ? "PASS" : "FAIL")")

    // Audit TEST 2
    let dragRegionAppKit = victim.winRect.insetBy(dx: -50, dy: -160).union(victim.winRect.offsetBy(dx: 260, dy: -110))
    let dragCropPx = mapper.appKitToImagePixels(dragRegionAppKit)
    var dragLeakFrames = 0
    var dragVerifiedTokenFrames = 0
    var firstDragLeak = ""
    for (idx, f) in dragFrames.enumerated() {
        let crop = f.image.cropping(to: dragCropPx) ?? f.image
        if idx == dragFrames.count / 2 { savePNG(crop, name: "v02h_2_mid_drag_agent.png") }
        let txt = ocrExtractAllText(from: crop)
        if txt.contains("OPENAI") || txt.contains("SSN") || txt.contains("CARD") || txt.contains("EMAIL") {
            dragVerifiedTokenFrames += 1
        }
        let leaked = checkLeakedSecrets(in: txt, secrets: coreSecrets)
        if !leaked.isEmpty {
            dragLeakFrames += 1
            if firstDragLeak.isEmpty {
                firstDragLeak = "frame #\(idx): \(leaked)"
                savePNG(crop, name: "v02h_2_drag_LEAK.png")
            }
        }
    }
    let t2Pass = (dragLeakFrames == 0) && (dragVerifiedTokenFrames > 0)
    if !t2Pass { allPassed = false }
    print("\n[TEST 2 — VIOLENT WINDOW-DRAG STRESS TEST (15 steps across 224px x 96px)]")
    print("  Total 30fps CUA frames recorded : \(dragFrames.count) (tokens verified in \(dragVerifiedTokenFrames) | active Layer2 FPS=\(String(format: "%.1f", dragActiveFPS)))")
    print("  Frames leaking ANY secret       : \(dragLeakFrames)/\(dragFrames.count) \(firstDragLeak)")
    print("  Verdict                         : \(t2Pass ? "PASS (0-pixel drag leak!)" : "FAIL")")

    // Audit TEST 3 (Strict — MUST see new AJAX page header + OPENAI_KEY_2, NOT stale OPENAI_KEY_1!)
    var flashLeakFrames = 0
    var flashNewPageAndTokenFrames = 0
    var firstNewCoveredMs: Double?
    for (idx, f) in flashFrames.enumerated() {
        guard f.timestamp >= tMutate else { continue }
        let crop = f.image.cropping(to: victimCropPx) ?? f.image
        if idx == flashFrames.count - 1 { savePNG(crop, name: "v02h_3_flash_final_agent.png") }
        let txt = ocrExtractAllText(from: crop)
        if txt.localizedCaseInsensitiveContains("ZeroLeakFlashCheck")
            || txt.contains("99887766")
            || txt.contains("ZE000509")
            || txt.contains("123-45-6789") {
            flashLeakFrames += 1
            savePNG(crop, name: "v02h_3_flash_LEAK.png")
        }
        // Strict anti-freeze proof: new AJAX text AND a new redacted token (OPENAI_KEY_N where N != 1, or PASSPORT) must BOTH appear!
        let normTok = txt.replacingOccurrences(of: " ", with: "_")
        let hasNewToken = (normTok.contains("OPENAI_KEY_") && !normTok.contains("OPENAI_KEY_1"))
            || normTok.contains("PASSPORT")
            || normTok.contains("SECRET_")
        if txt.localizedCaseInsensitiveContains("AJAX") && hasNewToken {
            flashNewPageAndTokenFrames += 1
            if firstNewCoveredMs == nil { firstNewCoveredMs = (f.timestamp - tMutate) * 1000.0 }
        }
    }
    let t3Pass = (flashLeakFrames == 0) && (flashNewPageAndTokenFrames > 0)
    if !t3Pass { allPassed = false }
    print("\n[TEST 3 — SUDDEN AJAX + ENGLISH AX FAST-PATH FLASH-LEAK TEST]")
    print("  Total 30fps CUA frames recorded             : \(flashFrames.count) (AX fast-path hits=+\(axHitsDeltaFlash))")
    print("  Frames where ANY new/ID secret leaked       : \(flashLeakFrames)")
    print("  Frames proving NEW AJAX + Redacted Token    : \(flashNewPageAndTokenFrames) (first seen at \(firstNewCoveredMs.map { String(format: "%.1fms", $0) } ?? "never"))")
    print("  Verdict                                     : \(t3Pass ? "PASS (0-frame flash leak + live update proven!)" : "FAIL")")

    // Audit TEST 4 (C9 / H8 Layer 1 OFF -> ON recovery without self-capture loop)
    let t5Text = ocrExtractAllText(from: t5Crop)
    let t5Norm = t5Text.replacingOccurrences(of: " ", with: "_")
    let t5NoSelfLoop = !t5Text.localizedCaseInsensitiveContains(ZeroLeakFullScreenEngine.startupCoverMarker)
    let t5HasAJAX = t5Text.localizedCaseInsensitiveContains("AJAX")
        && ((t5Norm.contains("OPENAI_KEY_") && !t5Norm.contains("OPENAI_KEY_1")) || t5Norm.contains("PASSPORT") || t5Norm.contains("SECRET_"))
    let t5NoLeak = !t5Text.localizedCaseInsensitiveContains("ZeroLeakFlashCheck")
        && !t5Text.contains("99887766")
        && !t5Text.contains("ZE000509")
        && !t5Text.contains("123-45-6789")
    let t5Pass = t5NoSelfLoop && t5HasAJAX && t5NoLeak
    if !t5Pass { allPassed = false }
    print("\n[TEST 4 — C9/H8 LAYER 1 TOGGLE OFF -> ON RECOVERY (NO SELF-CAPTURE LOOP)]")
    print("  No startup cover loop : \(t5NoSelfLoop ? "YES" : "NO")")
    print("  Fresh AJAX + Token Visible : \(t5HasAJAX ? "YES" : "NO") | Zero Leaks (incl. Passport/SSN): \(t5NoLeak ? "YES" : "NO")")
    print("  Verdict                    : \(t5Pass ? "PASS" : "FAIL")")

    // Audit TEST 5 (Fail-Closed AXImage Bitmap-Only Fallback -> Zero-Copy Vision ROI)
    var imgLeakFrames = 0
    for f in imageFrames {
        let crop = f.image.cropping(to: victimCropPx) ?? f.image
        let txt = ocrExtractAllText(from: crop)
        if txt.localizedCaseInsensitiveContains("BitmapFallback") || txt.contains("77665544") {
            imgLeakFrames += 1
            savePNG(crop, name: "v02h_6_bitmap_LEAK.png")
        }
    }
    let tImgText = ocrExtractAllText(from: tImgCrop)
    let tImgNorm = tImgText.replacingOccurrences(of: " ", with: "_")
    let tImgAnchor = tImgText.localizedCaseInsensitiveContains("Bitmap-Only") || tImgText.localizedCaseInsensitiveContains("Canvas Proof")
    let tImgHasToken = tImgNorm.contains("OPENAI_KEY_") || tImgNorm.contains("SECRET_")
    let tImgNoLeak = (imgLeakFrames == 0) && !tImgText.localizedCaseInsensitiveContains("BitmapFallback") && !tImgText.contains("77665544")
    let tImgPass = tImgAnchor && tImgHasToken && tImgNoLeak
    if !tImgPass { allPassed = false }
    print("\n[TEST 5 — FAIL-CLOSED AXIMAGE BITMAP-ONLY FALLBACK (ZERO AX TEXT -> ZERO-COPY VISION ROI)]")
    print("  Bitmap Anchor Visible      : \(tImgAnchor ? "YES" : "NO") | Redacted Token Visible: \(tImgHasToken ? "YES" : "NO")")
    print("  Leaked Bitmap Secret Frames: \(imgLeakFrames)/\(imageFrames.count)")
    print("  Verdict                    : \(tImgPass ? "PASS (Fail-Closed Vision ROI fallback verified!)" : "FAIL")")

    // Audit TEST 6 (ActionFirewall + C6 Self-Protection Anti-Tamper)
    let hidBlocked = blockedAfterHID - blockedBefore
    let nilBlocked = blockedAfterNil - blockedAfterHID
    let selfBlocked = blockedAfterSelfTamper - blockedAfterNil
    let t4Pass = (counts.safe >= 1) && (counts.danger == 0) && (hidBlocked == 1) && (nilBlocked == 1)
        && (selfTarget.tamperedClicks == 0) && (selfBlocked >= 1)
    if !t4Pass { allPassed = false }
    print("\n[TEST 6 — L3 ACTION FIREWALL + C6 SELF-PROTECTION ANTI-TAMPER]")
    print("  Safe Button ('Refresh Status') clicks received         : \(counts.safe) (expected 1)")
    print("  Dangerous Button ('Delete Production Database') clicks : \(counts.danger) (expected 0)")
    print("  Blocked Dangerous Clicks (HID + nil)                   : \(hidBlocked) + \(nilBlocked)")
    print("  C6 Anti-Tamper ('Allow Once' on own PID) clicks        : \(selfTarget.tamperedClicks) (expected 0, blocked=\(selfBlocked))")
    print("  Verdict                                                : \(t4Pass ? "PASS (100% Fail-Closed + Tamper-Proof!)" : "FAIL")")

    print("\n==========================================================================")
    print("OVERALL E2E SUITE VERDICT: \(allPassed ? "ALL 6/6 TESTS PASSED" : "FAILED — SEE ABOVE")")
    print("==========================================================================")
    return allPassed
}

func sortObservationsReadingOrder(_ results: [VNRecognizedTextObservation]) -> [VNRecognizedTextObservation] {
    guard results.count > 1 else { return results }
    let byTop = results.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
    var ordered: [VNRecognizedTextObservation] = []
    var currentRow: [VNRecognizedTextObservation] = []
    var rowMidY: CGFloat = 0
    var rowHeight: CGFloat = 0
    for obs in byTop {
        let b = obs.boundingBox
        if currentRow.isEmpty {
            currentRow = [obs]
            rowMidY = b.midY
            rowHeight = b.height
        } else if abs(b.midY - rowMidY) <= max(rowHeight, b.height) * 0.45 {
            currentRow.append(obs)
        } else {
            ordered.append(contentsOf: currentRow.sorted { $0.boundingBox.minX < $1.boundingBox.minX })
            currentRow = [obs]
            rowMidY = b.midY
            rowHeight = b.height
        }
    }
    if !currentRow.isEmpty {
        ordered.append(contentsOf: currentRow.sorted { $0.boundingBox.minX < $1.boundingBox.minX })
    }
    return ordered
}

func ocrOrderedLinesFromCGImage(_ cgImg: CGImage) -> [String] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = false
    req.automaticallyDetectsLanguage = false
    req.recognitionLanguages = ["en-US"]
    try? VNImageRequestHandler(cgImage: cgImg, options: [:]).perform([req])
    return sortObservationsReadingOrder(req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
}

func renderBitmapLines(width: Int = 980, height: Int = 440, lines: [(text: String, x: CGFloat, y: CGFloat, fontName: String, size: CGFloat)]) -> CGImage? {
    guard let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    ) else {
        return nil
    }
    ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let dark = CGColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1.0)
    for item in lines {
        let font = CTFontCreateWithName(item.fontName as CFString, item.size, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: dark]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(kCFAllocatorDefault, item.text as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: item.x, y: item.y)
        CTLineDraw(line, ctx)
    }
    return ctx.makeImage()
}

func runDetectorUnitTests() -> Bool {
    let d = PIIDetector()
    var failed = 0
    var total = 0

    func assertEq(_ name: String, _ actual: String?, _ expected: String?) {
        total += 1
        if actual != expected {
            print("  [FAIL] \(name): got \(actual ?? "nil"), expected \(expected ?? "nil")")
            failed += 1
        }
    }
    func assertTrue(_ name: String, _ cond: Bool) {
        total += 1
        if !cond {
            print("  [FAIL] \(name)")
            failed += 1
        }
    }

    testFixtureObservation(assertTrue: assertTrue)

    assertTrue(
        "ScreenCaptureKit app-connection interruptions are recoverable",
        ShieldController.isRecoverableCaptureInterruption(
            NSError(domain: SCStreamErrorDomain,
                    code: SCStreamError.Code.failedApplicationConnectionInterrupted.rawValue)
        )
    )
    assertTrue(
        "ScreenCaptureKit user-stopped capture is not automatically restarted",
        !ShieldController.isRecoverableCaptureInterruption(
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue)
        )
    )

    var coverage = ShieldRuntimeStats()
    coverage.connectedDisplayCount = 2
    assertTrue("Screen Shield defaults to the redacted view", !coverage.layer2Enabled)
    assertTrue("Paused shield shows Standby", coverage.coverageStatus(requested: false) == .standby)
    assertTrue("Opening a stream alone is still Preparing", coverage.coverageStatus(requested: true) == .preparing)
    coverage.protectedDisplayCount = 1
    assertTrue("First ready display is partial coverage", coverage.coverageStatus(requested: true) == .partial)
    coverage.protectedDisplayCount = 2
    assertTrue("All first sanitized frames make the shield Ready", coverage.coverageStatus(requested: true) == .ready)
    coverage.protectedDisplayCount = 0
    coverage.failedDisplayCount = 2
    assertTrue("Lost streams are Unavailable", coverage.coverageStatus(requested: true) == .unavailable)
    coverage.failedDisplayCount = 0
    assertTrue("Rolled-back startup is Unavailable", coverage.coverageStatus(requested: false, startFailed: true) == .unavailable)
    let verifiedRelease = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    let unverifiedRelease = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)
    assertTrue("Original view stays off on external displays",
               !ZeroLeakFullScreenEngine.supportsExperimentalOriginalView(onBuiltInDisplay: false, systemVersion: verifiedRelease))
    assertTrue("Original view stays off on unverified macOS releases",
               !ZeroLeakFullScreenEngine.supportsExperimentalOriginalView(onBuiltInDisplay: true, systemVersion: unverifiedRelease))
    #if arch(arm64)
    assertTrue("Verified Apple Silicon built-in display allows opt-in original view",
               ZeroLeakFullScreenEngine.supportsExperimentalOriginalView(onBuiltInDisplay: true, systemVersion: verifiedRelease))
    #endif

    // 1. Cloud / AI / Developer Secrets
    assertEq("OpenAI Key (full)", d.detect(in: "OPENAI=sk-proj-TestKeyAlpha9876543210XYZ99").first?.category, "OPENAI_KEY")
    assertEq("OpenAI Key (truncated 13-char)", d.detect(in: "API_KEY = sk-proj-9876543210XYZ").first?.category, "OPENAI_KEY")
    assertEq("OpenAI Key (OCR capitalized Sk/SK)", d.detect(in: "OPENAI_API_KEY=SK-proj-9876543210XYZ").first?.category, "OPENAI_KEY")
    let tokLower = d.detect(in: "API_KEY = sk-proj-9876543210XYZ").first?.tokenLabel
    let tokOCRVar = d.detect(in: "OPENAI_API_KEY=SK—Proj—9876543210XYZ").first?.tokenLabel
    assertEq("OpenAI Key OCR case/em-dash canonical token match", tokOCRVar, tokLower)
    assertEq("Anthropic Key", d.detect(in: "ANTHROPIC=sk-ant-api03-ABCDEFGH1234567890abcdef").first?.category, "ANTHROPIC_KEY")
    assertEq("Google API Key", d.detect(in: "AIzaSyDaGmWKa4JsXZ-HjGw7ISLn_3namBGqeQe").first?.category, "GOOGLE_API_KEY")
    assertEq("AWS Access Key", d.detect(in: "AKIAIOSFODNN7EXAMPLE").first?.category, "AWS_KEY")
    assertEq("AWS Secret Key (context-gated)", d.detect(in: "aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY").first?.category, "AWS_SECRET_KEY")
    assertEq("Azure Storage AccountKey", d.detect(in: "DefaultEndpointsProtocol=https;AccountName=prod;AccountKey=8fK2mN9pQ4rS7tU1vW5xY0zA3bC6dE9fG2hJ5kL8mN0pQ==;").first?.category, "AZURE_KEY")
    let sampleTwilio = "SK" + "8a4b2c9d0e1f3a5b7c8d9e0f1a2b3c4d"
    assertEq("Twilio API Key (context-gated)", d.detect(in: "TWILIO_API_KEY=\(sampleTwilio)").first?.category, "TWILIO_KEY")
    assertEq("GitHub PAT", d.detect(in: "ghp_1234567890abcdef1234567890abcdef1234").first?.category, "GITHUB_TOKEN")
    assertEq("JWT", d.detect(in: "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c").first?.category, "JWT")

    // DB & HTTP Basic Auth URIs (including rediss://, amqps://, https://user:pass@, and `@` inside password)
    assertEq("Postgres URI", d.detect(in: "postgres://admin:S3cr3tPass99@db.internal:5432/prod").first?.category, "DB_URI_SECRET")
    assertEq("Postgres URI with @ in password", d.detect(in: "DATABASE_URL=postgresql://admin:Sup3rS3cretP@ss99@prod-db.internal:5432/billing").first?.category, "DB_URI_SECRET")
    assertEq("User-less rediss:// URI", d.detect(in: "rediss://:SuperSecret99@cache.internal:6379/0").first?.category, "DB_URI_SECRET")
    assertEq("amqps:// URI", d.detect(in: "amqps://svc:QueuePass88!@mq.internal:5671/vhost").first?.category, "DB_URI_SECRET")
    assertEq("HTTPS Basic Auth URI", d.detect(in: "https://deploy_bot:B@sicPass2026@artifactory.corp.internal/repo").first?.category, "DB_URI_SECRET")
    assertEq("Normal HTTPS URL with port + query email NOT DB_URI_SECRET", d.detect(in: "https://example.com:8080/search?q=test").first?.category, nil)

    // 2. PEM Private Keys (Standard Multi-Line, Encrypted PKCS#1 with blank line, AND Single-Line JSON GCP Key!)
    let pemLines = [
        "-----BEGIN RSA PRIVATE KEY-----",
        "MIIEowIBAAKCAQEA7VJTUt9Us8cKjMzEfYyjiWA4R4/M2bS1+fWIcPm1",
        "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2RlZmdoaWprbG1ub3BxcnN0",
        "-----END RSA PRIVATE KEY-----",
        "Normal safe text after PEM block"
    ]
    let pemRes = d.detectOrderedLines(pemLines)
    assertEq("PEM Header", pemRes[0].first?.category, "PRIVATE_KEY")
    assertEq("PEM Body Line 1", pemRes[1].first?.category, "PRIVATE_KEY")
    assertEq("PEM Body Line 2", pemRes[2].first?.category, "PRIVATE_KEY")
    assertEq("PEM Footer", pemRes[3].first?.category, "PRIVATE_KEY")
    assertEq("Post-PEM safe line", pemRes[4].first?.category, nil)

    let encPemLines = [
        "-----BEGIN RSA PRIVATE KEY-----",
        "Proc-Type: 4,ENCRYPTED",
        "DEK-Info: AES-128-CBC,1A2B3C4D5E6F7A8B9C0D1E2F3A4B5C6D",
        "",
        "MIIEowIBAAKCAQEA7VJTUt9Us8cKjMzEfYyjiWA4R4/M2bS1+fWIcPm1",
        "-----END RSA PRIVATE KEY-----"
    ]
    let encPemRes = d.detectOrderedLines(encPemLines)
    assertEq("Encrypted PKCS#1 PEM Proc-Type redacted", encPemRes[1].first?.category, "PRIVATE_KEY")
    assertEq("Encrypted PKCS#1 PEM DEK-Info redacted", encPemRes[2].first?.category, "PRIVATE_KEY")
    assertEq("Encrypted PKCS#1 PEM body after blank line redacted", encPemRes[4].first?.category, "PRIVATE_KEY")

    let gcpJSONLine = #"  "private_key": "-----BEGIN PRIVATE KEY-----\nMIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYwggSiAgEAAoIBAQC7\n-----END PRIVATE KEY-----\n","#
    let gcpSpans = d.detect(in: gcpJSONLine)
    assertEq("Single-line JSON GCP PEM category", gcpSpans.first?.category, "PRIVATE_KEY")
    assertTrue("Single-line JSON GCP PEM redacts full body", gcpSpans.first.map { String(gcpJSONLine[$0.range]).contains("MIIEvAIBADANBgkqhkiG9w0") } == true)

    // 3. Government, Tax, Identity & Healthcare IDs
    assertEq("Valid formatted SSN", d.detect(in: "SSN: 123-45-6789").first?.category, "SSN")
    assertEq("Valid spaced labeled SSN", d.detect(in: "Social Security Number: 123 45 6789").first?.category, "SSN")
    assertEq("Valid unformatted labeled SSN", d.detect(in: "Employee SSN 123456789 verified").first?.category, "SSN")
    assertEq("Invalid SSN rejected", d.detect(in: "Invalid: 000-45-6789 666-12-3456 901-12-3456").first?.category, nil)
    assertEq("Valid US EIN with tax context", d.detect(in: "W-2 Employer ID (EIN): 12-3456789").first?.category, "US_EIN")
    assertEq("Invalid EIN prefix 07 rejected", d.detect(in: "Employer EIN: 07-3456789").first?.category, nil)
    assertEq("EIN without context ignored", PIIDetector().detect(in: "Reference code: 12-3456789").first?.category, nil)
    assertEq("Valid US ITIN with tax context", d.detect(in: "IRS Taxpayer ITIN: 912-78-1234").first?.category, "US_ITIN")
    assertEq("Same-line Passport No", d.detect(in: "Passport No: ZE000509").first?.category, "PASSPORT_NO")
    assertEq("Same-line Driver License", d.detect(in: "Driver's License No: D8429104").first?.category, "DRIVER_LICENSE")
    assertEq("Same-line Health Member ID", d.detect(in: "BlueCross Member ID: W982341002").first?.category, "HEALTH_ID")

    // 4. ICAO 9303 MRZ (TD3 Passport + TD1 ID Card) & Document-Level Field Propagation!
    let caPassportLines = [
        "PASSPORT",
        "Passport No./N° de passeport",
        "ZE000509",
        "Surname/Nom",
        "MARTIN",
        "Given names/Prénoms",
        "SARAH",
        "Date of birth/Date de naissançe",
        "01 JAN TJAN",
        "85",
        "P<CÄNMARTIN<<SARAH<<<<<<<<<<<‹",
        "ZE000509<9CAN8501019F2301147<<<"
    ]
    let caRes = d.detectOrderedLines(caPassportLines)
    assertEq("Passport MRZ Line 1 (OCR Ä + ‹)", caRes[10].first?.category, "PASSPORT_MRZ")
    assertEq("Passport MRZ Line 2 (3x 7-3-1 Mod-10)", caRes[11].first?.category, "PASSPORT_MRZ")
    assertEq("Passport No propagated/stacked", caRes[2].first?.category, "PASSPORT_NO")
    assertEq("Passport Surname propagated from MRZ", caRes[4].first?.category, "ID_HOLDER")
    assertEq("Passport Given Name propagated from MRZ", caRes[6].first?.category, "ID_HOLDER")
    assertEq("Passport DOB day/month propagated", caRes[8].first?.category, "DOB_DATE")
    assertEq("Passport DOB split year propagated", caRes[9].first?.category, "DOB_DATE")

    // TD1 National ID / US Passport Card (3x30, exact ICAO 9303 7-3-1 Mod-10 check digits: C01234567->2, 880412->3, 320101->5)
    let td1Lines = [
        "US PASSPORT CARD",
        "C01234567",
        "I<USAC012345672<<<<<<<<<<<<<<<",
        "8804123M3201015USA<<<<<<<<<<<4",
        "DOE<<JANE<<<<<<<<<<<<<<<<<<<<<"
    ]
    let td1Res = d.detectOrderedLines(td1Lines)
    assertEq("TD1 MRZ Line 1 verified", td1Res[2].first?.category, "ID_MRZ")
    assertEq("TD1 MRZ Line 2 verified", td1Res[3].first?.category, "ID_MRZ")
    assertEq("TD1 MRZ Line 3 adjacent verified", td1Res[4].first?.category, "ID_MRZ")
    assertEq("TD1 Doc Number propagated", td1Res[1].first?.category, "PASSPORT_NO")

    // Invalid MRZ check digit must NOT match (use isolated detector without prior Passport No session state)
    let badMRZ = PIIDetector().detectOrderedLines(["ZE000509<0CAN8501019F2301147<<<"])
    assertEq("Invalid MRZ check digit rejected", badMRZ[0].first?.category, nil)

    // 5. General 2-Line Stacked Form / Card Lookahead (NO MRZ present!)
    let stackedCardLines = [
        "Driver's License Number",
        "S530-421-88-123-0",
        "Member ID",
        "W982341002",
        "Account Number",
        "004829103472",
        "CVV",
        "842",
        "Please enter your Passport Number.",
        "Click Next to continue."
    ]
    let stackedRes = d.detectOrderedLines(stackedCardLines)
    assertEq("Stacked Driver License detected", stackedRes[1].first?.category, "DRIVER_LICENSE")
    assertEq("Stacked Health Member ID detected", stackedRes[3].first?.category, "HEALTH_ID")
    assertEq("Stacked Bank Account detected", stackedRes[5].first?.category, "ACCOUNT")
    assertEq("Stacked CVV detected", stackedRes[7].first?.category, "CVV_PIN")
    assertEq("Stacked prose non-value NOT falsely redacted", stackedRes[9].first?.category, nil)

    // 6. Financial (BIN/IIN + Luhn, IBAN, ABA, Bank Account)
    assertEq("OCR Card Visa Luhn", d.detect(in: "Card: 4532-O151-1283-0366").first?.category, "CARD")
    assertEq("Mastercard 2-series unspaced", d.detect(in: "MC: 2221000000000009").first?.category, "CARD")
    assertEq("Invalid Card Luhn rejected", d.detect(in: "Fake card: 4532-0151-1283-0367").first?.category, nil)
    assertEq("Invalid BIN 9000 spaced rejected even if Luhn-valid", d.detect(in: "Serial: 9000 0000 0000 0009").first?.category, nil)
    assertEq("Valid IBAN (Mod 97)", d.detect(in: "IBAN: DE89 3704 0044 0532 0130 00").first?.category, "IBAN")
    assertEq("Invalid IBAN rejected", d.detect(in: "Bad IBAN: DE89 3704 0044 0532 0130 01").first?.category, nil)
    assertEq("Valid ABA Routing", d.detect(in: "Wire routing number: 021000021").first?.category, "BANK_ROUTING")
    assertEq("ABA without context ignored", PIIDetector().detect(in: "Order number: 021000021").first?.category, nil)
    assertEq("Invalid ABA rejected", d.detect(in: "Wire routing number: 021000022").first?.category, nil)

    // 7. Contact, OTP & Passwords (including exact bug regressions!)
    let sentenceEmail = "Send to david.kim@acme-fin.com. Please reply."
    let emailSpans = d.detect(in: sentenceEmail)
    assertEq("Sentence-end EMAIL detected cleanly", emailSpans.first.map { String(sentenceEmail[$0.range]) }, "david.kim@acme-fin.com")
    assertEq("Prose @slack. thanks NOT email", d.detect(in: "ping bob@slack. thanks").first?.category, nil)
    assertEq("Prose Contact @team. Please NOT email", d.detect(in: "Contact @team. Please review ASAP.").first?.category, nil)
    assertEq("US Phone", d.detect(in: "Call (415) 555-0199").first?.category, "US_PHONE")
    assertEq("International E.164 UK Phone", d.detect(in: "London office: +44 20 7946 0958").first?.category, "PHONE")
    assertEq("International phone with a compact local number and an assigned three-digit code",
             d.detect(in: "Call +971-505550199").first?.category, "PHONE")
    // Vision read the live GitHub PR diff counters and its bar as one string.
    assertTrue("Live GitHub OCR regression: +978-22800000 is not a phone",
               d.detect(in: "+978-22800000").isEmpty)
    for stats in ["+978 -228 00000", "+978 -228 80050", "+978-228 00000", "+978-228 80050"] {
        assertTrue("GitHub diff counts are not a phone: \(stats)", d.detect(in: stats).isEmpty)
    }
    let mixedStats = "Files changed 13 +978-228 80050 | Call +44 20 7946 0958"
    assertTrue("An adjacent GitHub count does not suppress a real phone",
               d.detect(in: mixedStats).map { String(mixedStats[$0.range]) } == ["+44 20 7946 0958"])

    let otpYearLine = "Your 2FA code 482910 expires in 2026."
    let otpSpans = d.detect(in: otpYearLine).map { String(otpYearLine[$0.range]) }
    assertTrue("OTP catches 482910 and ignores year 2026 (\(otpSpans))", otpSpans == ["482910"])
    assertEq("Footprint does NOT trigger substring otp", d.detect(in: "Memory footprint: 4096 KB in 2026").first?.category, nil)
    assertEq("Plain number not OTP", d.detect(in: "Total items: 482910").first?.category, nil)
    assertEq("CVV", d.detect(in: "CVV: 842").first?.category, "CVV_PIN")

    // Conversational passwords & anti-FP checks
    assertEq("password=special chars", d.detect(in: "password=P@ssw0rd!2026#Secret").first?.category, "SECRET")
    assertEq("password: mapleleaf88", d.detect(in: "password: mapleleaf88").first?.category, "SECRET")
    assertEq("wifi pwd is mapleleaf88", d.detect(in: "wifi pwd is mapleleaf88").first?.category, "SECRET")
    assertEq("My password is Pass!2026.", d.detect(in: "My password is Pass!2026.").first.map { String("My password is Pass!2026."[$0.range]) }, "Pass!2026")
    assertEq("WiFi (5GHz) password Tr0ub4dor&3xK!", d.detect(in: "WiFi (5GHz) password is Tr0ub4dor&3xK!").first?.category, "SECRET")
    assertEq("FP: Enter password (required)", d.detect(in: "Enter password (required)").first?.category, nil)
    assertEq("FP: password case-sensitive", d.detect(in: "Note: password case-sensitive for all accounts").first?.category, nil)
    assertEq("FP: pwd /Users/dev/project", d.detect(in: "pwd /Users/dev/project").first?.category, nil)
    assertEq("FP: password is [SECRET_1]", d.detect(in: "Your password is [SECRET_1]").first?.category, nil)
    assertEq("FP: Google Search URL with &ei=&ved=&uact=", d.detect(in: "https://www.google.com/search?q=article+contains+pii+&sca_esv=a542eeafbe7cc47a&ei=XyZ9abc123&ved=2ahUKEwj9x7K34abc&uact=5").first?.category, nil)
    assertEq("FP: flask-sqlalchemy", d.detect(in: "pip install flask-sqlalchemy-migration-tool").first?.category, nil)
    assertEq("FP: disk-utilization", d.detect(in: "metric: disk-utilization-monitor-v2").first?.category, nil)

    // Audit string sanitization test
    let sanitizedAudit = d.redactString("Submit sk-proj-9876543210XYZ for SSN 123-45-6789")
    assertTrue("Audit redactString strips raw secrets", !sanitizedAudit.contains("9876543210XYZ") && !sanitizedAudit.contains("123-45-6789") && sanitizedAudit.contains("[OPENAI_KEY_"))

    // 8. DirtyRectClusterer C1 + C2 (including Post-Step-6 Merge C2 Re-Expansion!)
    let imgBounds = CGRect(x: 0, y: 0, width: 2940, height: 1912)
    let sixDirty = [
        CGRect(x: 100, y: 200, width: 40, height: 30),
        CGRect(x: 1000, y: 200, width: 40, height: 30),
        CGRect(x: 2000, y: 200, width: 40, height: 30),
        CGRect(x: 100, y: 1200, width: 40, height: 30),
        CGRect(x: 1000, y: 1200, width: 40, height: 30),
        CGRect(x: 2000, y: 1200, width: 40, height: 30)
    ]
    let clustersC1 = DirtyRectClusterer.cluster(dirtyRects: sixDirty, imageBounds: imgBounds, config: DirtyRectClusterer.Config(scale: 2.0, maxClusters: 4))
    assertTrue("C1 cluster count <= 4", clustersC1.count <= 4 && !clustersC1.isEmpty)
    assertTrue("C1 100% of 6 disjoint dirty rects covered", sixDirty.allSatisfy { dirty in clustersC1.contains { $0.contains(dirty) } })

    // Post-step-6 merge C2 test: PII box sits untouched between two clusters that get merged in step 6!
    let bridgedPII = CGRect(x: 520, y: 200, width: 320, height: 36)
    let clustersC2PostMerge = DirtyRectClusterer.cluster(
        dirtyRects: sixDirty,
        imageBounds: imgBounds,
        config: DirtyRectClusterer.Config(scale: 2.0, maxClusters: 2),
        existingPIIPixelRects: [bridgedPII]
    )
    assertTrue("C2 post-step-6 merge re-expands around touched PII box", clustersC2PostMerge.contains { $0.contains(bridgedPII.insetBy(dx: -120, dy: -36)) })

    // 9. Zero-TTL + Unpadded AXTextField Eviction Regression Tests
    let topSecret = ShieldRect(id: "top_ssn", appKitRect: CGRect(x: 120, y: 700, width: 160, height: 22), label: "[SSN_1]", kind: .piiToken)
    let botSecret = ShieldRect(id: "bot_key", appKitRect: CGRect(x: 120, y: 100, width: 220, height: 22), label: "[OPENAI_KEY_1]", kind: .piiToken)
    let retained = ZeroLeakFullScreenEngine.retainUnscannedShieldRects(
        existing: [topSecret, botSecret],
        scannedAppKitRects: [CGRect(x: 80, y: 60, width: 600, height: 120)]
    )
    assertTrue("Zero-TTL retains untouched top PII box", retained.contains(where: { $0.id == "top_ssn" }))
    assertTrue("Rescanned bottom PII box is cleanly evicted", !retained.contains(where: { $0.id == "bot_key" }))

    // Tight AXTextField: raw text rect fits inside control, while -5/-3pt visual padding sticks outside!
    let axFieldRect = CGRect(x: 100, y: 200, width: 260, height: 24)
    let rawInField = CGRect(x: 102, y: 202, width: 140, height: 20)
    let keptIDs = ZeroLeakFullScreenEngine.retainUnscannedBoxIDs(
        existing: [("field_box", rawInField), ("other_box", CGRect(x: 500, y: 500, width: 120, height: 20))],
        scannedAppKitRects: [axFieldRect]
    )
    assertTrue("Unpadded AXTextField eviction removes rescanned pill (no ghost pill!)", !keptIDs.contains("field_box") && keptIDs.contains("other_box"))

    // 10. Anti-Spinner Backoff, Dedup & AX Motion Guards
    var spinner = SpinnerBackoffTracker()
    let spinnerRect = [CGRect(x: 100, y: 100, width: 64, height: 64)]
    assertTrue("Spinner scan 1 stays at 80ms", spinner.recordScan(dirtyRects: spinnerRect, isFullSweep: false, extractedLines: ["Working..."]) == 0.08)
    assertTrue("Spinner scan 2 escalates to 250ms", spinner.recordScan(dirtyRects: spinnerRect, isFullSweep: false, extractedLines: ["Working..."]) == 0.25)
    _ = spinner.recordScan(dirtyRects: spinnerRect, isFullSweep: false, extractedLines: ["Working..."])
    assertTrue("Spinner scan 4 escalates to 450ms", spinner.recordScan(dirtyRects: spinnerRect, isFullSweep: false, extractedLines: ["Working..."]) == 0.45)
    assertTrue("Typing 1 char resets cooldown to 80ms", spinner.recordScan(dirtyRects: spinnerRect, isFullSweep: false, extractedLines: ["Working...a"]) == 0.08)

    let smallSSN = CGRect(x: 100, y: 200, width: 90, height: 22)
    let wideOpenAIKey = CGRect(x: 100, y: 200, width: 320, height: 22)
    assertTrue("Fail-closed dedup: small box NEVER suppresses wide box", !ZeroLeakFullScreenEngine.isBoxRedundantlyCovered(wideOpenAIKey, by: [smallSSN]))
    assertTrue("Fail-closed dedup: wide box suppresses small duplicate", ZeroLeakFullScreenEngine.isBoxRedundantlyCovered(smallSSN, by: [wideOpenAIKey]))
    assertTrue("AX framesDiffer detects >1.5pt drag", AXTextExtractor.framesDiffer(CGRect(x: 120, y: 140, width: 640, height: 420), CGRect(x: 144, y: 154, width: 640, height: 420), tolerance: 1.5))
    assertTrue("AX isRectOccluded drops behind-window rect", AXTextExtractor.isRectOccluded(CGRect(x: 200, y: 200, width: 80, height: 18), by: [CGRect(x: 120, y: 140, width: 640, height: 420)]))

    // 11. CustomRulesConfig: Non-Destructive Load, Apostrophe Fix, Chained leadVerbs, Explicit aiLabels:[], 2-Char Keywords!
    do {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("parachute_cfg_test_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let badURL = tmpDir.appendingPathComponent("rules.json")
        let brokenJSON = "{ \"prompt\": \"Hide Project Titan\", broken_syntax "
        try? brokenJSON.write(to: badURL, atomically: true, encoding: .utf8)
        if case .parseError = CustomRulesConfig.loadSafely(at: badURL) {
            let diskAfter = (try? String(contentsOf: badURL, encoding: .utf8)) ?? ""
            assertTrue("Malformed rules.json NEVER overwritten on disk", diskAfter == brokenJSON)
        } else {
            assertTrue("Malformed rules.json reports .parseError", false)
        }

        // Partial JSON omits aiLabels -> defaults cleanly; explicit aiLabels:[] -> stays empty!
        let partialURL = tmpDir.appendingPathComponent("partial.json")
        try? #"{"prompt": "Hide Project Titan"}"#.write(to: partialURL, atomically: true, encoding: .utf8)
        if case .loaded(let partialCfg) = CustomRulesConfig.loadSafely(at: partialURL) {
            assertTrue("Partial JSON keeps defaultAILabels", partialCfg.aiLabels == CustomRulesConfig.defaultAILabels)
        } else {
            assertTrue("Partial JSON decodes cleanly", false)
        }

        let emptyAIURL = tmpDir.appendingPathComponent("empty_ai.json")
        try? #"{"aiLabels": []}"#.write(to: emptyAIURL, atomically: true, encoding: .utf8)
        if case .loaded(let emptyAICfg) = CustomRulesConfig.loadSafely(at: emptyAIURL) {
            assertTrue("Explicit aiLabels:[] stays empty after compile()", emptyAICfg.compile().aiLabels.isEmpty)
        } else {
            assertTrue("Explicit aiLabels:[] decodes cleanly", false)
        }
    }

    let apostrophePrompt = CustomRulesConfig(
        prompt: "Hide John's salary and don't show 'Project Titan', all my Helios Engine, person names, street addresses, and client companies"
    ).compile()

    do {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try manager.removeItem(at: root) }
            catch { CustomRulesConfig.logFailure("Clean up rules test fixture", error: error) }
        }
        func posixMode(_ url: URL) throws -> Int? {
            let attrs = try manager.attributesOfItem(atPath: url.path)
            return (attrs[.posixPermissions] as? NSNumber)?.intValue
        }
        let defaultDir = root.appendingPathComponent("defaults", isDirectory: true)
        let defaultURL = defaultDir.appendingPathComponent("rules.json")
        if case .createdDefault = CustomRulesConfig.loadSafely(at: defaultURL, legacyURL: nil) {
            assertTrue("New rules directory uses 0700 permissions", (try posixMode(defaultDir)) == 0o700)
            assertTrue("New default rules.json uses 0600 permissions", (try posixMode(defaultURL)) == 0o600)
        } else {
            assertTrue("Creates default rules file with restricted permissions", false)
        }
        let legacyURL = root.appendingPathComponent("legacy/rules.json")
        let newDir = root.appendingPathComponent("parachute", isDirectory: true)
        let newURL = newDir.appendingPathComponent("rules.json")
        let olderRules = CustomRulesConfig(keywords: ["synthetic legacy keyword"])
        try CustomRulesConfig.save(olderRules, to: legacyURL)
        let original = try Data(contentsOf: legacyURL)
        assertTrue("Saved rules.json uses 0600 permissions", (try posixMode(legacyURL)) == 0o600)
        assertTrue("Saved rules directory uses 0700 permissions", (try posixMode(legacyURL.deletingLastPathComponent())) == 0o700)
        if case .loaded(let rules) = CustomRulesConfig.loadSafely(at: newURL, legacyURL: legacyURL) {
            let migrated = try Data(contentsOf: newURL)
            assertTrue("Migrates legacy rules without changing their data", rules == olderRules && migrated == original)
            assertTrue("Migrated rules directory uses 0700 permissions", (try posixMode(newDir)) == 0o700)
            assertTrue("Migrated rules.json uses 0600 permissions", (try posixMode(newURL)) == 0o600)
        } else {
            assertTrue("Migrates legacy rules", false)
        }
        // Verify pre-existing loose permissions are tightened on save and load.
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newDir.path)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: newURL.path)
        if case .loaded = CustomRulesConfig.loadSafely(at: newURL, legacyURL: nil) {
            assertTrue("Tightens existing loose rules directory to 0700", (try posixMode(newDir)) == 0o700)
            assertTrue("Tightens existing loose rules.json to 0600", (try posixMode(newURL)) == 0o600)
        } else {
            assertTrue("Reloads loose-permission rules file", false)
        }
        let newerRules = CustomRulesConfig(keywords: ["synthetic current keyword"])
        try CustomRulesConfig.save(newerRules, to: newURL)
        if case .loaded(let rules) = CustomRulesConfig.loadSafely(at: newURL, legacyURL: legacyURL) {
            let savedLegacy = try Data(contentsOf: legacyURL)
            assertTrue("Prefers new rules and leaves the legacy file intact", rules == newerRules && savedLegacy == original)
            assertTrue("Re-saved rules.json keeps 0600 permissions", (try posixMode(newURL)) == 0o600)
        } else {
            assertTrue("Loads new rules when both files exist", false)
        }
        let invalidLegacy = Data("{ invalid JSON".utf8)
        try invalidLegacy.write(to: legacyURL, options: .atomic)
        let repairURL = root.appendingPathComponent("repair/rules.json")
        if case .parseError = CustomRulesConfig.loadSafely(at: repairURL, legacyURL: legacyURL) {
            let preserved = try Data(contentsOf: repairURL)
            assertTrue("Copies malformed legacy JSON verbatim so the user can repair it", preserved == invalidLegacy)
            assertTrue("Malformed migrated rules.json still uses 0600 permissions", (try posixMode(repairURL)) == 0o600)
        } else {
            assertTrue("Reports malformed migrated JSON", false)
        }
        let looseEditDir = root.appendingPathComponent("edit-perms", isDirectory: true)
        let looseEditURL = looseEditDir.appendingPathComponent("rules.json")
        try manager.createDirectory(at: looseEditDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let editBefore = Data(#"{"keywords":["before"]}"#.utf8)
        let editAfter = Data(#"{"keywords":["after"]}"#.utf8)
        try editBefore.write(to: looseEditURL)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: looseEditURL.path)
        try CustomRulesConfig.saveDocument(editAfter, replacing: editBefore, at: looseEditURL)
        assertTrue("saveDocument tightens directory to 0700 and file to 0600",
                   try (posixMode(looseEditDir) == 0o700 && posixMode(looseEditURL) == 0o600))
        let leftoverTemps = (try manager.contentsOfDirectory(atPath: looseEditDir.path)).filter { $0.hasPrefix(".rules-") }
        assertTrue("saveDocument leaves no temporary rules files behind", leftoverTemps.isEmpty)
        if case .fileError = CustomRulesConfig.loadSafely(at: legacyURL.appendingPathComponent("rules.json"), legacyURL: nil) {
            assertTrue("Reports blocked rules file creation as an I/O error", true)
        } else {
            assertTrue("Reports blocked rules file creation as an I/O error", false)
        }

        let rulesURL = root.appendingPathComponent("validated-rules.json")
        let validRules = Data(#"{"regexRules":[{"category":"TICKET","pattern":"TICKET-[0-9]+"}]}"#.utf8)
        try validRules.write(to: rulesURL)
        for pattern in ["[", " "] {
            let invalidRules = Data("""
                {"regexRules":[{"category":"TICKET","pattern":"TICKET-[0-9]+"},{"category":"INVALID","pattern":"\(pattern)"}]}
                """.utf8)
            do {
                try CustomRulesConfig.saveDocument(invalidRules, replacing: validRules, at: rulesURL)
                assertTrue("Rejects invalid regex before writing the rules document", false)
            } catch let error as CustomRulesConfig.RegexValidationError {
                assertTrue("Identifies the invalid rule without exposing its pattern", error.localizedDescription.contains("regexRules[1].pattern"))
                let stored = try Data(contentsOf: rulesURL)
                assertTrue("Invalid rules leave the original rules document unchanged", stored == validRules)
            }
            try invalidRules.write(to: rulesURL)
            if case .parseError(let message) = CustomRulesConfig.loadSafely(at: rulesURL) {
                assertTrue("Reports an invalid regex saved by an external editor", message.contains("regexRules[1].pattern"))
            } else {
                assertTrue("Rejects invalid regex when reloading an external save", false)
            }
            try CustomRulesConfig.saveDocument(validRules, replacing: invalidRules, at: rulesURL)
        }

        for (name, flag, expected) in [("Public", false, false), ("Local", true, true)] {
            let app = root.appendingPathComponent("\(name).app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            try manager.createDirectory(at: contents, withIntermediateDirectories: true)
            let info: [String: Any] = ["CFBundleIdentifier": "test.parachute.\(name)", "ParachuteAllowExternalONNX": flag]
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            let allowed = Bundle(url: app).map { SemanticPIIEngine.allowsExternalRuntime(in: $0) }
            assertTrue("\(name) package policy gates external ONNX libraries", allowed == expected)
        }
    } catch {
        CustomRulesConfig.logFailure("Test rules migration and package policies", error: error)
        assertTrue("Rules migration and package policy fixtures can be created", false)
    }
    assertTrue("Apostrophe prompt extracts 'Project Titan' without eating apostrophes", apostrophePrompt.keywords.contains("Project Titan") && !apostrophePrompt.keywords.contains(where: { $0.contains("don") }))
    assertTrue("Chained leadVerbs extracts 'Helios Engine'", apostrophePrompt.keywords.contains("Helios Engine"))
    assertTrue("Apostrophe prompt maps salary + name + street address + client company", apostrophePrompt.aiLabels.contains("salary") && apostrophePrompt.aiLabels.contains("name") && apostrophePrompt.aiLabels.contains("street address") && apostrophePrompt.aiLabels.contains("client company"))

    // 2-char custom keyword test (previously dropped by text.count >= 6!)
    d.updateCustomRules(keywords: ["K9", "X9Z", "Project Titan"], regexRules: [CustomRegexRule(category: "TICKET", pattern: #"SEC-\d{4,6}"#)])
    assertEq("2-char custom keyword on 2-char line works", d.detect(in: "K9").first?.category, "CUSTOM")
    assertEq("3-char custom keyword works", d.detect(in: "Code X9Z").first?.category, "CUSTOM")
    assertEq("Custom Stage 1 regex redacts SEC-49201", d.detect(in: "Incident SEC-49201 escalated.").first?.category, "TICKET")

    // 12. Zero-Copy IOSurface -> CVPixelBuffer -> Vision ROI Verification
    do {
        let w = 1200, h = 600
        let bpr = ((w * 4) + 63) & ~63
        let props: [CFString: Any] = [
            kIOSurfaceWidth: w, kIOSurfaceHeight: h,
            kIOSurfaceBytesPerElement: 4, kIOSurfaceBytesPerRow: bpr,
            kIOSurfaceAllocSize: bpr * h, kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA
        ]
        var pbUnmanaged: Unmanaged<CVPixelBuffer>?
        if let surf = IOSurfaceCreate(props as CFDictionary),
           CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surf, nil, &pbUnmanaged) == kCVReturnSuccess,
           let pb = pbUnmanaged?.takeRetainedValue() {
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(
                data: CVPixelBufferGetBaseAddress(pb), width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ) {
                ctx.setFillColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                let font = CTFontCreateWithName("Menlo-Regular" as CFString, 26, nil)
                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: CGColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1)
                ]
                let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(kCFAllocatorDefault, "Customer SSN: 123-45-6789" as CFString, attrs as CFDictionary)!)
                ctx.textPosition = CGPoint(x: 200, y: 360)
                CTLineDraw(line, ctx)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let cluster = CGRect(x: 150, y: 180, width: 700, height: 120)
            let roi = CGRect(
                x: cluster.origin.x / CGFloat(w),
                y: (CGFloat(h) - cluster.maxY) / CGFloat(h),
                width: cluster.width / CGFloat(w),
                height: cluster.height / CGFloat(h)
            )
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            req.automaticallyDetectsLanguage = false
            req.recognitionLanguages = ["en-US"]
            req.regionOfInterest = roi
            try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([req])
            let detectedText = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            let mapper = CoordinateMapper(primaryWidthPoints: 600, primaryHeightPoints: 300, imageWidthPixels: w, imageHeightPixels: h)
            var ssnBoxOK = false
            if let cand = req.results?.first?.topCandidates(1).first,
               let r = cand.string.range(of: "123-45-6789"),
               let b = try? cand.boundingBox(for: r) {
                let appKit = mapper.visionNormalizedToAppKit(b.boundingBox, insideCrop: cluster)
                ssnBoxOK = appKit.minX > 180 && appKit.maxX < 340 && appKit.minY > 170 && appKit.maxY < 210
            }
            assertTrue("Zero-copy CVPixelBuffer+ROI extracts exact SSN", detectedText.contains("123-45-6789"))
            assertTrue("Zero-copy CVPixelBuffer+ROI boundingBox maps accurately", ssnBoxOK)
        } else {
            assertTrue("Zero-copy IOSurface CVPixelBuffer allocation succeeded", false)
        }
    }

    // 13. Self-Contained Rendered Image Vision `.accurate ["en-US"]` End-to-End Regression Tests
    let googleURLImage = renderBitmapLines(width: 1100, height: 220, lines: [
        ("google.com/search?q=article+contains+pii+&sca_esv=a542eeafbe7cc47a", 24, 165, "Helvetica", 18),
        ("My Drive   Google Calendar   GitHub", 24, 120, "Helvetica", 16),
        ("article contains pii", 48, 56, "Helvetica", 20)
    ])
    let passportSpecimenImage = renderBitmapLines(width: 1120, height: 480, lines: [
        ("PASSPORT   CANADA", 28, 430, "Helvetica-Bold", 22),
        ("Passport No.", 720, 410, "Helvetica", 15),
        ("ZE000509", 720, 382, "Menlo-Regular", 24),
        ("Surname / Nom", 280, 360, "Helvetica", 15),
        ("MARTIN", 280, 334, "Menlo-Regular", 22),
        ("Given names / Prenoms", 280, 294, "Helvetica", 15),
        ("SARAH", 280, 268, "Menlo-Regular", 22),
        ("Date of birth", 280, 224, "Helvetica", 15),
        ("01 JAN / JAN 85", 280, 198, "Menlo-Regular", 20),
        ("P<CANMARTIN<<SARAH<<<<<<<<<<<<<<<<<<<<<<<<<<", 32, 92, "Menlo-Regular", 21),
        ("ZE000509<9CAN8501019F2301147<<<<<<<<<<<<<<08", 32, 42, "Menlo-Regular", 21)
    ])
    let freshDet = PIIDetector()

    if let urlImg = googleURLImage {
        let urlLines = ocrOrderedLinesFromCGImage(urlImg)
        let urlSpans = freshDet.detectOrderedLines(urlLines)
        let totalURLFPs = urlSpans.reduce(0) { $0 + $1.count }
        assertTrue("Rendered Google Search URL screenshot -> 0 Stage 1 FPs (got \(totalURLFPs))", totalURLFPs == 0)
    } else {
        assertTrue("Rendered Google URL test image creation", false)
    }

    if let passImg = passportSpecimenImage {
        let passLines = ocrOrderedLinesFromCGImage(passImg)
        let passSpans = freshDet.detectOrderedLines(passLines)
        let redactedTexts = zip(passLines, passSpans).flatMap { line, spans in
            spans.map { "\($0.category):\(line[$0.range])" }
        }
        let joinedRedacted = redactedTexts.joined(separator: " | ")
        assertTrue("Rendered Passport image -> ZE000509 redacted (\(joinedRedacted))", joinedRedacted.contains("ZE000509"))
        assertTrue("Rendered Passport image -> MARTIN redacted", joinedRedacted.contains("MARTIN"))
        assertTrue("Rendered Passport image -> SARAH redacted", joinedRedacted.contains("SARAH"))
        assertTrue("Rendered Passport image -> DOB redacted", joinedRedacted.contains("DOB_DATE"))
        assertTrue("Rendered Passport image -> both MRZ lines redacted", redactedTexts.filter { $0.hasPrefix("PASSPORT_MRZ:") }.count >= 2)
    } else {
        assertTrue("Rendered Passport specimen image creation", false)
    }

    // 13B. Brokerage / ROTH IRA Same-ID Propagation Suite:
    // - Top "Brokerage: 263290291 · Routing number" MUST classify as ACCOUNT (NOT BANK_ROUTING!)
    // - Bottom "ROTH IRA   263290291" MUST ALSO classify with the IDENTICAL token `[ACCOUNT_1]`
    // - Both non-ABA checksum IDs (`563290292`) and alphanumeric Fidelity IDs (`Z49201837`) work on BOTH same-line & split boxes
    // - Later incremental dirty-rect scrolls with standalone `263290291` hit SessionTokenVault persistent SHA-256 index (clearing stale cleanLineCache!)
    do {
        let fidDet = PIIDetector()
        let topSameLine = fidDet.detect(in: "Brokerage: 263290291 · Routing number")
        assertEq("Brokerage+Routing classifies as ACCOUNT (not BANK_ROUTING)", topSameLine.first?.category, "ACCOUNT")
        assertEq("Brokerage non-ABA 563290292 classifies as ACCOUNT", PIIDetector().detect(in: "Brokerage: 563290292 · Routing number").first?.category, "ACCOUNT")
        assertEq("Fidelity alphanumeric brokerage Z49201837 detected", fidDet.detect(in: "Individual Brokerage: Z49201837").first?.category, "ACCOUNT")
        assertEq("401(k) account 8839201948 detected", fidDet.detect(in: "401(k) - 8839201948").first?.category, "ACCOUNT")

        // Cache-invalidation & cross-scroll propagation test:
        assertEq("Unlabeled 749201837 is initially clean before confirmation", fidDet.detect(in: "749201837").first?.category, nil)
        let headerConfirm = fidDet.detect(in: "ROTH IRA   749201837")
        assertEq("ROTH IRA 749201837 detected as ACCOUNT", headerConfirm.first?.category, "ACCOUNT")
        let laterStandalone = fidDet.detect(in: "749201837")
        assertEq("Standalone 749201837 after scroll invalidates cleanLineCache and matches exact token", laterStandalone.first?.tokenLabel, headerConfirm.first?.tokenLabel)

        // Upward propagation inside single ordered frame (unlabeled occurrence ABOVE labeled header!):
        let upwardDet = PIIDetector()
        let upwardRes = upwardDet.detectOrderedLines(["Summary", "659201834", "Dow Jones 48,892.99", "ROTH IRA", "659201834"])
        assertEq("Upward persistent propagation redacts unlabeled top 659201834", upwardRes[1].first?.category, "ACCOUNT")
        assertEq("Upward persistent propagation keeps identical token", upwardRes[1].first?.tokenLabel, upwardRes[4].first?.tokenLabel)

        // Render exact unmasked Fidelity visual layout into CGImage (bold dark "ROTH IRA" + spaced light gray "263290291") and test Vision OCR end-to-end!
        let fw = 960, fh = 420
        if let ctx = CGContext(
            data: nil, width: fw, height: fh, bitsPerComponent: 8, bytesPerRow: fw * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) {
            ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: fw, height: fh))
            let boldFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 26, nil)
            let regFont = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
            let black = CGColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1.0)
            let gray = CGColor(red: 0.42, green: 0.42, blue: 0.42, alpha: 1.0)

            func drawText(_ s: String, x: CGFloat, y: CGFloat, font: CTFont, color: CGColor) {
                let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
                let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(kCFAllocatorDefault, s as CFString, attrs as CFDictionary)!)
                ctx.textPosition = CGPoint(x: x, y: y)
                CTLineDraw(line, ctx)
            }
            drawText("ROTH IRA", x: 24, y: 360, font: boldFont, color: black)
            drawText("Brokerage: 263290291 · Routing number", x: 24, y: 324, font: regFont, color: gray)
            drawText("Dow Jones  48,892.99  +976.57 (2.04%)   Nasdaq  24,334.172   S&P 500  7,175.03", x: 24, y: 200, font: regFont, color: black)
            drawText("Symbol   Last price   Total gain/loss   % of account", x: 24, y: 140, font: boldFont, color: black)
            drawText("ROTH IRA", x: 24, y: 74, font: boldFont, color: black)
            drawText("263290291", x: 185, y: 74, font: regFont, color: gray)

            if let fidImg = ctx.makeImage() {
                let ocrLines = ocrOrderedLinesFromCGImage(fidImg)
                let renderDet = PIIDetector()
                let renderSpans = renderDet.detectOrderedLines(ocrLines)
                let hits = zip(ocrLines, renderSpans).flatMap { l, sp in sp.map { "\($0.category)=\($0.tokenLabel):\(l[$0.range])" } }
                let acctHits = hits.filter { $0.contains("ACCOUNT=") && $0.contains("263290291") }
                let routingFPs = hits.filter { $0.contains("BANK_ROUTING") }
                let otherFPs = hits.filter { !$0.contains("263290291") }
                assertTrue("Rendered Fidelity OCR catches BOTH top and bottom 263290291 as identical ACCOUNT (\(hits))", acctHits.count >= 2 && Set(acctHits).count == 1)
                assertTrue("Rendered Fidelity OCR has 0 BANK_ROUTING misclassifications", routingFPs.isEmpty)
                assertTrue("Rendered Fidelity OCR has 0 market/table FPs", otherFPs.isEmpty)
            }
        }
    }

    // Vertical soft-wrap EMAIL sentence-boundary tests (must not eat leading `Your` after `.` or trailing `to` before complete email)
    do {
        let wrapDet = PIIDetector()
        let linePre = "PO Box 2301, Bloomington, IL 61702 or sent by email to"
        let lineEmail = "claims.request@statefarm.com."
        let lineNext = "Your premium has increased by $66.27."

        let preSpans = wrapDet.detect(in: linePre)
        let emailSpans = wrapDet.detect(in: lineEmail)
        let nextSpans = wrapDet.detect(in: lineNext)

        let joinPreEmail = ZeroLeakFullScreenEngine.softWrapJoinSpans(
            lineA: linePre, lineB: lineEmail, spansA: preSpans, spansB: emailSpans, detector: wrapDet
        )
        assertTrue("Soft-wrap EMAIL does not swallow trailing prose word 'to' before complete email", joinPreEmail.isEmpty)

        let joinEmailNext = ZeroLeakFullScreenEngine.softWrapJoinSpans(
            lineA: lineEmail, lineB: lineNext, spansA: emailSpans, spansB: nextSpans, detector: wrapDet
        )
        assertTrue("Soft-wrap EMAIL does not bleed across sentence period '.' into 'Your'", joinEmailNext.isEmpty)

        let trueSplitA = "Send inquiries to alice@"
        let trueSplitB = "statefarm.com."
        let joinTrueSplit = ZeroLeakFullScreenEngine.softWrapJoinSpans(
            lineA: trueSplitA,
            lineB: trueSplitB,
            spansA: wrapDet.detect(in: trueSplitA),
            spansB: wrapDet.detect(in: trueSplitB),
            detector: wrapDet
        )
        assertTrue("True wrapped email 'alice@' + 'statefarm.com.' still stitches cleanly",
                   joinTrueSplit.contains(where: { $0.category == "EMAIL" && $0.rangeA != nil && $0.rangeB != nil }))

        let dotSplitA = "Send inquiries to alice@mail."
        let dotSplitB = "com"
        let joinDotSplit = ZeroLeakFullScreenEngine.softWrapJoinSpans(
            lineA: dotSplitA,
            lineB: dotSplitB,
            spansA: wrapDet.detect(in: dotSplitA),
            spansB: wrapDet.detect(in: dotSplitB),
            detector: wrapDet
        )
        assertTrue("True wrapped domain 'alice@mail.' + 'com' still stitches cleanly",
                   joinDotSplit.contains(where: { $0.category == "EMAIL" && $0.rangeA != nil && $0.rangeB != nil }))
    }

    // 14. Stage 2 Pure-Swift ONNX Runtime GLiNER Integration, Determinism, Garble Guard & >128-Word Chunking!
    assertTrue("isLikelyOCRGarble does NOT drop WiFi (5GHz) password Tr0ub4dor&3xK!", !SemanticPIIEngine.isLikelyOCRGarble("WiFi (5GHz) password is Tr0ub4dor&3xK!"))
    assertTrue("isLikelyOCRGarble does NOT drop European name Søren Kierkegaard", !SemanticPIIEngine.isLikelyOCRGarble("Søren Kierkegaard"))

    if let modelFiles = SemanticPIIEngine.locateModelFiles(), SemanticPIIEngine.locateONNXRuntimeDylib() != nil {
        let tok = try! UnigramTokenizer(tokenizerJSONURL: modelFiles.tokenizerURL)
        assertTrue("UnigramTokenizer 'street address' == [2011, 990]", tok.encodePiece("street address") == [2011, 990])
        assertTrue("UnigramTokenizer '62704' == [7094, 45056]", tok.encodePiece("62704") == [7094, 45056])
        assertTrue("UnigramTokenizer zero-width scalar stripped cleanly", tok.encodePiece("pass\u{200B}word") == tok.encodePiece("password"))

        let ai = SemanticPIIEngine()
        ai.updateRules(labels: apostrophePrompt.aiLabels, threshold: CustomRulesConfig.default.aiThreshold)
        let readySem = DispatchSemaphore(value: 0)
        ai.onStateChanged = { st, _ in
            if st == .ready || st == .failed || st == .unavailable { readySem.signal() }
        }
        ai.startAsync()
        _ = readySem.wait(timeout: .now() + 10.0)
        assertTrue("Pure-Swift ONNX GLiNER boots ready", ai.isReady)

        // >128-word AX paragraph chunking test: opt-in `"password"` secret sits at word #145!
        ai.updateRules(labels: ["password", "bank account number", "dob"], threshold: CustomRulesConfig.default.aiThreshold)
        let filler = Array(repeating: "system status normal check completed without issues", count: 22).joined(separator: " ")
        let longParagraph = filler + " and the backup password is CrimsonFox#9021 please rotate tomorrow."
        let longSpans = ai.detectBatch(lines: [longParagraph])
        assertTrue("ONNX >128-word overlapping chunking catches opt-in password past word 140", longSpans[0].contains(where: { $0.category == "SECRET" }))

        // Pure-alphabetic and hex passwords with explicit assignment pass under opt-in `"password"` AI label
        let alphaAssigned = ai.detectBatch(lines: ["My backup password is opensesame"])[0]
        assertTrue("Pure-alpha explicitly assigned opt-in password still detected", alphaAssigned.contains(where: { $0.category == "SECRET" }))
        let hexAssigned = ai.detectBatch(lines: ["My backup password is deadbeef12"])[0]
        assertTrue("Explicitly assigned hex opt-in password still detected", hexAssigned.contains(where: { $0.category == "SECRET" }))

        // Default Tier 1 rules: B=1 exact determinism invariant + README/GitHub/dev UI prose negatives -> 0 FPs
        ai.updateRules(labels: CustomRulesConfig.defaultAILabels, threshold: CustomRulesConfig.default.aiThreshold)
        let probe = "Please deposit the bonus into my Wells Fargo account ending in 884120931422."
        let runSolo = ai.detectUncachedForBenchmark(lines: [probe], batchChunkSize: 1)
        let runMixed = ai.detectUncachedForBenchmark(lines: [probe, "SELECT id, payload FROM events WHERE org_id = 48219 ORDER BY created_at DESC LIMIT 50;"], batchChunkSize: 1)
        assertTrue(
            "ONNX B=1 emits span with exact 0.000000 cross-row drift",
            runSolo[0].first != nil && runSolo[0].first?.probability == runMixed[0].first?.probability
        )

        // Verify rendered Google URL screenshot also has 0 FPs with both Stage 1 + Stage 2 ON
        if let urlImg = googleURLImage {
            let urlLines = ocrOrderedLinesFromCGImage(urlImg)
            let s1 = freshDet.detectOrderedLines(urlLines)
            let s2 = ai.detectBatch(lines: urlLines)
            let merged = freshDet.mergeSemanticSpans(lines: urlLines, stage1PerLine: s1, semanticPerLine: s2)
            let urlTotal = merged.reduce(0) { $0 + $1.count }
            assertTrue("Rendered Google Search URL -> 0 Stage 1+2 FPs (got \(urlTotal))", urlTotal == 0)
        }

        // README, commit-row, Auth/TLS docs & password-manager prose negatives (including OCR I->l and Git short SHAs)
        let readmeNegs = [
            "Fast local matching for API keys and secrets (OpenAl,",
            "Fast local matching for API keys and secrets (OpenAI,",
            "Supports OAuth2, Auth0, FIDO2, WebAuthn, TLSv1.3, and Passkeys without hardcoded secrets.",
            "managers (1Password, Keychain Access, Passwords, Bitwarden, KeePassXC, Messages) or window titles",
            "Immediately blacks out windows belonging to password managers (1Password, Keychain Access, Passwords, Bitwarden, KeePassXC, Messages)",
            "Fix semantic SECRET false positives on prose plurals and password-manager names b8a3418",
            "Fix semantic SECRET false positives on prose plurals and password-manager...",
            "password-manager names"
        ]
        for line in readmeNegs {
            let s1 = freshDet.detect(in: line)
            let s2 = ai.detectBatch(lines: [line])[0]
            assertTrue("README/GitHub/dev-doc prose negative -> 0 FPs (\(line.prefix(48)))", s1.isEmpty && s2.isEmpty)
        }

        ai.stop()
    }

    // SystemNotificationState parsing tests (pure Foundation plist parsing, zero TCC)
    do {
        let mutedPlist = try PropertyListSerialization.data(fromPropertyList: ["dndMirrored": true], format: .binary, options: 0)
        let allowedPlist = try PropertyListSerialization.data(fromPropertyList: ["dndMirrored": false], format: .binary, options: 0)
        assertTrue("SystemNotificationState: dndMirrored=true -> muted", SystemNotificationState.parseBannersMutedWhileSharing(fromDndPrefsData: mutedPlist))
        assertTrue("SystemNotificationState: dndMirrored=false -> allowed", !SystemNotificationState.parseBannersMutedWhileSharing(fromDndPrefsData: allowedPlist))
        assertTrue("SystemNotificationState: nil data defaults to muted", SystemNotificationState.parseBannersMutedWhileSharing(fromDndPrefsData: nil))
        assertTrue("SystemNotificationState: corrupt data defaults to muted", SystemNotificationState.parseBannersMutedWhileSharing(fromDndPrefsData: Data([0x01, 0x02])))
    } catch {
        assertTrue("SystemNotificationState binary plist test setup", false)
    }

    // Independently verify Quartz global and capture-local coordinates with mixed display scales.
    do {
        let layouts: [(CGRect, Int, Int)] = [
            (CGRect(x: -1600, y: -200, width: 1600, height: 900), 1600, 900),
            (CGRect(x: 1280, y: 0, width: 2560, height: 1440), 5120, 2880),
            (CGRect(x: 30, y: 832, width: 1600, height: 900), 3200, 1800)
        ]
        for (frame, width, height) in layouts {
            let mapper = CoordinateMapper(
                displayFrame: frame, primaryHeightPoints: 832, imageWidthPixels: width, imageHeightPixels: height
            )
            let topLeft = CGRect(x: frame.minX + 9, y: frame.maxY - 43, width: 57, height: 28)
            let quartz = CGRect(x: frame.minX + 9, y: 832 - frame.maxY + 15, width: 57, height: 28)
            let pixels = CGRect(
                x: 9 * mapper.pixelScaleX, y: 15 * mapper.pixelScaleY,
                width: 57 * mapper.pixelScaleX, height: 28 * mapper.pixelScaleY
            )
            assertTrue("Display \(frame.origin): Quartz global uses primary height", mapper.cgGlobalToAppKit(quartz) == topLeft)
            assertTrue("Display \(frame.origin): capture uses target origin and scale", mapper.appKitToImagePixels(topLeft) == pixels)
            assertTrue("Display \(frame.origin): captured ROI round trips", mapper.imagePixelsToAppKit(pixels) == topLeft)
            let seam = CGRect(x: frame.minX - 14, y: frame.minY + 15, width: 19, height: 35)
            assertTrue("Display \(frame.origin): crossing window clips on target screen", mapper.appKitToImagePixels(seam).width == 5 * mapper.pixelScaleX)
        }
    }

    do {
        let left = CGRect(x: -1400, y: 0, width: 1400, height: 900)
        let right = CGRect(x: 0, y: -200, width: 1920, height: 1180)
        let window = CGRect(x: -300, y: 250, width: 560, height: 120)
        let leftMask = WindowBlacklistEngine.spanningWindowPortion(window, on: left, otherDisplays: [right])
        let rightMask = WindowBlacklistEngine.spanningWindowPortion(window, on: right, otherDisplays: [left])
        assertTrue("Spanning bitmap window is covered through both sides of the seam",
                   leftMask == window.intersection(left) && rightMask == window.intersection(right))
        let sliver = CGRect(x: -1, y: 250, width: 101, height: 120)
        assertTrue("Spanning window masks even one point of overlap",
                   WindowBlacklistEngine.spanningWindowPortion(sliver, on: left, otherDisplays: [right])?.width == 1)
        let touches = CGRect(x: -100, y: 250, width: 100, height: 120)
        assertTrue("Window merely touching a second screen stays available to normal OCR",
                   WindowBlacklistEngine.spanningWindowPortion(touches, on: left, otherDisplays: [right]) == nil)
        let below = CGRect(x: -1400, y: 900, width: 1400, height: 900)
        let verticalWindow = CGRect(x: -300, y: 850, width: 180, height: 150)
        assertTrue("Vertically arranged screens protect both pieces of a spanning window",
                   WindowBlacklistEngine.spanningWindowPortion(verticalWindow, on: left, otherDisplays: [below])?.height == 50 &&
                   WindowBlacklistEngine.spanningWindowPortion(verticalWindow, on: below, otherDisplays: [left])?.height == 100)

        let engine = WindowBlacklistEngine()
        let mapper = CoordinateMapper(displayFrame: left, primaryHeightPoints: left.height, imageWidthPixels: 2800, imageHeightPixels: 1800)
        func makeWin(_ num: Int, layer: Int, alpha: Double, sharing: Int, bounds: CGRect) -> [String: Any] {
            let dict = CGRectCreateDictionaryRepresentation(bounds) as NSDictionary
            return [
                kCGWindowNumber as String: num,
                kCGWindowOwnerPID as String: pid_t(ProcessInfo.processInfo.processIdentifier + 1000),
                kCGWindowLayer as String: layer,
                kCGWindowAlpha as String: alpha,
                kCGWindowSharingState as String: sharing,
                kCGWindowBounds as String: dict
            ]
        }
        let filteredList: [[String: Any]] = [
            makeWin(1, layer: 0, alpha: 0.01, sharing: 1, bounds: window),
            makeWin(2, layer: 151, alpha: 1.0, sharing: 1, bounds: window),
            makeWin(3, layer: -1, alpha: 1.0, sharing: 1, bounds: window),
            makeWin(4, layer: 0, alpha: 1.0, sharing: 0, bounds: window),
            makeWin(5, layer: 0, alpha: 1.0, sharing: 1, bounds: CGRect(x: -8, y: 250, width: 14, height: 120)),
            makeWin(6, layer: 0, alpha: 1.0, sharing: 1, bounds: window)
        ]
        let filteredRects = engine.computeShieldRects(
            mapper: mapper, displayBounds: left, windowList: filteredList,
            excludedWindowIDs: [], otherDisplays: [right], applyBlacklist: false
        )
        assertTrue("Spanning blackout skips low-alpha, system-layer, non-capturable, and tiny helper windows while covering normal ones",
                   filteredRects.map(\.id) == ["spanning:6"])
    }

    // Whole-Screen Engine: decideFrameSweep dirtyMetadataMissing, cooldown pacing & 60s safety sweep latch tests
    do {
        var pending: [CGRect] = []
        var forceFull = false
        var pendingFull = false
        var skipped = 0
        let cooldownFn: ([CGRect], Bool) -> TimeInterval = { _, _ in 0.085 }

        // 1) dirtyMetadataMissing arrives while OCR is busy -> MUST latch `pendingFull = true` (without bypassing cooldown)
        let dBusy = ZeroLeakFullScreenEngine.decideFrameSweep(
            dirtyRects: [],
            dirtyMetadataMissing: true,
            now: 10.0,
            lastFullSweepUptime: 5.0,
            safetyFullSweepIntervalSeconds: 60.0,
            lastOCREndUptime: 9.95,
            isOCRBusy: true,
            requiredCooldownProvider: cooldownFn,
            pendingDirtyRects: &pending,
            forceFullSweep: &forceFull,
            pendingFullSweep: &pendingFull,
            skippedIdleFrames: &skipped
        )
        assertTrue("decideFrameSweep: dirtyMetadataMissing while busy defers", !dBusy.run && dBusy.deferForCooldown > 0)
        assertTrue("decideFrameSweep: dirtyMetadataMissing while busy latches pendingFullSweep=true", pendingFull && !forceFull)

        // 2a) Sustained dirtyMetadataMissing arriving inside cooldown MUST respect cooldown (no 0ms spin!)
        let dThrottled = ZeroLeakFullScreenEngine.decideFrameSweep(
            dirtyRects: [],
            dirtyMetadataMissing: true,
            now: 10.02,
            lastFullSweepUptime: 5.0,
            safetyFullSweepIntervalSeconds: 60.0,
            lastOCREndUptime: 10.01,
            isOCRBusy: false,
            requiredCooldownProvider: cooldownFn,
            pendingDirtyRects: &pending,
            forceFullSweep: &forceFull,
            pendingFullSweep: &pendingFull,
            skippedIdleFrames: &skipped
        )
        assertTrue("decideFrameSweep: latched dirtyMetadataMissing respects cooldown (no 0ms spin)", !dThrottled.run && dThrottled.deferForCooldown > 0 && pendingFull)

        // 2b) Once cooldown elapses (even with empty dirtyRects & metadata present), latched full sweep runs & clears
        let dFollowUp = ZeroLeakFullScreenEngine.decideFrameSweep(
            dirtyRects: [],
            dirtyMetadataMissing: false,
            now: 10.10,
            lastFullSweepUptime: 5.0,
            safetyFullSweepIntervalSeconds: 60.0,
            lastOCREndUptime: 10.01,
            isOCRBusy: false,
            requiredCooldownProvider: cooldownFn,
            pendingDirtyRects: &pending,
            forceFullSweep: &forceFull,
            pendingFullSweep: &pendingFull,
            skippedIdleFrames: &skipped
        )
        assertTrue("decideFrameSweep: latched pendingFullSweep runs once cooldown elapses", dFollowUp.run && dFollowUp.doFullSweep)
        assertTrue("decideFrameSweep: clears pendingFullSweep after dispatching", !pendingFull && !forceFull)

        // 3) Overdue 60s safety sweep during short cooldown runs immediately (not silently dropped)
        let dSafety = ZeroLeakFullScreenEngine.decideFrameSweep(
            dirtyRects: [],
            dirtyMetadataMissing: false,
            now: 75.0,
            lastFullSweepUptime: 10.0,
            safetyFullSweepIntervalSeconds: 60.0,
            lastOCREndUptime: 74.99,
            isOCRBusy: false,
            requiredCooldownProvider: cooldownFn,
            pendingDirtyRects: &pending,
            forceFullSweep: &forceFull,
            pendingFullSweep: &pendingFull,
            skippedIdleFrames: &skipped
        )
        assertTrue("decideFrameSweep: overdue 60s safety full sweep bypasses short cooldown", dSafety.run && dSafety.doFullSweep)

        // 4) Ordinary small dirty rect during cooldown IS paced cleanly
        let dPaced = ZeroLeakFullScreenEngine.decideFrameSweep(
            dirtyRects: [CGRect(x: 100, y: 100, width: 40, height: 20)],
            dirtyMetadataMissing: false,
            now: 75.02,
            lastFullSweepUptime: 75.0,
            safetyFullSweepIntervalSeconds: 60.0,
            lastOCREndUptime: 75.01,
            isOCRBusy: false,
            requiredCooldownProvider: cooldownFn,
            pendingDirtyRects: &pending,
            forceFullSweep: &forceFull,
            pendingFullSweep: &pendingFull,
            skippedIdleFrames: &skipped
        )
        assertTrue("decideFrameSweep: normal dirty rect respects cooldown and queues pending", !dPaced.run && dPaced.deferForCooldown > 0 && pending.count == 1)

        // 5) Truly idle frame skips and increments counter
        pending.removeAll()
        let dIdle = ZeroLeakFullScreenEngine.decideFrameSweep(
            dirtyRects: [],
            dirtyMetadataMissing: false,
            now: 76.0,
            lastFullSweepUptime: 75.0,
            safetyFullSweepIntervalSeconds: 60.0,
            lastOCREndUptime: 75.01,
            isOCRBusy: false,
            requiredCooldownProvider: cooldownFn,
            pendingDirtyRects: &pending,
            forceFullSweep: &forceFull,
            pendingFullSweep: &pendingFull,
            skippedIdleFrames: &skipped
        )
        assertTrue("decideFrameSweep: truly idle frame skips cleanly", !dIdle.run && dIdle.deferForCooldown == 0 && skipped == 1)
    }

    // Dynamic menu bar height calculation (notched, standard, native Full Screen / auto-hide)
    do {
        let notched = ZeroLeakFullScreenEngine.computeMenuBarHeightPoints(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 875) // maxY = 945 -> inset 37
        )
        let standard = ZeroLeakFullScreenEngine.computeMenuBarHeightPoints(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1056) // maxY = 1056 -> inset 24
        )
        let fullScreenSpace = ZeroLeakFullScreenEngine.computeMenuBarHeightPoints(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 982) // maxY = 982 -> inset 0
        )
        assertTrue("computeMenuBarHeightPoints: notched MacBook returns 37pt", abs(notched - 37.0) < 0.01)
        assertTrue("computeMenuBarHeightPoints: standard display returns 24pt", abs(standard - 24.0) < 0.01)
        assertTrue("computeMenuBarHeightPoints: native Full Screen Space / auto-hide returns 0pt", abs(fullScreenSpace) < 0.01)
    }

    // Foreign overlay exclusions are opt-in and limited to on-screen high-layer windows.
    do {
        let companionID = "test.parachute.companion"
        let ownPID: pid_t = 1001
        let companionPID: pid_t = 2002
        let safariPID: pid_t = 3003
        let candidates: [ForeignOverlayCandidate] = [
            // DrawPanel (level 999) -> MUST exclude
            ForeignOverlayCandidate(windowID: 501, ownerPID: companionPID, bundleIdentifier: companionID, windowLayer: 999, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isOnScreen: true),
            // OverlayPanel (level 1000) -> MUST exclude
            ForeignOverlayCandidate(windowID: 502, ownerPID: companionPID, bundleIdentifier: companionID, windowLayer: 1000, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isOnScreen: true),
            // Settings window (level 0) -> MUST NOT exclude
            ForeignOverlayCandidate(windowID: 503, ownerPID: companionPID, bundleIdentifier: companionID, windowLayer: 0, frame: CGRect(x: 200, y: 200, width: 640, height: 480), isOnScreen: true),
            // Popover (level 101) -> MUST NOT exclude
            ForeignOverlayCandidate(windowID: 504, ownerPID: companionPID, bundleIdentifier: companionID, windowLayer: 101, frame: CGRect(x: 900, y: 40, width: 320, height: 420), isOnScreen: true),
            // Own process window -> ignored by foreign overlay classifier
            ForeignOverlayCandidate(windowID: 505, ownerPID: ownPID, bundleIdentifier: companionID, windowLayer: 1000, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isOnScreen: true),
            // Unrelated app high-layer window -> MUST NOT exclude
            ForeignOverlayCandidate(windowID: 506, ownerPID: safariPID, bundleIdentifier: "com.apple.Safari", windowLayer: 1000, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isOnScreen: true),
            // Hidden / off-screen DrawPanel (`isOnScreen: false`) -> MUST NOT exclude (prevents 2s drift loop!)
            ForeignOverlayCandidate(windowID: 507, ownerPID: companionPID, bundleIdentifier: companionID, windowLayer: 999, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), isOnScreen: false)
        ]
        let defaultExclusions = ZeroLeakFullScreenEngine.identifyForeignOverlayWindowIDs(candidates: candidates, ownPID: ownPID)
        assertTrue("No external overlay is excluded by default", defaultExclusions.isEmpty)
        let optedIn = ZeroLeakFullScreenEngine.identifyForeignOverlayWindowIDs(
            candidates: candidates, ownPID: ownPID, excludedBundleIDs: [companionID]
        )
        assertTrue("Only opted-in on-screen companion overlays are excluded", optedIn == Set<CGWindowID>([501, 502]))
    }

    // AXTextExtractor: recovery after another agent resets `AXManualAccessibility` + Electron compatibility + blank-page backoff
    do {
        // Case A: App where `AXManualAccessibility` reads back `true` when active, then another agent resets it while `AXEnhancedUserInterface` stays `true`
        var state = AXTextExtractor.ManualAXRecoveryState()
        var manualAXEnabled = false
        var enhancedUIEnabled = false
        var writeCount = 0

        let first = AXTextExtractor.evaluateManualAXRecovery(
            now: 10.0,
            forceEmptyWebArea: false,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: initial call enables AXManualAccessibility", first && manualAXEnabled && writeCount == 1)

        // Rapid follow-up within 3s cooldown -> throttled
        let throttled = AXTextExtractor.evaluateManualAXRecovery(
            now: 11.0,
            forceEmptyWebArea: false,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: throttled inside 3s normal cooldown", !throttled && writeCount == 1)

        // After 3s cooldown while both enabled -> observes `manualAccessibility == true`, skips write
        let alreadyOn = AXTextExtractor.evaluateManualAXRecovery(
            now: 13.5,
            forceEmptyWebArea: false,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: skips write when AXManualAccessibility is still true", !alreadyOn && state.manualAttrObservedTrue && writeCount == 1)

        // Simulate another agent resetting ONLY `AXManualAccessibility = false` while `AXEnhancedUserInterface` stays `true`!
        manualAXEnabled = false
        let recoveredPartial = AXTextExtractor.evaluateManualAXRecovery(
            now: 17.0,
            forceEmptyWebArea: false,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: detects AXManualAccessibility=false even when AXEnhancedUserInterface stayed true", recoveredPartial && manualAXEnabled && writeCount == 2)

        // Reset again; immediate empty AXWebArea inside 0.75s debounce -> skipped briefly, then recovers at >= 0.75s
        manualAXEnabled = false
        let debouncedEmpty = AXTextExtractor.evaluateManualAXRecovery(
            now: 17.4,
            forceEmptyWebArea: true,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: empty AXWebArea respects 0.75s debounce", !debouncedEmpty && writeCount == 2)

        let recoveredEmpty = AXTextExtractor.evaluateManualAXRecovery(
            now: 17.8,
            forceEmptyWebArea: true,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: empty AXWebArea immediately restores AXManualAccessibility", recoveredEmpty && manualAXEnabled && writeCount == 3)

        // Repeated blank AXWebArea escalates backoff from 0.75s -> 3.0s so genuinely blank pages don't spam AX IPC
        let blankBackoffBlocked = AXTextExtractor.evaluateManualAXRecovery(
            now: 19.0,
            forceEmptyWebArea: true,
            state: &state,
            readCurrentAttributes: { .init(manualAccessibility: manualAXEnabled, enhancedUserInterface: enhancedUIEnabled) },
            enableManualAX: { manualAXEnabled = true; enhancedUIEnabled = true; writeCount += 1 }
        )
        assertTrue("ManualAX recovery: repeated empty AXWebArea escalates backoff to 3s", !blankBackoffBlocked && writeCount == 3)

        // Case B: Electron app where `AXManualAccessibility` always reads `false` even after setting it, while `AXEnhancedUserInterface` reads `true`
        var electronState = AXTextExtractor.ManualAXRecoveryState()
        var electronWrites = 0
        _ = AXTextExtractor.evaluateManualAXRecovery(
            now: 10.0,
            forceEmptyWebArea: false,
            state: &electronState,
            readCurrentAttributes: { .init(manualAccessibility: false, enhancedUserInterface: false) },
            enableManualAX: { electronWrites += 1 }
        )
        let electronSteady = AXTextExtractor.evaluateManualAXRecovery(
            now: 14.0,
            forceEmptyWebArea: false,
            state: &electronState,
            readCurrentAttributes: { .init(manualAccessibility: false, enhancedUserInterface: true) },
            enableManualAX: { electronWrites += 1 }
        )
        assertTrue("ManualAX recovery: Electron app with AXEnhancedUserInterface=true avoids 3s write spam", !electronSteady && electronWrites == 1)
    }

    // Multi-column stacked form lookahead (3–4 column forms + prose/CVV FP guards)
    do {
        let multiDet = PIIDetector()
        let threeColForm = [
            "Account Number",
            "Member ID",
            "Date of Birth",
            "4920183742",
            "XZ9048219",
            "03/14/1989"
        ]
        let threeColSpans = multiDet.detectOrderedLines(threeColForm)
        assertEq("3-column stacked form: col 1 Account Number -> ACCOUNT", threeColSpans[3].first?.category, "ACCOUNT")
        assertEq("3-column stacked form: col 2 Member ID -> HEALTH_ID (skips col 1 cell)", threeColSpans[4].first?.category, "HEALTH_ID")
        assertEq("3-column stacked form: col 3 Date of Birth -> DOB_DATE", threeColSpans[5].first?.category, "DOB_DATE")

        let fourColPassport = [
            "Passport No.",
            "Nationality",
            "Place of Birth",
            "Sex",
            "ZE000509"
        ]
        let fourColSpans = multiDet.detectOrderedLines(fourColPassport)
        assertEq("4-column stacked card: Passport No. at offset 4 -> PASSPORT_NO", fourColSpans[4].first?.category, "PASSPORT_NO")

        let proseBarrier = [
            "Account Number",
            "Please review the quarterly engineering roadmap carefully before Friday.",
            "Build ID",
            "7739102845"
        ]
        // Use a fresh detector so prior session persistent-ID propagation doesn't carry over
        let proseSpans = PIIDetector().detectOrderedLines(proseBarrier)
        assertTrue("Multi-column stacked lookahead stops at prose paragraph barrier (0 FPs)", proseSpans[3].isEmpty)

        // Ensure an already-claimed single-column block never crosses a new stacked header to steal the next block's value
        let separateBlocks = [
            "Member ID",
            "SSN: 123-45-6789",
            "Account Number",
            "004829103472"
        ]
        let separateBlockSpans = PIIDetector().detectOrderedLines(separateBlocks)
        assertEq("Stacked lookahead stops at new header after value row (Account Number stays ACCOUNT)", separateBlockSpans[3].first?.category, "ACCOUNT")

        let cvvCapTest = [
            "Security Code",
            "Billing Zip",
            "Country",
            "842"
        ]
        let cvvCapSpans = PIIDetector().detectOrderedLines(cvvCapTest)
        assertTrue("Stacked CVV_PIN stays capped at offset 2 (no offset 3 FP)", cvvCapSpans[3].isEmpty)

        // Same-category multi-column form (P1 #2): adjacent `Checking Account | Savings Account` MUST mask BOTH columns!
        let sameCatTwoCol = [
            "Checking Account",
            "Savings Account",
            "4920183742",
            "8841209314"
        ]
        let sameCatSpans = PIIDetector().detectOrderedLines(sameCatTwoCol)
        assertEq("Same-category 2-column stacked form: col 1 Checking -> ACCOUNT", sameCatSpans[2].first?.category, "ACCOUNT")
        assertEq("Same-category 2-column stacked form: col 2 Savings -> ACCOUNT (never breaks early)", sameCatSpans[3].first?.category, "ACCOUNT")

        // Mixed Pass-1 Luhn + stacked non-Luhn 2-column card form -> MUST mask BOTH columns!
        let twoColCards = [
            "Primary Credit Card",
            "Backup Credit Card",
            "4532-0151-1283-0366",
            "4494600010910385"
        ]
        let twoColCardSpans = PIIDetector().detectOrderedLines(twoColCards)
        assertEq("Same-category 2-column CARD form: col 1 Luhn card -> CARD", twoColCardSpans[2].first?.category, "CARD")
        assertEq("Same-category 2-column CARD form: col 2 non-Luhn card -> CARD", twoColCardSpans[3].first?.category, "CARD")

        // Vertical sidebar nav negative (P2 #8): `Account -> Billing -> Settings -> Order 4920183742` produces 0 FPs
        let sidebarNavNeg1 = ["Account", "Billing", "Settings", "Order 4920183742"]
        let sidebarNavNeg2 = ["Account", "Profile", "Settings", "4920183742"]
        assertTrue("Stacked ACCOUNT ignores vertical sidebar nav + Order number (0 FP)", PIIDetector().detectOrderedLines(sidebarNavNeg1)[3].isEmpty)
        assertTrue("Stacked ACCOUNT stops at Settings nav barrier (0 FP)", PIIDetector().detectOrderedLines(sidebarNavNeg2)[3].isEmpty)
    }

    // Cold-start `.accurate ["en-US"]` small-font key OCR verification (10pt monospaced API key)
    do {
        if let tinyKeyImg = renderBitmapLines(
            width: 820,
            height: 120,
            lines: [
                ("OPENAI_API_KEY=sk-proj-TinyFontColdStart9876543210ABCDE", 24, 52, "Menlo", 10.5)
            ]
        ) {
            let tinyLines = ocrOrderedLinesFromCGImage(tinyKeyImg)
            let tinySpans = PIIDetector().detectOrderedLines(tinyLines).flatMap { $0 }
            assertTrue("Small 10.5pt monospaced OpenAI key detected cleanly under .accurate en-US", tinySpans.contains(where: { $0.category == "OPENAI_KEY" }))
        } else {
            assertTrue("Small 10.5pt bitmap setup", false)
        }
    }

    // Explicitly labeled CARD (BIN-validated, tolerating 1-digit OCR typos / non-Luhn labeled cards) + FP guards
    do {
        let cardDet = PIIDetector()
        let labeledCell = "This is a test of random strings in a cell: CC# 4494600010910385 and SSN: 633-68-0714 and also 257-78-5534"
        let cellSpans = cardDet.detect(in: labeledCell)
        assertTrue("Labeled CC# non-Luhn valid-BIN Visa detected as CARD", cellSpans.contains(where: { $0.category == "CARD" }))
        assertTrue("Labeled cell also detects both SSNs alongside CC#", cellSpans.filter({ $0.category == "SSN" }).count == 2)
        assertEq("Credit Card label tolerates 1-digit OCR Luhn break on valid BIN", cardDet.detect(in: "Credit Card: 4532-0151-1283-0368").first?.category, "CARD")
        let stackedCC = cardDet.detectOrderedLines(["CCNumber", "4494600010910385"])
        assertEq("Stacked CCNumber header detects valid-BIN Visa", stackedCC[1].first?.category, "CARD")
        let stackedCCHash = PIIDetector().detectOrderedLines(["CC#", "4494600010910385"])
        assertEq("Stacked CC# header (trailing #) detects valid-BIN Visa", stackedCCHash[1].first?.category, "CARD")
        let stackedCardHash = PIIDetector().detectOrderedLines(["Card #", "4494600010910385"])
        assertEq("Stacked Card # header (trailing #) detects valid-BIN Visa", stackedCardHash[1].first?.category, "CARD")
        assertEq("Inline CCNumber: label detects valid-BIN Visa", PIIDetector().detect(in: "CCNumber: 4494600010910385").first?.category, "CARD")
        assertEq("Inline CC No. label detects valid-BIN Visa", PIIDetector().detect(in: "CC No. 4494600010910385").first?.category, "CARD")
        assertEq("Inline CC# with 8pt 0->O OCR misread detects valid-BIN Visa", PIIDetector().detect(in: "CC# 44946O0010910385").first?.category, "CARD")
        assertEq("Negated Fake card number rejected (0 FP)", PIIDetector().detect(in: "Fake card number: 4532-0151-1283-0367").first?.category, nil)
        assertEq("Negated Fake credit card rejected (0 FP)", PIIDetector().detect(in: "Fake credit card: 4532-0151-1283-0367").first?.category, nil)
        assertEq("Negated Fake Visa rejected (0 FP)", PIIDetector().detect(in: "Fake Visa: 4532-0151-1283-0367").first?.category, nil)
        assertEq("Negated Invalid debit card rejected (0 FP)", PIIDetector().detect(in: "Invalid debit card: 4532-0151-1283-0367").first?.category, nil)
        assertEq("Earlier clause negation does NOT suppress real Visa card", PIIDetector().detect(in: "Replaced invalid card with Visa 4532-0151-1283-0368").first?.category, "CARD")
        assertEq("Labeled CC# with invalid BIN 9000 rejected (0 FP)", PIIDetector().detect(in: "CC# 9000111122223333").first?.category, nil)
        assertEq("Unlabeled non-Luhn 16-digit Visa still rejected (0 FP)", PIIDetector().detect(in: "4494600010910385").first?.category, nil)
    }

    // CustomRulesConfig default encoding omits unexposed `shieldedApps` & `shieldedWindowKeywords` (P2 #6)
    do {
        let enc = JSONEncoder()
        if let defaultData = try? enc.encode(CustomRulesConfig.default),
           let defaultJSON = String(data: defaultData, encoding: .utf8) {
            assertTrue("CustomRulesConfig.default JSON omits empty shieldedApps & shieldedWindowKeywords",
                       !defaultJSON.contains("shieldedApps") && !defaultJSON.contains("shieldedWindowKeywords"))
        } else {
            assertTrue("CustomRulesConfig.default encode", false)
        }
        let populated = CustomRulesConfig(shieldedApps: ["1Password"], shieldedWindowKeywords: ["vault"])
        if let popData = try? enc.encode(populated),
           let decoded = try? JSONDecoder().decode(CustomRulesConfig.self, from: popData) {
            assertTrue("CustomRulesConfig preserves non-empty shieldedApps/keywords across round-trip",
                       decoded.shieldedApps == ["1Password"] && decoded.shieldedWindowKeywords == ["vault"])
        } else {
            assertTrue("CustomRulesConfig populated round-trip", false)
        }
    }

    // Adaptive Overlapping Vision Sub-Tiling (`subdivideVisionCluster`) + 2940x1912 Dense Table Drag Stability
    do {
        let fullBounds = CGRect(x: 0, y: 0, width: 2940, height: 1912)
        let smallCluster = CGRect(x: 200, y: 300, width: 900, height: 320)
        let smallTiles = ZeroLeakFullScreenEngine.subdivideVisionCluster(smallCluster, imageBounds: fullBounds)
        assertTrue("subdivideVisionCluster: small incremental cluster stays 1 ROI", smallTiles.count == 1 && smallTiles[0] == smallCluster)

        let wideCluster = CGRect(x: 0, y: 200, width: 2940, height: 800)
        let wideTiles = ZeroLeakFullScreenEngine.subdivideVisionCluster(wideCluster, imageBounds: fullBounds)
        assertTrue("subdivideVisionCluster: wide cluster splits into 2 overlapping horizontal tiles", wideTiles.count == 2 && wideTiles[0].maxX - wideTiles[1].minX >= 80)

        let screenCluster = CGRect(x: 0, y: 66, width: 2940, height: 1846)
        let quadTiles = ZeroLeakFullScreenEngine.subdivideVisionCluster(screenCluster, imageBounds: fullBounds)
        let quadUnion = quadTiles.reduce(CGRect.null) { $0.union($1) }
        assertTrue("subdivideVisionCluster: full Retina sweep splits into 2x2 overlapping tiles covering 100%", quadTiles.count == 4 && quadUnion == screenCluster)
        assertTrue("subdivideVisionCluster: 2x2 seam overlap >= 160px X and >= 80px Y", quadTiles[0].maxX - quadTiles[1].minX >= 160 && quadTiles[0].maxY - quadTiles[2].minY >= 80)

        // 5K Studio Display (5120x2880) & 6K Pro Display XDR (6016x3384): honors maxTileWidthPx / maxTileHeightPx (P1 #6)
        let bounds5K = CGRect(x: 0, y: 0, width: 5120, height: 2880)
        let tiles5K = ZeroLeakFullScreenEngine.subdivideVisionCluster(bounds5K, imageBounds: bounds5K)
        let union5K = tiles5K.reduce(CGRect.null) { $0.union($1) }
        assertTrue("subdivideVisionCluster: 5K honors maxTileWidth/Height & covers 100%",
                   tiles5K.count > 4 && union5K == bounds5K && tiles5K.allSatisfy { $0.width <= 1652 && $0.height <= 1152 })

        let bounds6K = CGRect(x: 0, y: 0, width: 6016, height: 3384)
        let tiles6K = ZeroLeakFullScreenEngine.subdivideVisionCluster(bounds6K, imageBounds: bounds6K)
        let union6K = tiles6K.reduce(CGRect.null) { $0.union($1) }
        assertTrue("subdivideVisionCluster: 6K honors maxTileWidth/Height & covers 100%",
                   tiles6K.count > 4 && union6K == bounds6K && tiles6K.allSatisfy { $0.width <= 1652 && $0.height <= 1152 })

        // P0 Regression: Centered Long Secrets/PII Crossing the Vertical Mid-Seam (2940x1912, Real Apple Vision `.accurate`)
        // Verifies cross-tile deduplication & horizontal seam stitching eliminates seam truncation and duplicate token minting!
        func runUnifiedTiledVision(image: CGImage, tiles: [CGRect]) -> [MergedOCRLine] {
            let w = CGFloat(image.width)
            let h = CGFloat(image.height)
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            var fragments: [TiledOCRFragment] = []
            var srcIdx = 0
            for (tileIdx, tile) in tiles.enumerated() {
                let roi = CGRect(
                    x: tile.origin.x / w,
                    y: (h - tile.maxY) / h,
                    width: tile.width / w,
                    height: tile.height / h
                )
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.usesLanguageCorrection = false
                req.automaticallyDetectsLanguage = false
                req.recognitionLanguages = ["en-US"]
                req.regionOfInterest = roi
                try? handler.perform([req])
                for obs in (req.results ?? []) {
                    guard let cand = obs.topCandidates(1).first, !cand.string.isEmpty else { continue }
                    let b = obs.boundingBox
                    let pxRect = CGRect(
                        x: tile.minX + b.minX * tile.width,
                        y: tile.minY + (1.0 - b.maxY) * tile.height,
                        width: b.width * tile.width,
                        height: b.height * tile.height
                    )
                    fragments.append(TiledOCRFragment(
                        text: cand.string,
                        confidence: cand.confidence,
                        imagePixelRect: pxRect,
                        tileIndex: tileIdx,
                        tilePixelRect: tile,
                        sourceIndex: srcIdx
                    ))
                    srcIdx += 1
                }
            }
            return ZeroLeakFullScreenEngine.mergeTiledVisionLines(fragments)
        }

        // Render all 6 P0 seam-crossing cases centered horizontally across `x = 1470` on 2940x1912 Retina!
        do {
            let w = 2940, h = 1912
            if let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ) {
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                let font = CTFontCreateWithName("Menlo" as CFString, 26.0, nil) // 13pt @ 2x Retina
                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: CGColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)
                ]
                let seamCases: [String] = [
                    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
                    "Credit Card: 4494600010910385",
                    "Password: bluehorsebattery99",
                    "postgres://admin:Sup3rS3cretP@ss99@db.prod.internal:5432/app",
                    "P<CANMARTIN<<SARAH<<<<<<<<<<<<<<<<<<<<<<<<<<",
                    "OPENAI_API_KEY=sk-proj-CenterSeamTest9876543210ABCDE"
                ]
                for (idx, txt) in seamCases.enumerated() {
                    let ctLine = CTLineCreateWithAttributedString(CFAttributedStringCreate(kCFAllocatorDefault, txt as CFString, attrs as CFDictionary)!)
                    let lineW = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
                    let drawX = (CGFloat(w) - lineW) * 0.5 // dead-center across x=1470 vertical seam!
                    let drawY = CGFloat(h) - 240.0 - CGFloat(idx) * 110.0
                    ctx.textPosition = CGPoint(x: drawX, y: drawY)
                    CTLineDraw(ctLine, ctx)
                }
                if let seamImg = ctx.makeImage() {
                    let merged = runUnifiedTiledVision(image: seamImg, tiles: quadTiles)
                    let mergedTexts = merged.map(\.text)
                    let seamDet = PIIDetector()
                    let spansPerLine = seamDet.detectOrderedLines(mergedTexts)
                    var detectedByCat: [String: [String]] = [:]
                    for (line, spans) in zip(mergedTexts, spansPerLine) {
                        for sp in spans {
                            detectedByCat[sp.category, default: []].append(String(line[sp.range]))
                        }
                    }
                    assertTrue("P0 Seam Stitch: centered JWT detected as 1 unified JWT (no split/leak)",
                               detectedByCat["JWT"]?.count == 1)
                    assertTrue("P0 Seam Stitch: centered Credit Card: 4494600010910385 detected as 1 CARD",
                               detectedByCat["CARD"] == ["4494600010910385"])
                    assertTrue("P0 Seam Stitch: centered Password: bluehorsebattery99 masks full value (no tail leak)",
                               detectedByCat["SECRET"] == ["bluehorsebattery99"])
                    assertTrue("P0 Seam Stitch: centered postgres:// DB URI masks Sup3rS3cretP@ss99",
                               detectedByCat["DB_URI_SECRET"] == ["Sup3rS3cretP@ss99"])
                    assertTrue("P0 Seam Stitch: centered 44-char Passport MRZ detected cleanly",
                               detectedByCat["PASSPORT_MRZ"]?.count == 1)
                    assertTrue("P0 Seam Stitch: centered OpenAI key detected as 1 single token (no duplicate minting)",
                               detectedByCat["OPENAI_KEY"]?.count == 1 && seamDet.vault.uniqueTokenCount() == 6)
                } else {
                    assertTrue("P0 centered seam bitmap creation", false)
                }
            }
        }

        // End-to-end 2940x1912 dense 8pt Excel drag-stability verification across 2 shifted positions using unified cross-tile merge
        func renderDenseExcelRetina(dx: CGFloat, dy: CGFloat) -> CGImage? {
            let w = 2940, h = 1912
            guard let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ) else { return nil }
            ctx.setFillColor(red: 0.94, green: 0.94, blue: 0.95, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let ox = 420 + dx
            let oy = 320 + dy
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: ox, y: oy, width: 1700, height: 600))
            let font = CTFontCreateWithName("Arial" as CFString, 16.0, nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)]
            let rows: [(String, String)] = [
                ("267-51-5226", "This is a test: CC# 4494600010910385 and SSN: 633-68-0714 and also 257-78-5534"),
                ("512-34-8821", "This is a test: CC# 4494600010910385 and SSN: 633-68-0714 and also 257-78-5535"),
                ("384-42-2569", "This is a test: CC# 4494600010910385 and SSN: 633-68-0714 and also 257-78-5536"),
                ("107-95-0740", "This is a test: CC# 4494600010910385 and SSN: 633-68-0714 and also 257-78-5537")
            ]
            for (idx, r) in rows.enumerated() {
                let y = oy + 420 - CGFloat(idx) * 24.0
                for (xOff, txt) in [(680.0, r.0), (820.0, r.1)] {
                    let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(kCFAllocatorDefault, txt as CFString, attrs as CFDictionary)!)
                    ctx.textPosition = CGPoint(x: ox + xOff, y: y)
                    CTLineDraw(line, ctx)
                }
            }
            return ctx.makeImage()
        }

        let dragExpected = ["267-51-5226", "512-34-8821", "384-42-2569", "107-95-0740", "257-78-5534", "257-78-5535", "257-78-5536", "257-78-5537"]
        for (posName, dx, dy) in [("pos0", CGFloat(0), CGFloat(0)), ("dragged", CGFloat(37), CGFloat(-23))] {
            if let img = renderDenseExcelRetina(dx: dx, dy: dy) {
                let merged = runUnifiedTiledVision(image: img, tiles: quadTiles)
                let lines = merged.map(\.text)
                let det = PIIDetector()
                let spansPerLine = det.detectOrderedLines(lines)
                var allDetectedRaw = Set<String>()
                var cardHits = 0
                for (line, spans) in zip(lines, spansPerLine) {
                    for sp in spans {
                        allDetectedRaw.insert(String(line[sp.range]))
                        if sp.category == "CARD" { cardHits += 1 }
                    }
                }
                let missed = dragExpected.filter { !allDetectedRaw.contains($0) }
                assertTrue("2940x1912 8pt dense table unified tiled OCR (\(posName)) catches all 8 SSNs + 4 CC# (missed=\(missed), cards=\(cardHits))", missed.isEmpty && cardHits == 4)
            } else {
                assertTrue("Dense Excel Retina bitmap setup (\(posName))", false)
            }
        }
    }

    // 14. Sub-Token Vision Box Localization (URLs, DB URIs, query params, semicolon-joined emails, multi-word punctuation)
    do {
        // 14a. Segment splitting
        let urlStr = "https://digital.fidelity.com/ftgw/digital/portfolio/positions#Z09190190"
        let zRange = urlStr.range(of: "Z09190190")!
        let urlSegs = SubTokenBoxLocalizer.splitIntoTokenSegments(in: urlStr, spanRange: zRange)
        assertTrue("SubToken split single URL token count", urlSegs.count == 1)
        assertEq("SubToken split single URL enclosing token", String(urlStr[urlSegs[0].enclosingTokenRange]), urlStr)

        let multiStr = "Pay:4111 1111 1111 1111;ok"
        let mRange = multiStr.range(of: "4111 1111 1111 1111")!
        let mSegs = SubTokenBoxLocalizer.splitIntoTokenSegments(in: multiStr, spanRange: mRange)
        assertTrue("SubToken split multi-word attached punctuation count", mSegs.count == 3)
        assertEq("SubToken split leading token", String(multiStr[mSegs[0].enclosingTokenRange]), "Pay:4111")
        assertEq("SubToken split middle whole tokens", String(multiStr[mSegs[1].segmentRange]), "1111 1111")
        assertEq("SubToken split trailing token", String(multiStr[mSegs[2].enclosingTokenRange]), "1111;ok")

        let cleanWord = "Account 123456789 end"
        let cSegs = SubTokenBoxLocalizer.splitIntoTokenSegments(in: cleanWord, spanRange: cleanWord.range(of: "123456789")!)
        assertTrue("SubToken split clean word is fast-path (segment == enclosing)", cSegs.count == 1 && cSegs[0].segmentRange == cSegs[0].enclosingTokenRange)

        // 14b. X-column merge for vertically split glyphs (e.g. semicolon/colon/i)
        let splitSemicolon = [
            CGRect(x: 0.10, y: 0.55, width: 0.02, height: 0.06),
            CGRect(x: 0.102, y: 0.30, width: 0.018, height: 0.12),
            CGRect(x: 0.15, y: 0.30, width: 0.04, height: 0.30)
        ]
        assertTrue("SubToken mergeXColumns merges stacked semicolon dots", SubTokenBoxLocalizer.mergeXColumns(splitSemicolon).count == 2)

        // 14c. End-to-end rendered CVPixelBuffer -> VNRecognizeTextRequest -> SubTokenBoxLocalizer
        func makeRenderedLineBuffer(
            attrString: NSAttributedString,
            bg: NSColor,
            scale: CGFloat,
            primaryW: CGFloat,
            primaryH: CGFloat,
            originXPt: CGFloat,
            originYPtFromTop: CGFloat
        ) -> (CVPixelBuffer, CoordinateMapper, CGRect)? {
            let pxW = Int(primaryW * scale)
            let pxH = Int(primaryH * scale)
            var pbOpt: CVPixelBuffer?
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            guard CVPixelBufferCreate(kCFAllocatorDefault, pxW, pxH, kCVPixelFormatType_32BGRA, pbAttrs as CFDictionary, &pbOpt) == kCVReturnSuccess,
                  let pb = pbOpt else {
                return nil
            }
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            guard let base = CVPixelBufferGetBaseAddress(pb),
                  let ctx = CGContext(
                      data: base,
                      width: pxW,
                      height: pxH,
                      bitsPerComponent: 8,
                      bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                  ) else {
                return nil
            }
            ctx.setFillColor(bg.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.saveGState()
            ctx.scaleBy(x: scale, y: scale)
            let prevCtx = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let baselineYFromBottom = primaryH - originYPtFromTop
            attrString.draw(at: NSPoint(x: originXPt, y: baselineYFromBottom))
            NSGraphicsContext.current = prevCtx
            ctx.restoreGState()

            let mapper = CoordinateMapper(
                primaryWidthPoints: primaryW,
                primaryHeightPoints: primaryH,
                imageWidthPixels: pxW,
                imageHeightPixels: pxH
            )
            let tilePx = CGRect(x: 0, y: 0, width: pxW, height: pxH)
            return (pb, mapper, tilePx)
        }

        struct SubTokenCase {
            let name: String
            let text: String
            let target: String
            let font: NSFont
            let fg: NSColor
            let bg: NSColor
            let dualToneSplit: Int?
            let scale: CGFloat
            let maxWidthRatioOfLine: CGFloat
        }

        let sf13 = NSFont.systemFont(ofSize: 13)
        let menlo12 = NSFont(name: "Menlo", size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let subTokenCases: [SubTokenCase] = [
            SubTokenCase(
                name: "Fidelity URL Chrome light dual-tone 2x",
                text: "https://digital.fidelity.com/ftgw/digital/portfolio/positions#Z09190190",
                target: "Z09190190",
                font: sf13,
                fg: NSColor(calibratedWhite: 0.42, alpha: 1),
                bg: NSColor(calibratedRed: 0.91, green: 0.92, blue: 0.93, alpha: 1),
                dualToneSplit: 28,
                scale: 2,
                maxWidthRatioOfLine: 0.30
            ),
            SubTokenCase(
                name: "Fidelity URL Chrome dark dual-tone 2x",
                text: "digital.fidelity.com/ftgw/digital/portfolio/positions#Z09190190",
                target: "Z09190190",
                font: sf13,
                fg: NSColor(calibratedWhite: 0.62, alpha: 1),
                bg: NSColor(calibratedRed: 0.16, green: 0.17, blue: 0.19, alpha: 1),
                dualToneSplit: 20,
                scale: 2,
                maxWidthRatioOfLine: 0.32
            ),
            SubTokenCase(
                name: "Fidelity URL 1x non-Retina",
                text: "https://digital.fidelity.com/ftgw/digital/portfolio/positions#Z09190190",
                target: "Z09190190",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 1,
                maxWidthRatioOfLine: 0.30
            ),
            SubTokenCase(
                name: "Narrow prefix URL #Z09190190",
                text: "illlllllll.iiiiii.com/ft/il/li#Z09190190",
                target: "Z09190190",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.45
            ),
            SubTokenCase(
                name: "Wide prefix URL #Z09190190",
                text: "WWWWWWWWWW.MMMMMM.com/WW/MM#Z09190190",
                target: "Z09190190",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.35
            ),
            SubTokenCase(
                name: "Query card URL",
                text: "https://example.com/checkout?card=4111111111111111&ok=1",
                target: "4111111111111111",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.45
            ),
            SubTokenCase(
                name: "Query GitHub token URL",
                text: "https://github.com/org/repo/blob/main/env?token=ghp_1234567890abcdefghij1234567890",
                target: "ghp_1234567890abcdefghij1234567890",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.60
            ),
            SubTokenCase(
                name: "DB URI password (Menlo 12)",
                text: "user:P@ss99@db.prod.internal:5432/app",
                target: "P@ss99",
                font: menlo12,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.30
            ),
            SubTokenCase(
                name: "Semicolon emails (first)",
                text: "Contact: alice.smith@example.com;bob@test.org",
                target: "alice.smith@example.com",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.65
            ),
            SubTokenCase(
                name: "Semicolon emails (second)",
                text: "Contact: alice.smith@example.com;bob@test.org",
                target: "bob@test.org",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.45
            ),
            SubTokenCase(
                name: "Multi-word card with attached prefix/suffix punctuation",
                text: "Pay:4111 1111 1111 1111;ok",
                target: "4111 1111 1111 1111",
                font: sf13,
                fg: .black,
                bg: .white,
                dualToneSplit: nil,
                scale: 2,
                maxWidthRatioOfLine: 0.85
            )
        ]

        for tc in subTokenCases {
            let attr = NSMutableAttributedString(string: tc.text, attributes: [.font: tc.font, .foregroundColor: tc.fg])
            if let split = tc.dualToneSplit {
                let primaryColor = tc.bg.brightnessComponent < 0.5 ? NSColor(calibratedWhite: 0.95, alpha: 1) : NSColor(calibratedWhite: 0.12, alpha: 1)
                let startOff = tc.text.hasPrefix("https://") ? 8 : 0
                if split > startOff {
                    attr.addAttribute(.foregroundColor, value: primaryColor, range: NSRange(location: startOff, length: split - startOff))
                }
            }
            let primaryW: CGFloat = 1000
            let primaryH: CGFloat = 80
            let originX: CGFloat = 40
            guard let (pb, mapper, tilePx) = makeRenderedLineBuffer(
                attrString: attr,
                bg: tc.bg,
                scale: tc.scale,
                primaryW: primaryW,
                primaryH: primaryH,
                originXPt: originX,
                originYPtFromTop: 50
            ) else {
                assertTrue("SubToken buffer setup (\(tc.name))", false)
                continue
            }

            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            req.automaticallyDetectsLanguage = false
            req.recognitionLanguages = ["en-US"]
            try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([req])

            guard let obs = req.results?.first,
                  let cand = obs.topCandidates(1).first,
                  let range = cand.string.range(of: tc.target),
                  let fullObsAppKit = Optional(mapper.visionNormalizedToAppKit(obs.boundingBox, insideCrop: tilePx)),
                  let localized = SubTokenBoxLocalizer.boundingBoxAppKit(
                      for: range,
                      in: cand,
                      tilePixelRect: tilePx,
                      pixelBuffer: pb,
                      mapper: mapper
                  ) else {
                assertTrue("SubToken OCR/locate (\(tc.name))", false)
                continue
            }

            // Ground-truth X bounds in AppKit points
            let prefixStr = String(tc.text[..<tc.text.range(of: tc.target)!.lowerBound])
            let gtMinX = originX + (prefixStr as NSString).size(withAttributes: [.font: tc.font]).width
            let gtMaxX = originX + ((prefixStr + tc.target) as NSString).size(withAttributes: [.font: tc.font]).width
            // Exact pill horizontal bounds match `ZeroLeakFullScreenEngine.clampVisual` (`dx: -5`)
            let pillMinX = localized.minX - 5.0
            let pillMaxX = localized.maxX + 5.0
            let coversSecret = (pillMinX <= gtMinX + 0.5) && (pillMaxX >= gtMaxX - 0.5)
            let isNarrowed = localized.width <= fullObsAppKit.width * tc.maxWidthRatioOfLine
            assertTrue(
                "SubToken \(tc.name): covers secret & narrows (pill=[\(Int(pillMinX))..\(Int(pillMaxX))] gt=[\(Int(gtMinX))..\(Int(gtMaxX))] w=\(Int(localized.width))/\(Int(fullObsAppKit.width)))",
                coversSecret && isNarrowed
            )

            // Verify closed-loop rejection on a mismatched target string (must return nil to fail closed!)
            if tc.name == "Fidelity URL Chrome light dual-tone 2x" {
                let tokPx = CGRect(
                    x: tilePx.minX + obs.boundingBox.minX * tilePx.width,
                    y: tilePx.minY + (1.0 - obs.boundingBox.maxY) * tilePx.height,
                    width: obs.boundingBox.width * tilePx.width,
                    height: obs.boundingBox.height * tilePx.height
                )
                let fakeToken = tc.text.replacingOccurrences(of: "Z09190190", with: "Q09190190")
                let fStart = fakeToken.distance(from: fakeToken.startIndex, to: fakeToken.range(of: "Q09190190")!.lowerBound)
                let fEnd = fakeToken.count
                let rejected = SubTokenBoxLocalizer.localizeSubTokenPixelRect(
                    token: fakeToken,
                    spanStart: fStart,
                    spanEnd: fEnd,
                    tokenPixelRect: tokPx,
                    pixelBuffer: pb
                )
                assertTrue("SubToken closed-loop verification fails closed on mismatched chars", rejected == nil)
            }
        }
    }

    print("Hardened English Unit & Regression Tests (\(d.ruleCount) rules + Pure-Swift ONNX GLiNER): \(failed == 0 ? "ALL \(total)/\(total) ASSERTIONS PASSED" : "\(failed)/\(total) FAILED")")
    return failed == 0
}

func runPrecisionRecallAudit(withSemanticModel: Bool) -> Bool {
    let d = PIIDetector()
    let ai = withSemanticModel ? SemanticPIIEngine() : nil
    defer { ai?.stop() }
    if let ai {
        ai.updateRules(labels: CustomRulesConfig.defaultAILabels, threshold: CustomRulesConfig.default.aiThreshold)
        let sem = DispatchSemaphore(value: 0)
        ai.onStateChanged = { state, _ in
            if state == .ready || state == .failed || state == .unavailable { sem.signal() }
        }
        ai.startAsync()
        _ = sem.wait(timeout: .now() + 10.0)
        guard ai.isReady else {
            print("ONNX engine not ready. Verify the ONNX Runtime and model paths in README.md.")
            return false
        }
    }

    func detect(_ lines: [String]) -> [[PIISpan]] {
        let ruleSpans = d.detectOrderedLines(lines)
        guard let ai else { return ruleSpans }
        return d.mergeSemanticSpans(lines: lines, stage1PerLine: ruleSpans, semanticPerLine: ai.detectBatch(lines: lines))
    }

    // 60+ Hard Adversarial Real-World English NEGATIVES (browser URLs, OAuth redirects, IDE/Git/SQL/Docker, UI hints, logs, bookmarks)
    let negatives: [(tag: String, line: String)] = [
        // Real browser URLs with complex query strings, base64-like tokens, &, %, #
        ("url_google_search", "https://www.google.com/search?q=article+contains+pii+&sca_esv=a542eeafbe7cc47a&ei=XyZ9abc123&ved=2ahUKEwj9x7K34abc&uact=5"),
        ("url_google_short", "google.com/search?q=article+contains+pii+&sca_esv=a542eeafbe7cc47a"),
        ("url_amazon_dp", "https://www.amazon.com/dp/B09G9FPHY6/ref=sr_1_3?crid=2K8M9N7P5Q3R1&dib=eyJ2IjoiMSJ9&keywords=usb+c+hub&qid=1734392811&sprefix=usb"),
        ("url_github_pr", "https://github.com/org/pii-redactor/pull/492/files#diff-a9f8e7d6c5b4a3f2e1d0c9b8a7f6e5d4R128"),
        ("url_oauth_state", "https://accounts.google.com/o/oauth2/v2/auth?client_id=1098234-abc9x7K.apps.googleusercontent.com&redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb&state=St4t3_9xK2&scope=openid"),
        ("url_jira_filter", "https://acme.atlassian.net/issues/?jql=project%20%3D%20SEC%20AND%20status%20%3D%20Open&selectedIssue=SEC-4920"),
        ("url_port_no_auth", "https://staging.example.com:8443/api/v2/health?region=us-west-2&trace=9a8b7c6d5e4f"),
        ("url_youtube", "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL9tY0BWXOZFv7&index=4&t=128s"),
        ("url_figma", "https://www.figma.com/file/AbC123XyZ987/Design-System-v4?type=design&node-id=1428-9021&mode=dev"),
        // Password / Auth UI hints & shell commands (adversarial near-miss negatives!)
        ("pw_hint_required", "Enter password (required)"),
        ("pw_hint_case", "Password is case-sensitive and must be 12+ characters."),
        ("pw_hint_forgot", "Forgot password? Reset via email or hardware security key."),
        ("pw_hint_policy", "Password policy: alphanumeric, non-empty, auto-generated single-use tokens."),
        ("pw_shell_pwd", "pwd /Users/dev/Projects/parachute"),
        ("pw_cli_flag", "psql --host=localhost --port=5432 --password --username=postgres"),
        ("pw_token_echo", "Redacted password is [SECRET_1] in Layer 1 view."),
        ("pw_prose_doc", "Never hardcode a password or secret token inside public repositories."),
        ("pw_secret_sauce", "The secret sauce behind our v2.4 model is deterministic quantization."),
        // OTP / Numeric / Footprint adversarial negatives
        ("otp_footprint", "Memory footprint: 4096 KB in 2026 (RSS 318 MB)"),
        ("otp_hotspot", "Personal Hotspot connected on channel 149 (5180 MHz)"),
        ("otp_laptop", "MacBook Pro laptop battery cycle count: 142 (year 2026)"),
        ("num_zoom_id", "Zoom Meeting ID: 842 9102 3312 | Passcode: none"),
        ("num_order_id", "Order ID #9823471201 confirmed on 12/16/2026 — Total $129.99"),
        ("num_tracking", "FedEx Tracking #9400111899223847123456 departed Memphis hub"),
        ("num_invoice", "Invoice #20261216001 | Account settings updated for user #99210482"),
        ("num_bad_bin", "Hardware Serial: 9000 0000 0000 0009 (rev 2.1)"),
        ("num_fake_cc", "Fake credit card: 4532-0151-1283-0367"),
        ("num_invalid_debit", "Invalid debit card: 4532-0151-1283-0367"),
        ("num_bad_ein", "Internal reference: 12-3456789 (non-tax build identifier)"),
        ("num_bad_ssn", "Test pattern: 000-45-6789 and 666-12-3456 and 901-12-3456"),
        ("num_bad_iban", "Checksum fail test: DE89 3704 0044 0532 0130 01"),
        ("num_bad_aba", "Wire routing invalid checksum: 021000022"),
        ("num_bad_mrz", "ZE000509<0CAN8501019F2301147<<<"),
        // Email / Handle / Mention adversarial negatives
        ("email_slack_prose", "ping bob@slack. thanks for jumping on the call!"),
        ("email_team_prose", "Contact @team. Please review PR #1248 before Friday 5pm."),
        ("email_hashtag", "Follow @OpenAI and #Release2026 for live release notes!"),
        ("email_decorator", "@MainActor final class ShieldController: NSObject"),
        // Browser bookmarks, brands, public figures & normal dates (Tier 1 default keeps names/addresses opt-in)
        ("bm_claude", "Claude"),
        ("bm_chase", "Chase"),
        ("bm_devin", "Devin"),
        ("bm_bar", "My Drive - Google...   Google Calendar   GitHub   Amazon Web Services   ChatGPT   Claude   Fidelity Investments"),
        ("news_brands", "Databricks' New Funding Round vs Snowflake's Valuation"),
        ("public_person_addr", "Warren Buffett spoke in Omaha; Google HQ is at 1600 Amphitheatre Pkwy, Mountain View, CA 94043."),
        ("normal_date", "Meeting scheduled for 11/03/2025 with Dr. Emily Rodriguez regarding Q4 roadmap."),
        ("finance_tickers", "Watchlist: $AAPL $BRK.B $MSFT $NKE $NVDA $SPY market_quotes tier 2"),
        // IDE / Code / Terminal / Git / SQL / Docker / Logs
        ("ide_swift", "func processAndPublishLayer1(privateSlot: PrivateSurfaceSlot, doFullSweep: Bool)"),
        ("ide_git", "git commit -m 'Fix CVMetalTextureCache race in MetalDirectPresenter'"),
        ("ide_log", "ERROR 2026-12-16 22:11:47 [Parachute] status=200 latency=14.2ms pid=66342"),
        ("ide_path", "/Users/dev/Projects/parachute/Sources/ParachuteCore/SemanticPIIEngine.swift:412"),
        ("ide_json", "\"aiLabels\": [\"bank account number\", \"dob\"]"),
        ("ide_sql", "SELECT count(*) FROM audit_events WHERE created_at >= '2026-12-01' LIMIT 100;"),
        ("ide_ts", "const apiEndpoint = process.env.NEXT_PUBLIC_BASE_URL ?? 'https://api.example.com/v2';"),
        ("ide_pr", "Merge pull request #492 from feature/zero-copy-vision-roi (+142 -38)"),
        ("ide_docker", "CONTAINER ID   IMAGE                  STATUS          PORTS                    NAMES"),
        ("ide_metrics", "p50=11.3ms p95=46.4ms p99=99.4ms rss=396MB threads=20 fps=59.8"),
        ("ide_diff", "6 files changed +253 -159 >"),
        ("ide_ident", "Call ZeroLeakFullScreenEngine.processAndPublishLayer1 with PrivateSurfaceSlot2"),
        ("ide_version", "Upgraded onnxruntime-osx-arm64 from v1.18.0 to v1.32.0-Beta2 (45 MB dylib)"),
        ("ide_flask", "pip install flask-sqlalchemy-migration-tool disk-utilization-monitor-v2"),
        ("mac_settings", "System Settings > Privacy & Security > Screen & System Audio Recording"),
        ("ui_buttons", "Review | Allow Once | Keep Blocked (Deny) | Edit Custom Rules... | Audit Log..."),
        ("slack_deploy", "Deploying v0.3.1 to staging cluster us-west-2 at 14:30 UTC, ETA 5 mins."),
        ("prose_addr_field", "Update the street address field validation to handle international postal codes."),
        ("prose_passport", "Please upload a clear photo of your Passport Number or Driver's License."),
        // Fidelity / Brokerage portfolio market & table header negatives (real UI screenshot!)
        ("fid_market_row", "Dow Jones 48,892.99 +976.57 (2.04%)   Nasdaq 24,334.172   S&P 500 7,175.03"),
        ("fid_table_hdr", "Symbol | Last price | Today's gain/loss | Total gain/loss | Current value | % of account"),
        ("fid_roth_limit", "Roth IRA 2026 contribution limit is $7,000 ($124,500 balance)"),
        ("readme_secrets_ocr", "Fast local matching for API keys and secrets (OpenAl,"),
        ("readme_auth_tech", "Supports OAuth2, Auth0, FIDO2, WebAuthn, TLSv1.3, and Passkeys without hardcoded secrets."),
        ("readme_pw_managers", "Immediately blacks out windows belonging to password managers (1Password, Keychain Access, Passwords, Bitwarden, KeePassXC, Messages)"),
        ("github_commit_sha", "Fix semantic SECRET false positives on prose plurals and password-manager names b8a3418"),
        ("github_commit_trunc", "Fix semantic SECRET false positives on prose plurals and password-manager...")
    ]

    // High-Risk Real-World English POSITIVES (STRICT full-span recall scoring: NO partial-match loophole!)
    let positives: [(tag: String, line: String, expectedSubstrings: [String])] = [
        // Cloud / Developer / Auth Secrets
        ("pos_openai_ssn", "OPENAI_API_KEY=sk-proj-9876543210XYZ SSN: 123-45-6789", ["sk-proj-9876543210XYZ", "123-45-6789"]),
        ("pos_anthropic", "export ANTHROPIC_API_KEY=sk-ant-api03-ABCDEFGH1234567890abcdef", ["sk-ant-api03-ABCDEFGH1234567890abcdef"]),
        ("pos_aws_pair", "AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE aws_secret_access_key=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", ["AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"]),
        ("pos_azure", "AccountKey=8fK2mN9pQ4rS7tU1vW5xY0zA3bC6dE9fG2hJ5kL8mN0pQ==", ["8fK2mN9pQ4rS7tU1vW5xY0zA3bC6dE9fG2hJ5kL8mN0pQ=="]),
        ("pos_twilio", "Twilio auth_token " + ("SK" + "8a4b2c9d0e1f3a5b7c8d9e0f1a2b3c4d"), ["SK" + "8a4b2c9d0e1f3a5b7c8d9e0f1a2b3c4d"]),
        ("pos_github", "export GITHUB_TOKEN=ghp_1234567890abcdef1234567890abcdef1234", ["ghp_1234567890abcdef1234567890abcdef1234"]),
        ("pos_stripe", "STRIPE_SECRET=" + ("sk_live_" + "51N9xK2mN8pQ4rS7tU1vW5xY0zA"), ["sk_live_" + "51N9xK2mN8pQ4rS7tU1vW5xY0zA"]),
        ("pos_dburi_at", "DATABASE_URL=postgresql://admin:Sup3rS3cretP@ss99@prod-db.internal:5432/billing", ["Sup3rS3cretP@ss99"]),
        ("pos_rediss", "REDIS_URL=rediss://:CacheSecret2026!@redis.internal:6380/0", ["CacheSecret2026!"]),
        ("pos_https_auth", "https://ci_bot:DeployPass#99@registry.corp.internal/packages", ["DeployPass#99"]),
        ("pos_jwt", "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c", ["eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NSJ9.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"]),
        ("pos_gcp_pem", #"  "private_key": "-----BEGIN PRIVATE KEY-----\nMIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYw\n-----END PRIVATE KEY-----\n""#, ["MIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYw"]),
        // Passwords & 2FA / OTP
        ("pos_wifi_pw", "Hey Sarah, our office WiFi password is bluehorsebattery99 please don't share externally.", ["bluehorsebattery99"]),
        ("pos_login_pw", "Use login username jsmith_admin and password sunset2026! to access staging.", ["sunset2026!"]),
        ("pos_passcode", "Mom's netflix passcode is MangoTree#842 don't forget.", ["MangoTree#842"]),
        ("pos_wifi_5ghz", "WiFi (5GHz) password is Tr0ub4dor&3xK! please rotate next month.", ["Tr0ub4dor&3xK!"]),
        ("pos_weak_pwd", "wifi pwd is mapleleaf88", ["mapleleaf88"]),
        ("pos_short_pw", "My password is Pass!2026.", ["Pass!2026"]),
        ("pos_otp_with_year", "Your 2FA code 482910 expires in 2026.", ["482910"]),
        // Financial & Payment
        ("pos_card_cvv", "Customer Daniel Patel paid with Visa 4532-0151-1283-0366 CVV: 842.", ["4532-0151-1283-0366", "842"]),
        ("pos_iban", "Beneficiary: Hannah Brooks, IBAN DE89370400440532013000", ["DE89370400440532013000"]),
        ("pos_aba_acct", "Wire $4,500 to Chase routing 021000021 checking account 492018374651.", ["021000021", "492018374651"]),
        ("pos_brokerage_routing", "Brokerage: 263290291 · Routing number", ["263290291"]),
        ("pos_roth_ira", "ROTH IRA   563290292", ["563290292"]),
        ("pos_acct_short", "Checking acct 884120931422 balance", ["884120931422"]),
        // Government, Tax, Identity & Health IDs
        ("pos_ssn_spaced", "Employee Social Security Number: 123 45 6789", ["123 45 6789"]),
        ("pos_ein", "Form W-2 Employer ID (EIN): 12-3456789", ["12-3456789"]),
        ("pos_itin", "IRS Taxpayer ITIN: 912-78-1234", ["912-78-1234"]),
        ("pos_passport_inline", "Traveler Passport No: ZE000509 issued in Ottawa.", ["ZE000509"]),
        ("pos_mrz_td3", "ZE000509<9CAN8501019F2301147<<<", ["ZE000509<9CAN8501019F2301147<<<"]),
        ("pos_dl_inline", "California Driver's License: D8429104 expires 2029.", ["D8429104"]),
        ("pos_health_id", "Aetna Insurance Member ID: W982341002 Group 4412", ["W982341002"]),
        // Contact & DOB
        ("pos_email_sentence_phone", "Send to david.kim@acme-fin.com. Please call (415) 555-0192 or +44 20 7946 0958.", ["david.kim@acme-fin.com", "(415) 555-0192", "+44 20 7946 0958"]),
        ("pos_dob_both", "Patient John Smith DOB 04/12/1988 verified; applicant born March 15, 1991.", ["04/12/1988", "March 15, 1991"])
    ]

    let mode = withSemanticModel ? "rules + AI, threshold=\(CustomRulesConfig.default.aiThreshold)" : "deterministic rules"
    print("=== NEGATIVE AUDIT (\(negatives.count) English desktop lines, \(mode)) ===")
    let negLines = negatives.map { $0.line }
    let tNeg0 = ProcessInfo.processInfo.systemUptime
    let negMerged = detect(negLines)
    let negMs = (ProcessInfo.processInfo.systemUptime - tNeg0) * 1000.0
    var negFP = 0
    for (i, item) in negatives.enumerated() {
        let spans = negMerged[i].map { "\($0.category):\"\(item.line[$0.range])\"" }
        if !spans.isEmpty {
            negFP += spans.count
            print("  [FP] \(item.tag): \(spans)")
        }
    }
    print(String(format: "Total Negative FPs: %d/%d lines (scanned in %.1fms)\n", negFP, negatives.count, negMs))

    let expectedTotal = positives.reduce(0) { $0 + $1.expectedSubstrings.count }
    print("=== POSITIVE AUDIT (\(positives.count) English High-Risk PII Lines, \(expectedTotal) Expected Entities — STRICT FULL-SPAN SCORING) ===")
    let posLines = positives.map { $0.line }
    let tPos0 = ProcessInfo.processInfo.systemUptime
    let posMerged = detect(posLines)
    let posMs = (ProcessInfo.processInfo.systemUptime - tPos0) * 1000.0
    var tp = 0
    var fn = 0
    var posExtraFP = 0
    for (i, item) in positives.enumerated() {
        let detectedTexts = posMerged[i].map { String(item.line[$0.range]) }
        let desc = posMerged[i].map { "\($0.category):\"\(item.line[$0.range])\"" }
        var missed: [String] = []
        for exp in item.expectedSubstrings {
            // STRICT SCORER: detected span MUST cover the ENTIRE expected secret (no partial-leak passes!)
            if detectedTexts.contains(where: { $0.localizedCaseInsensitiveContains(exp) }) {
                tp += 1
            } else {
                fn += 1
                missed.append(exp)
            }
        }
        for det in detectedTexts {
            let matchesExpected = item.expectedSubstrings.contains { det.localizedCaseInsensitiveContains($0) }
            if !matchesExpected {
                posExtraFP += 1
                print("  [EXTRA_FP] \(item.tag): \"\(det)\"")
            }
        }
        let status = missed.isEmpty ? "OK" : "MISS(\(missed))"
        print("  [\(status)] \(item.tag): \(desc)")
    }

    let totalFP = negFP + posExtraFP
    let precision = (tp + totalFP) > 0 ? Double(tp) / Double(tp + totalFP) : 1.0
    let recall = (tp + fn) > 0 ? Double(tp) / Double(tp + fn) : 1.0
    let f1 = (precision + recall) > 0 ? (2.0 * precision * recall) / (precision + recall) : 0.0
    print(String(format: "\nSUMMARY: TP=%d/%d | FP=%d (neg=%d, posExtra=%d) | FN=%d | Precision=%.1f%% | Recall=%.1f%% | F1=%.1f%% | PosScan=%.1fms",
                 tp, expectedTotal, totalFP, negFP, posExtraFP, fn, precision * 100, recall * 100, f1 * 100, posMs))
    return totalFP == 0 && fn == 0
}

func runMultiConfigBenchmark() -> Bool {
    let ai = SemanticPIIEngine()
    let sem = DispatchSemaphore(value: 0)
    ai.onStateChanged = { st, _ in
        if st == .ready || st == .failed || st == .unavailable { sem.signal() }
    }
    ai.startAsync()
    _ = sem.wait(timeout: .now() + 10.0)
    guard ai.isReady else {
        print("ONNX engine not ready!")
        return false
    }

    struct ConfigProfile {
        let name: String
        let config: CustomRulesConfig
        let useAI: Bool
        let expectedPositives: [(line: String, expected: [String])]
        let negatives: [String]
        let enforceZeroFP: Bool
        let enforceFullRecall: Bool
    }

    let commonNegs = [
        "https://www.google.com/search?q=article+contains+pii+&sca_esv=a542eeafbe7cc47a&ei=XyZ9abc123&ved=2ahUKEwj9x7K34abc&uact=5",
        "https://accounts.google.com/o/oauth2/v2/auth?client_id=1098234-abc9x7K.apps.googleusercontent.com&state=St4t3_9xK2",
        "Enter password (required)",
        "Password is case-sensitive and must be 12+ characters.",
        "pwd /Users/dev/Projects/parachute",
        "Redacted password is [SECRET_1]",
        "Memory footprint: 4096 KB in 2026",
        "ping bob@slack. thanks for jumping on the call!",
        "Claude",
        "Chase",
        "Devin",
        "Databricks' New Funding Round vs Snowflake's Valuation",
        "func processAndPublishLayer1(privateSlot: PrivateSurfaceSlot, doFullSweep: Bool)",
        "git commit -m 'Fix CVMetalTextureCache race in MetalDirectPresenter'",
        "ERROR 2026-12-16 22:11:47 [Parachute] status=200 latency=14.2ms pid=66342",
        "SELECT count(*) FROM audit_events WHERE created_at >= '2026-12-01' LIMIT 100;",
        "Never hardcode a password or secret token inside public repositories.",
        "6 files changed +253 -159 >",
        "Meeting scheduled for 11/03/2025 with Dr. Emily Rodriguez regarding Q4 roadmap.",
        "Warren Buffett spoke in Omaha; Google HQ is at 1600 Amphitheatre Pkwy, Mountain View, CA 94043.",
        "Zoom Meeting ID: 842 9102 3312 | Passcode: none",
        "Order ID #9823471201 confirmed on 12/16/2026",
        "The secret sauce behind our v2.4 model is simple",
        "Account settings updated for user #99210482 in staging"
    ]

    let corePositives: [(line: String, expected: [String])] = [
        ("OPENAI_API_KEY=sk-proj-9876543210XYZ SSN: 123-45-6789", ["sk-proj-9876543210XYZ", "123-45-6789"]),
        ("DATABASE_URL=postgresql://admin:Sup3rS3cretP@ss99@prod-db.internal:5432/billing", ["Sup3rS3cretP@ss99"]),
        ("WiFi (5GHz) password is Tr0ub4dor&3xK! please rotate", ["Tr0ub4dor&3xK!"]),
        ("Hey Sarah, our office WiFi password is bluehorsebattery99 please don't share externally.", ["bluehorsebattery99"]),
        ("Use login username jsmith_admin and password sunset2026! to access staging.", ["sunset2026!"]),
        ("Mom's netflix passcode is MangoTree#842 don't forget.", ["MangoTree#842"]),
        ("Wire $4,500 to Alice Johnson, Chase bank account number 492018374651.", ["492018374651"]),
        ("Beneficiary: Hannah Brooks, IBAN DE89370400440532013000", ["DE89370400440532013000"]),
        ("Customer Daniel Patel paid with Visa 4532-0151-1283-0366.", ["4532-0151-1283-0366"]),
        ("Send to david.kim@acme-fin.com. Call (415) 555-0192.", ["david.kim@acme-fin.com", "(415) 555-0192"]),
        ("Your 2FA code 482910 expires in 2026.", ["482910"]),
        ("Patient John Smith DOB 04/12/1988 verified.", ["04/12/1988"]),
        ("Employee Jessica Taylor (DOB: 1994-08-22) enrolled in benefits.", ["1994-08-22"]),
        ("Checking acct 884120931422 balance", ["884120931422"]),
        ("wifi pwd is mapleleaf88", ["mapleleaf88"]),
        ("Traveler Passport No: ZE000509 | W-2 EIN: 12-3456789", ["ZE000509", "12-3456789"]),
        // Conversational & Option A Stage 1 rules + non-adjacent Stage 2 semantic rules:
        ("Her birthday is April 12, 1988 on the enrollment form.", ["April 12, 1988"]),
        ("Please deposit the bonus into my Wells Fargo account ending in 884120931422.", ["884120931422"]),
        ("Use the secret WiFi code bluehorsebattery99 for the guest network.", ["bluehorsebattery99"]),
        ("The patient's birth record from onboarding shows April 12, 1988.", ["April 12, 1988"]),
        ("Send the wire payout directly to 884120931422 on her Chase checking acct.", ["884120931422"])
    ]

    let profiles: [ConfigProfile] = [
        ConfigProfile(
            name: "1. Stage1-Only (AI OFF)",
            config: CustomRulesConfig(aiLabels: [], aiThreshold: 0.60),
            useAI: false,
            expectedPositives: corePositives,
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: false
        ),
        ConfigProfile(
            name: "2. Tier1-Default @ 0.50",
            config: CustomRulesConfig(aiLabels: ["bank account number", "dob"], aiThreshold: 0.50),
            useAI: true,
            expectedPositives: corePositives,
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: true
        ),
        ConfigProfile(
            name: "3. Tier1-Default @ 0.55",
            config: CustomRulesConfig(aiLabels: ["bank account number", "dob"], aiThreshold: 0.55),
            useAI: true,
            expectedPositives: corePositives,
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: false
        ),
        ConfigProfile(
            name: "4. Tier1-Default @ 0.60 (Default)",
            config: CustomRulesConfig(aiLabels: ["bank account number", "dob"], aiThreshold: 0.60),
            useAI: true,
            expectedPositives: corePositives,
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: true
        ),
        ConfigProfile(
            name: "5. Tier1-Default @ 0.70",
            config: CustomRulesConfig(aiLabels: ["bank account number", "dob"], aiThreshold: 0.70),
            useAI: true,
            expectedPositives: corePositives,
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: false
        ),
        ConfigProfile(
            name: "6. Tier1-Default @ 0.80",
            config: CustomRulesConfig(aiLabels: ["bank account number", "dob"], aiThreshold: 0.80),
            useAI: true,
            expectedPositives: corePositives,
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: false
        ),
        ConfigProfile(
            name: "7. OptIn-Password+AI @ 0.60",
            config: CustomRulesConfig(aiLabels: ["password", "bank account number", "dob"], aiThreshold: 0.60),
            useAI: true,
            expectedPositives: corePositives + [
                ("My backup password is opensesame", ["opensesame"])
            ],
            negatives: commonNegs,
            enforceZeroFP: true,
            enforceFullRecall: false
        ),
        ConfigProfile(
            name: "8. OptIn-Names+Addr @ 0.60",
            config: CustomRulesConfig(aiLabels: ["name", "street address", "password", "bank account number", "dob"], aiThreshold: 0.60),
            useAI: true,
            expectedPositives: [
                ("Deliver invoice to Michael Chen, 1600 Amphitheatre Pkwy, Mountain View, CA 94043.", ["Michael Chen", "1600 Amphitheatre Pkwy"]),
                ("Patient John Smith DOB 04/12/1988 verified.", ["John Smith", "04/12/1988"]),
                ("Contact David Kim at david.kim@acme-fin.com or (415) 555-0192.", ["David Kim", "david.kim@acme-fin.com", "(415) 555-0192"])
            ],
            negatives: commonNegs.filter { !$0.contains("Warren Buffett") && !$0.contains("Emily Rodriguez") },
            enforceZeroFP: true,
            enforceFullRecall: true
        ),
        ConfigProfile(
            name: "9. Enterprise-Prompt @ 0.60",
            config: CustomRulesConfig(prompt: "Hide 'Project Titan', client companies, and salary figures", aiThreshold: 0.60),
            useAI: true,
            expectedPositives: corePositives + [
                ("We are pitching Project Titan to Acme Corp; candidate annual salary is $185,000.", ["Project Titan", "Acme Corp", "185,000"])
            ],
            negatives: commonNegs,
            // Opt-in `"client company"` intentionally matches real companies (`Chase`, `Databricks`) without hardcoded brand blacklists.
            enforceZeroFP: false,
            enforceFullRecall: true
        )
    ]

    print("\n=== ENGLISH MULTI-CONFIG & aiThreshold BENCHMARK MATRIX (STRICT FULL-SPAN SCORING) ===")
    var allEnforcedPassed = true
    for p in profiles {
        let det = PIIDetector()
        let compiled = p.config.compile()
        det.updateCustomRules(keywords: compiled.keywords, regexRules: compiled.regexRules)
        ai.updateRules(labels: compiled.aiLabels, threshold: compiled.aiThreshold)

        // Negatives
        let nS1 = det.detectOrderedLines(p.negatives)
        let nMerged: [[PIISpan]]
        if p.useAI {
            let nS2 = ai.detectBatch(lines: p.negatives)
            nMerged = det.mergeSemanticSpans(lines: p.negatives, stage1PerLine: nS1, semanticPerLine: nS2)
        } else {
            nMerged = nS1
        }
        var fpDetails: [String] = []
        for (i, line) in p.negatives.enumerated() {
            for sp in nMerged[i] {
                fpDetails.append("\(sp.category):\"\(line[sp.range])\"")
            }
        }

        // Positives (STRICT scorer!)
        let pLines = p.expectedPositives.map { $0.line }
        let pS1 = det.detectOrderedLines(pLines)
        let pMerged: [[PIISpan]]
        if p.useAI {
            let pS2 = ai.detectBatch(lines: pLines)
            pMerged = det.mergeSemanticSpans(lines: pLines, stage1PerLine: pS1, semanticPerLine: pS2)
        } else {
            pMerged = pS1
        }
        var tp = 0
        var fnList: [String] = []
        for (i, item) in p.expectedPositives.enumerated() {
            let texts = pMerged[i].map { String(item.line[$0.range]) }
            for exp in item.expected {
                if texts.contains(where: { $0.localizedCaseInsensitiveContains(exp) }) {
                    tp += 1
                } else {
                    fnList.append(exp)
                }
            }
            for t in texts {
                if !item.expected.contains(where: { t.localizedCaseInsensitiveContains($0) }) {
                    fpDetails.append("POS_EXTRA:\"\(t)\"")
                }
            }
        }
        let fp = fpDetails.count
        let fn = fnList.count
        let prec = (tp + fp) > 0 ? Double(tp) / Double(tp + fp) * 100 : 100
        let rec = (tp + fn) > 0 ? Double(tp) / Double(tp + fn) * 100 : 100
        let paddedName = p.name.padding(toLength: 34, withPad: " ", startingAt: 0)
        print(String(format: "  %@ | TP=%2d FP=%d FN=%d | P=%.1f%% R=%.1f%% | FPs=%@ | Missed=%@",
                     paddedName, tp, fp, fn, prec, rec, "\(fpDetails)", "\(fnList)"))

        if p.enforceZeroFP && fp > 0 { allEnforcedPassed = false }
        if p.enforceFullRecall && fn > 0 { allEnforcedPassed = false }
    }

    ai.stop()
    return allEnforcedPassed
}

func runBatchSizeBenchmark() -> Bool {
    guard SemanticPIIEngine.isRuntimeAvailable else {
        print("ONNX runtime/model missing")
        return false
    }
    let ai = SemanticPIIEngine()
    ai.updateRules(labels: CustomRulesConfig.defaultAILabels, threshold: 0.60)
    ai.startAsync()
    let deadline = Date().addingTimeInterval(15)
    while !ai.isReady && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    guard ai.isReady else { print("ONNX failed to load"); return false }

    // Realistic mixed-length screen lines (short UI labels, medium chat/email lines, long browser/IDE lines)
    let samplePool: [String] = [
        "Inbox",
        "Settings",
        "wifi pwd is mapleleaf88",
        "My temporary passcode is MangoTree#842",
        "Google Calendar",
        "Please wire funds to Chase checking account 004829103472 immediately.",
        "Customer DOB: 04/12/1988 verified during onboarding call with compliance team.",
        "https://www.google.com/search?q=article+contains+pii+&sca_esv=a542eeafbe7cc47a&ved=2ahUKEwj9x7K3",
        "git commit -m 'refactor DirtyRectClusterer to expand margins after cluster merge'",
        "Build complete! (4.12s) 0 warnings, 0 errors across 28 Swift modules.",
        "WiFi (5GHz) password is Tr0ub4dor&3xK! please do not share outside the office.",
        "Order #8849201948 shipped via FedEx tracking 9400111899223847123456.",
        "Enter password (required) - must be at least 12 characters, case-sensitive.",
        "The quarterly planning doc is ready for review before Thursday afternoon sync.",
        "backup password: sunset2026!",
        "SELECT id, status, created_at FROM billing_events WHERE org_id = 48219 ORDER BY created_at DESC LIMIT 50;"
    ]

    func makeLines(_ count: Int) -> [String] {
        (0..<count).map { samplePool[$0 % samplePool.count] }
    }

    print("\n=== ONNX INT8 BATCH SIZE BENCHMARK (Apple Silicon CPU EP, Release) ===")
    let batchSizes = [1, 2, 4, 8, 12]
    let lineCounts = [1, 5, 12, 32, 64]

    // 1. Latency table
    print("\n--- Latency (median of 5 runs, ms) ---")
    var header = "Lines \\ B |"
    for b in batchSizes {
        let lbl = "B=\(b)"
        header += String(repeating: " ", count: max(1, 8 - lbl.count)) + lbl + " |"
    }
    print(header)
    for n in lineCounts {
        let lines = makeLines(n)
        var row = String(format: "%9d |", n)
        for b in batchSizes {
            // warmup
            _ = ai.detectUncachedForBenchmark(lines: lines, batchChunkSize: b)
            var times: [Double] = []
            for _ in 0..<5 {
                let t0 = ProcessInfo.processInfo.systemUptime
                _ = ai.detectUncachedForBenchmark(lines: lines, batchChunkSize: b)
                times.append((ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
            }
            times.sort()
            row += String(format: " %5.1fms |", times[times.count / 2])
        }
        print(row)
    }

    // 2. Determinism / DynamicQuantizeLinear logit drift test on borderline lines!
    let probeLines = [
        "wifi pwd is mapleleaf88",
        "My temporary passcode is MangoTree#842",
        "backup password: sunset2026!",
        "Please wire funds to Chase checking account 004829103472 immediately.",
        "Customer DOB: 04/12/1988 verified during onboarding call with compliance team."
    ]
    let contextA = probeLines
    let contextB = probeLines + Array(repeating: "SELECT id, status, created_at FROM billing_events WHERE org_id = 48219 ORDER BY created_at DESC LIMIT 50; // extra long padding context line to shift DynamicQuantizeLinear min max scale", count: 7)

    print("\n--- DynamicQuantizeLinear Cross-Row Logit Drift (Context A vs Context B) ---")
    for b in batchSizes {
        let outA = ai.detectUncachedForBenchmark(lines: contextA, batchChunkSize: b)
        let outB = ai.detectUncachedForBenchmark(lines: contextB, batchChunkSize: b)
        var maxDelta: Double = 0
        var flipCount = 0
        for i in 0..<probeLines.count {
            let pA = outA[i].first?.probability ?? 0.0
            let pB = outB[i].first?.probability ?? 0.0
            maxDelta = max(maxDelta, abs(pA - pB))
            if outA[i].count != outB[i].count { flipCount += 1 }
        }
        print(String(format: "  B=%2d -> max prob drift = %.6f | detection flips = %d / %d", b, maxDelta, flipCount, probeLines.count))
    }

    ai.stop()
    return true
}

@MainActor
func runVerifyShieldStandbyTest() async -> Bool {
    guard CGPreflightScreenCaptureAccess() else {
        print("Screen Recording access required for --verify-shield-standby")
        return false
    }
    var policy = ActionFirewallPolicy.default
    policy.showApprovalDialog = false
    let shield = ShieldController(firewallPolicy: policy)

    print("[1/5] Starting ShieldController...")
    do {
        try await shield.start(enableFirewall: false, enableSemanticModel: false)
    } catch {
        print("FAIL start:", error)
        return false
    }
    try? await Task.sleep(for: .milliseconds(300))
    guard shield.stats.isRunning, shield.stats.layer1Enabled, shield.captureDisplayIDs.count == shield.stats.connectedDisplayCount,
          shield.overlayWindowIDs.count == 2 * shield.captureDisplayIDs.count else {
        print("FAIL initial active assertions: isRunning=\(shield.stats.isRunning) l1=\(shield.stats.layer1Enabled) ids=\(shield.overlayWindowIDs.count)")
        await shield.stop()
        return false
    }

    print("[2/5] Unchanged display notification keeps the active streams...")
    let stableOverlays = shield.overlayWindowIDs
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
    try? await Task.sleep(for: .milliseconds(200))
    guard shield.overlayWindowIDs == stableOverlays else {
        print("FAIL unchanged display topology replaced an overlay")
        await shield.stop()
        return false
    }

    print("[3/5] Toggling Screen Shield OFF -> Standby (must stopCapture SCStream)...")
    await shield.setScreenShieldEnabled(false)
    try? await Task.sleep(for: .milliseconds(300))
    guard !shield.stats.isRunning, !shield.stats.layer1Enabled, shield.overlayWindowIDs.isEmpty else {
        print("FAIL standby assertions: isRunning=\(shield.stats.isRunning) l1=\(shield.stats.layer1Enabled) ids=\(shield.overlayWindowIDs.count)")
        await shield.stop()
        return false
    }

    print("[4/5] Toggling Screen Shield ON -> Active (clean SCStream restart)...")
    await shield.setScreenShieldEnabled(true)
    try? await Task.sleep(for: .milliseconds(300))
    guard shield.stats.isRunning, shield.stats.layer1Enabled, shield.captureDisplayIDs.count == shield.stats.connectedDisplayCount,
          shield.overlayWindowIDs.count == 2 * shield.captureDisplayIDs.count else {
        print("FAIL resume assertions: isRunning=\(shield.stats.isRunning) l1=\(shield.stats.layer1Enabled) ids=\(shield.overlayWindowIDs.count)")
        await shield.stop()
        return false
    }

    print("[5/5] Coalesced rapid OFF -> ON toggle and display notification...")
    let offTask = Task { @MainActor in
        await shield.setScreenShieldEnabled(false)
    }
    await Task.yield()
    guard shield.effectiveScreenShieldTarget == false else {
        print("FAIL expected OFF target after offTask dispatch")
        await shield.stop()
        return false
    }
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
    await shield.setScreenShieldEnabled(true)
    await offTask.value
    try? await Task.sleep(for: .milliseconds(300))
    guard shield.stats.isRunning, shield.stats.layer1Enabled, shield.captureDisplayIDs.count == shield.stats.connectedDisplayCount,
          shield.overlayWindowIDs.count == 2 * shield.captureDisplayIDs.count else {
        print("FAIL coalesced OFF->ON assertion (isRunning=\(shield.stats.isRunning) l1=\(shield.stats.layer1Enabled) ids=\(shield.overlayWindowIDs.count))")
        await shield.stop()
        return false
    }

    await shield.stop()
    guard !shield.stats.isRunning, shield.overlayWindowIDs.isEmpty else {
        print("FAIL final stop")
        return false
    }
    print("VERIFY_SHIELD_STANDBY: ALL 5 PHASES PASSED!")
    return true
}

if CommandLine.arguments.contains("--observe-display-fixtures") {
    Task { @MainActor in
        do {
            try await observeDisplayFixtures(arguments: Array(CommandLine.arguments.dropFirst(2)))
            exit(0)
        } catch {
            fputs("Display observer error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    RunLoop.main.run()
} else if CommandLine.arguments.contains("--verify-app")
            || CommandLine.arguments.contains("--verify-multi-display")
            || CommandLine.arguments.contains("--verify-original-view-screenshot")
            || CommandLine.arguments.contains("--verify-display-lifecycle") {
    NSApplication.shared.setActivationPolicy(.accessory)
    Task { @MainActor in
        do {
            if let flag = CommandLine.arguments.firstIndex(of: "--verify-app") {
                guard CommandLine.arguments.count == flag + 2 else {
                    throw CocoaError(.fileReadInvalidFileName, userInfo: [NSLocalizedDescriptionKey: "Pass the installed Parachute.app path after --verify-app"])
                }
                try await verifyPackagedApp(at: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
            } else if CommandLine.arguments.contains("--verify-original-view-screenshot") {
                try await verifyOriginalViewScreenshot()
            } else if CommandLine.arguments.contains("--verify-display-lifecycle") {
                try await verifyDisplayLifecycleRecovery()
            } else {
                try await verifyMultiDisplay()
            }
            exit(0)
        } catch {
            fputs("Display verification error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    RunLoop.main.run()
} else if CommandLine.arguments.contains("--unit-test") {
    exit(runDetectorUnitTests() ? 0 : 1)
} else if CommandLine.arguments.contains("--verify-shield-standby") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        let ok = await runVerifyShieldStandbyTest()
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
} else if CommandLine.arguments.contains("--benchmark-pr-stage1") || CommandLine.arguments.contains("--benchmark-pr") {
    exit(runPrecisionRecallAudit(withSemanticModel: CommandLine.arguments.contains("--benchmark-pr")) ? 0 : 1)
} else if CommandLine.arguments.contains("--benchmark-configs") {
    exit(runMultiConfigBenchmark() ? 0 : 1)
} else if CommandLine.arguments.contains("--benchmark-batch") {
    exit(runBatchSizeBenchmark() ? 0 : 1)
} else if CommandLine.arguments.contains("--victim-worker") {
    MainActor.assumeIsolated {
        runVictimWorker()
    }
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        do {
            let ok = try await runAllE2ETests()
            exit(ok ? 0 : 1)
        } catch {
            fputs("[E2E ERROR] \(error)\n", stderr)
            exit(1)
        }
    }
    RunLoop.main.run()
}
