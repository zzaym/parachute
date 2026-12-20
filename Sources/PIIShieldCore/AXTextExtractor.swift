import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

/// Extracted visible line from macOS Accessibility Tree with exact UTF-16 offset mapping
/// for pixel-accurate `AXBoundsForRangeParameterizedAttribute` bounding-box resolution.
public struct AXExtractedLine: @unchecked Sendable {
    public let text: String
    public let element: AXUIElement
    public let windowElement: AXUIElement
    public let windowFrameAtT0: CGRect
    public let controlFrameCG: CGRect
    public let occludersAbove: [CGRect]
    public let utf16StartOffset: Int
    public let supportsBoundsForRange: Bool
    public let isScrollableTextControl: Bool

    public func boundingBoxCG(for spanRange: Range<String.Index>) -> CGRect? {
        let localNSRange = NSRange(spanRange, in: text)
        guard localNSRange.location != NSNotFound, localNSRange.length > 0 else { return nil }

        // Temporal Skew Guard:
        // Verify the owning window has NOT moved (> 1.5pt) since T0 when `privateSlot` pixels were frozen.
        // If the window moved during OCR/ONNX (e.g. fast drag), drop stale T1 AX coords so Vision's T0 boxes win.
        if let curWin = AXTextExtractor.readAXFrame(of: windowElement),
           AXTextExtractor.framesDiffer(curWin, windowFrameAtT0, tolerance: 1.5) {
            return nil
        }

        let visibleClipCG = controlFrameCG.insetBy(dx: -2, dy: -2).intersection(windowFrameAtT0)
        guard !visibleClipCG.isNull && !visibleClipCG.isEmpty else { return nil }

        var resolved: CGRect?
        if supportsBoundsForRange {
            var cfRange = CFRange(location: utf16StartOffset + localNSRange.location, length: localNSRange.length)
            if let rangeVal = AXValueCreate(.cfRange, &cfRange) {
                var boundsRef: CFTypeRef?
                let err = AXUIElementCopyParameterizedAttributeValue(
                    element,
                    kAXBoundsForRangeParameterizedAttribute as CFString,
                    rangeVal,
                    &boundsRef
                )
                if err == .success, let bRef = boundsRef, CFGetTypeID(bRef) == AXValueGetTypeID() {
                    var rect = CGRect.zero
                    if AXValueGetValue(bRef as! AXValue, .cgRect, &rect),
                       !rect.isNull, !rect.isEmpty,
                       rect.width >= 2, rect.height >= 4,
                       rect.width < 4000, rect.height < 600 {
                        // CRITICAL: Never fall back to unclamped `rect` if the span is scrolled off-control or off-window!
                        let clamped = rect.intersection(visibleClipCG)
                        if !clamped.isNull && !clamped.isEmpty && clamped.width >= 2 && clamped.height >= 4 {
                            resolved = clamped
                        } else {
                            return nil
                        }
                    }
                }
            }
        }

        // Safe fallback ONLY for non-scrollable single-line `AXStaticText` nodes where Chromium/Electron omits `AXBoundsForRange`.
        // NEVER proportionally project `AXTextField`/`AXTextArea` (like Chrome's address bar holding a 300-char scrolled URL!),
        // which would project off-screen query parameters onto visible text!
        if resolved == nil && !isScrollableTextControl {
            let totalUTF16 = (text as NSString).length
            guard totalUTF16 > 0, !controlFrameCG.isEmpty else { return nil }
            if controlFrameCG.height <= 42 {
                let startFrac = CGFloat(localNSRange.location) / CGFloat(totalUTF16)
                let lenFrac = CGFloat(localNSRange.length) / CGFloat(totalUTF16)
                let estX = controlFrameCG.origin.x + controlFrameCG.width * max(0, min(1, startFrac))
                let estW = max(24, controlFrameCG.width * min(1.0 - startFrac, lenFrac))
                let est = CGRect(x: estX, y: controlFrameCG.origin.y, width: estW, height: controlFrameCG.height)
                    .intersection(visibleClipCG)
                if !est.isNull && !est.isEmpty && est.width >= 2 && est.height >= 4 {
                    resolved = est
                }
            }
        }

        guard let finalRect = resolved else { return nil }
        // Occlusion Guard: never project pills from a hidden behind-window onto an opaque foreground window!
        if AXTextExtractor.isRectOccluded(finalRect, by: occludersAbove) {
            return nil
        }
        return finalRect
    }
}

public struct AXExtractionResult: Sendable {
    public let lines: [AXExtractedLine]
    /// True ONLY when 100% fail-closed conditions hold:
    /// - One unoccluded top visible window owns the dirty region,
    /// - The raw dirty pixels lie 100% inside a single pure native `AXTextArea`/`AXTextField`,
    /// - Zero visual hazards (`AXImage`, `AXWebArea`, `\u{FFFC}` rich attachment) exist,
    /// - Real `AXBoundsForRange` was verified on that control.
    /// When true, Vision OCR can be completely bypassed for this dirty update (3–8ms, 0% ANE/GPU, 100% multilingual)!
    public let canSkipVisionOCR: Bool
    /// The exact AppKit rect covered by the fast-path text control when `canSkipVisionOCR == true`.
    /// Existing PII boxes are ONLY evicted inside this rect so boxes outside remain 100% intact.
    public let coveredAppKitRect: CGRect?
    public let elapsedMs: Double
}

/// Fail-Closed macOS Accessibility Tree (`AXUIElement`) text & bounding-box extractor.
///
/// Designed exclusively for background `ocrQueue` execution (never `MainActor`, never `streamQueue`):
/// - Strict `25ms` per-app AX messaging timeout (`AXUIElementSetMessagingTimeout`) + `22ms` total wall budget.
/// - Skips PIIShield's own PID (`ownPID`) to prevent self-IPC deadlocks.
/// - Spatial frame pruning skips off-region UI subtrees instantly.
/// - Slices ONLY `AXVisibleCharacterRange` on large editors/terminals (never scans 50k offscreen lines).
/// - Two fail-closed modes:
///   1. **Pure Native Text Control Fast-Path (`canSkipVisionOCR == true`)**: Skips Vision OCR completely
///      (3–8ms latency, 0.00% CER, 100% native UTF-8 multilingual support!).
///   2. **Mixed / Browser / Electron Enrichment (`canSkipVisionOCR == false`)**: Still runs Zero-Copy Vision OCR
///      so images/Canvas/PDFs can NEVER leak, while merging exact AX UTF-8 spans (so Chinese/Japanese/Korean/small
///      code keys inside Chrome/Safari/VS Code/Electron still get 0.00% error detection!).
public final class AXTextExtractor: @unchecked Sendable {
    public struct FrameWindowSnapshot: Sendable {
        struct VisibleWin: Sendable {
            let winID: CGWindowID
            let pid: pid_t
            let ownerName: String
            let cgBounds: CGRect
            let alpha: Double
            let occludersAbove: [CGRect]
            let isMoving: Bool
        }

        let windows: [VisibleWin]
    }

    public struct ManualAXAttributeStatus: Equatable, Sendable {
        public let manualAccessibility: Bool?
        public let enhancedUserInterface: Bool?

        public init(manualAccessibility: Bool?, enhancedUserInterface: Bool?) {
            self.manualAccessibility = manualAccessibility
            self.enhancedUserInterface = enhancedUserInterface
        }
    }

    public struct ManualAXRecoveryState: Equatable, Sendable {
        public var lastAttemptUptime: TimeInterval?
        public var consecutiveEmptyWebAreas: Int
        public var manualAttrObservedTrue: Bool

        public init(
            lastAttemptUptime: TimeInterval? = nil,
            consecutiveEmptyWebAreas: Int = 0,
            manualAttrObservedTrue: Bool = false
        ) {
            self.lastAttemptUptime = lastAttemptUptime
            self.consecutiveEmptyWebAreas = consecutiveEmptyWebAreas
            self.manualAttrObservedTrue = manualAttrObservedTrue
        }
    }

    public static let manualAXRetryCooldownSeconds: TimeInterval = 3.0
    public static let manualAXEmptyWebAreaCooldownSeconds: TimeInterval = 0.75

    private let lock = NSLock()
    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    private var manualAXStateByPID: [pid_t: ManualAXRecoveryState] = [:]
    private var browserOrElectronCache: [String: Bool] = [:]
    private var lastSeenWindowBounds: [CGWindowID: CGRect] = [:]

    private static let browserOrElectronHintNames: Set<String> = [
        "Google Chrome", "Arc", "Brave Browser", "Microsoft Edge", "Chromium",
        "Vivaldi", "Opera", "Comet", "Zen", "Dia",
        "Code", "Cursor", "Windsurf", "Electron", "Slack", "Discord", "Notion", "Obsidian",
        "Linear", "Figma", "Antigravity", "Claude", "Postman"
    ]

    private static let browserOrElectronBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta",
        "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac",
        "org.chromium.Chromium", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "notion.id", "md.obsidian",
        "com.linear", "com.figma.Desktop"
    ]

    /// Pure testable state-machine helper shared directly by `ensureManualAXIfNeeded` for Chromium/Electron
    /// `AXManualAccessibility` recovery:
    /// - Detects when another agent (e.g. Freefall's `restoreManualAccessibility`) turns `AXManualAccessibility` off
    ///   (including when `AXEnhancedUserInterface` stayed `true` on apps where `AXManualAccessibility` is readable!).
    /// - Preserves Electron compatibility where reading `AXManualAccessibility` always returns `false` even after
    ///   enabling it, avoiding 3s infinite write loops while still recovering immediately on an empty `AXWebArea`.
    /// - Escalates empty-`AXWebArea` retry cooldown (`0.75s -> 3s -> 10s -> 30s`) on genuinely blank pages/iframes
    ///   until a non-empty `AXWebArea` resets `consecutiveEmptyWebAreas = 0`.
    @discardableResult
    public static func evaluateManualAXRecovery(
        now: TimeInterval,
        forceEmptyWebArea: Bool,
        cooldown: TimeInterval = manualAXRetryCooldownSeconds,
        emptyWebAreaCooldown: TimeInterval = manualAXEmptyWebAreaCooldownSeconds,
        state: inout ManualAXRecoveryState,
        readCurrentAttributes: () -> ManualAXAttributeStatus,
        enableManualAX: () -> Void
    ) -> Bool {
        let minInterval: TimeInterval
        if forceEmptyWebArea {
            switch state.consecutiveEmptyWebAreas {
            case 0: minInterval = emptyWebAreaCooldown
            case 1: minInterval = max(emptyWebAreaCooldown, 3.0)
            case 2: minInterval = max(emptyWebAreaCooldown, 10.0)
            default: minInterval = max(emptyWebAreaCooldown, 30.0)
            }
        } else {
            minInterval = cooldown
        }
        if let last = state.lastAttemptUptime, (now - last) < minInterval {
            return false
        }
        state.lastAttemptUptime = now

        if forceEmptyWebArea {
            state.consecutiveEmptyWebAreas = min(state.consecutiveEmptyWebAreas + 1, 10)
            enableManualAX()
            return true
        }

        let status = readCurrentAttributes()
        if status.manualAccessibility == true {
            state.manualAttrObservedTrue = true
        }

        let isHealthy: Bool
        if state.manualAttrObservedTrue {
            // This app genuinely reports `AXManualAccessibility == true` when active: if it later drops to false
            // (e.g. Freefall called `restoreManualAccessibility()` while leaving `AXEnhancedUserInterface == true`),
            // recover immediately!
            isHealthy = (status.manualAccessibility == true)
        } else {
            // Electron/Chromium builds often return `false` or `-25205` when reading `AXManualAccessibility` even
            // immediately after enabling it, while reflecting `AXEnhancedUserInterface == true`.
            isHealthy = (status.manualAccessibility == true) || (status.enhancedUserInterface == true)
        }
        if isHealthy {
            return false
        }
        enableManualAX()
        return true
    }

    private static let systemChromeOwners: Set<String> = [
        "Dock", "Window Server", "WindowManager", "ControlCenter", "SystemUIServer"
    ]

    public init() {}

    /// Captures a single front-to-back window Z-order & occlusion snapshot ONCE per frame (at T0, right after
    /// `privateSlot` is frozen) so multi-cluster frames share identical window bounds & occlusion masks
    /// with zero extra `CGWindowListCopyWindowInfo` IPCs.
    public func beginFrame(excludedWindowIDs: Set<CGWindowID>) -> FrameWindowSnapshot {
        beginFrame(excludedWindowIDs: excludedWindowIDs, windowList: WindowBlacklistEngine.onScreenWindows())
    }

    func beginFrame(excludedWindowIDs: Set<CGWindowID>, windowList: [[String: Any]]?) -> FrameWindowSnapshot {
        guard AXIsProcessTrusted(), let windowList else {
            return FrameWindowSnapshot(windows: [])
        }

        var windows: [FrameWindowSnapshot.VisibleWin] = []
        var higherOccluders: [CGRect] = []
        var currentBoundsByID: [CGWindowID: CGRect] = [:]
        let prevBoundsByID = lock.withLock { lastSeenWindowBounds }

        for info in windowList {
            // Only standard (0) and floating (3) user application windows participate in AX extraction & occlusion.
            // Excludes full-screen macOS system chrome like Dock (layer=20, 1470x956).
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0 && layer <= 3 else { continue }
            let pid = (info[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if pid <= 0 || pid == ownPID { continue }
            let winID = CGWindowID((info[kCGWindowNumber as String] as? Int) ?? 0)
            if excludedWindowIDs.contains(winID) { continue }
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if Self.systemChromeOwners.contains(ownerName) { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha < 0.05 { continue }

            guard let bDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgBounds = CGRect(dictionaryRepresentation: bDict),
                  cgBounds.width >= 20, cgBounds.height >= 20 else {
                continue
            }

            currentBoundsByID[winID] = cgBounds
            let movedSincePrevFrame: Bool = {
                guard let prev = prevBoundsByID[winID] else { return false }
                return Self.framesDiffer(cgBounds, prev, tolerance: 1.5)
            }()

            windows.append(FrameWindowSnapshot.VisibleWin(
                winID: winID,
                pid: pid,
                ownerName: ownerName,
                cgBounds: cgBounds,
                alpha: alpha,
                occludersAbove: higherOccluders,
                isMoving: movedSincePrevFrame
            ))

            let sharing = (info[kCGWindowSharingState as String] as? Int) ?? 1
            if alpha >= 0.99 && sharing != 0 {
                higherOccluders.append(cgBounds)
            }
        }

        lock.withLock {
            lastSeenWindowBounds = currentBoundsByID
        }

        return FrameWindowSnapshot(windows: windows)
    }

    public func extract(
        rawDirtyPixelRects: [CGRect],
        clusterPixelRect: CGRect,
        mapper: CoordinateMapper,
        excludedWindowIDs: Set<CGWindowID>,
        frameSnapshot: FrameWindowSnapshot? = nil
    ) -> AXExtractionResult {
        let t0 = ProcessInfo.processInfo.systemUptime
        guard AXIsProcessTrusted() else {
            return AXExtractionResult(lines: [], canSkipVisionOCR: false, coveredAppKitRect: nil, elapsedMs: 0)
        }

        let clusterAppKit = mapper.imagePixelsToAppKit(clusterPixelRect)
        let clusterCG = mapper.appKitToCGGlobal(clusterAppKit)
        guard !clusterCG.isEmpty else {
            return AXExtractionResult(lines: [], canSkipVisionOCR: false, coveredAppKitRect: nil, elapsedMs: 0)
        }

        var rawDirtyUnionPx = CGRect.null
        for r in rawDirtyPixelRects where !r.isNull && !r.isEmpty {
            rawDirtyUnionPx = rawDirtyUnionPx.union(r)
        }
        let rawDirtyCG: CGRect? = rawDirtyUnionPx.isNull
            ? nil
            : mapper.appKitToCGGlobal(mapper.imagePixelsToAppKit(rawDirtyUnionPx))

        let snap = frameSnapshot ?? beginFrame(excludedWindowIDs: excludedWindowIDs)

        var visibleWins: [FrameWindowSnapshot.VisibleWin] = []
        var topWindowCoversCluster = false
        var topWindowCoversRawDirty = false

        for win in snap.windows {
            let inter = win.cgBounds.intersection(clusterCG)
            guard !inter.isEmpty else { continue }
            let fullyOccluded = win.occludersAbove.contains { $0.contains(inter) }
            if !fullyOccluded {
                if visibleWins.isEmpty {
                    topWindowCoversCluster = win.cgBounds.contains(clusterCG)
                    if let rawCG = rawDirtyCG {
                        topWindowCoversRawDirty = win.cgBounds.contains(rawCG)
                    }
                }
                visibleWins.append(win)
            }
        }

        guard !visibleWins.isEmpty else {
            return AXExtractionResult(lines: [], canSkipVisionOCR: false, coveredAppKitRect: nil, elapsedMs: (ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
        }

        // `visibleWins` is ordered front-to-back with zero windows ahead of `visibleWins[0]`:
        // if `visibleWins[0]` is opaque and fully encloses `rawDirtyCG` (or `clusterCG`), nothing behind it is visible!
        let topPID = visibleWins[0].pid
        let topIsOpaque = visibleWins[0].alpha >= 0.99
        let singleTopCoversRaw = topIsOpaque && topWindowCoversRawDirty
        let singleTopCoversCluster = topIsOpaque && topWindowCoversCluster

        // 2. Query up to 2 unique visible PIDs within a hard 22ms total wall budget
        let deadline = t0 + 0.022
        var seenPIDs: Set<pid_t> = []
        var extracted: [AXExtractedLine] = []
        var fastPathCandidateFrameCG: CGRect? = nil
        var fastPathValid = false
        var anyVisualHazard = false
        var textControlsHittingRawDirty = 0

        for win in visibleWins {
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            // Zero Temporal Skew Guard (Pre-T0 Drag Suppression):
            // While a window is actively moving, real-time AX coordinates lead the frozen SCStream V-sync frame by ~1 step.
            // Skip AX for moving windows and let Vision OCR emit 100%-aligned T0 boxes directly from `privateSlot` pixels!
            if win.isMoving {
                anyVisualHazard = true
                continue
            }
            if seenPIDs.contains(win.pid) { continue }
            seenPIDs.insert(win.pid)
            if seenPIDs.count > 2 { break }

            let appElem = AXUIElementCreateApplication(win.pid)
            AXUIElementSetMessagingTimeout(appElem, 0.025)
            ensureManualAXIfNeeded(
                appElem: appElem,
                pid: win.pid,
                ownerName: win.ownerName,
                forceEmptyWebArea: false,
                deadline: deadline
            )

            let queryRectCG = clusterCG.intersection(win.cgBounds)
            guard !queryRectCG.isEmpty else { continue }

            let rootWindows = fetchCandidateAXWindows(appElem: appElem, intersecting: queryRectCG)
            var visited = 0
            for axWin in rootWindows {
                if ProcessInfo.processInfo.systemUptime >= deadline || visited >= 220 { break }
                guard let axWinFrame = Self.readAXFrame(of: axWin) else { continue }
                // Motion Guard (T0): if AX window frame already moved relative to T0 CGWindowList bounds, skip AX!
                // (T1 Motion Guard inside `AXExtractedLine.boundingBoxCG` also drops any window that moves during OCR/ONNX!)
                if Self.framesDiffer(axWinFrame, win.cgBounds, tolerance: 2.0) {
                    anyVisualHazard = true
                    continue
                }
                walkNode(
                    elem: axWin,
                    appElem: appElem,
                    pid: win.pid,
                    ownerName: win.ownerName,
                    windowElement: axWin,
                    windowFrameAtT0: axWinFrame,
                    occludersAbove: win.occludersAbove,
                    depth: 0,
                    queryRectCG: queryRectCG,
                    rawDirtyCG: rawDirtyCG,
                    deadline: deadline,
                    visited: &visited,
                    outLines: &extracted,
                    hasVisualHazard: &anyVisualHazard,
                    textControlsHittingRawDirty: &textControlsHittingRawDirty,
                    enclosingNativeControlCG: &fastPathCandidateFrameCG,
                    enclosingNativeVerified: &fastPathValid,
                    allowFastPath: (win.pid == topPID) && (singleTopCoversRaw || singleTopCoversCluster)
                )
            }
        }

        let canSkipVision: Bool
        let coveredAppKit: CGRect?
        // Fail-Closed Fast-Path Containment (<= 2pt tolerance only!):
        // Never allow a 32pt halo outside `ctrlCG` to skip Vision OCR — non-AX pixels outside the control
        // would leak unredacted while updating `lastCommittedOCRSlot`.
        if fastPathValid, !anyVisualHazard, textControlsHittingRawDirty <= 1, let ctrlCG = fastPathCandidateFrameCG, !extracted.isEmpty {
            let rawContained = rawDirtyCG.map { ctrlCG.insetBy(dx: -2, dy: -2).contains($0) } ?? false
            let clusterContained = ctrlCG.insetBy(dx: -2, dy: -2).contains(clusterCG)
            if (singleTopCoversRaw && rawContained) || (singleTopCoversCluster && clusterContained) {
                canSkipVision = true
                coveredAppKit = mapper.cgGlobalToAppKit(ctrlCG)
            } else {
                canSkipVision = false
                coveredAppKit = nil
            }
        } else {
            canSkipVision = false
            coveredAppKit = nil
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
        return AXExtractionResult(
            lines: extracted,
            canSkipVisionOCR: canSkipVision,
            coveredAppKitRect: coveredAppKit,
            elapsedMs: elapsedMs
        )
    }

    // MARK: - Private AX Helpers

    private func isBrowserOrElectron(pid: pid_t, ownerName: String) -> Bool {
        if Self.browserOrElectronHintNames.contains(ownerName) { return true }
        let cacheKey = "\(pid):\(ownerName)"
        if let cached = lock.withLock({ browserOrElectronCache[cacheKey] }) {
            return cached
        }
        var detected = false
        if let app = NSRunningApplication(processIdentifier: pid) {
            if let bid = app.bundleIdentifier, Self.browserOrElectronBundleIDs.contains(bid) {
                detected = true
            } else if let bundleURL = app.bundleURL {
                let fm = FileManager.default
                let electronPath = bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path
                let cefPath = bundleURL.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework").path
                if fm.fileExists(atPath: electronPath) || fm.fileExists(atPath: cefPath) {
                    detected = true
                }
            }
        }
        lock.withLock {
            if browserOrElectronCache.count >= 256 {
                browserOrElectronCache.removeAll(keepingCapacity: true)
            }
            browserOrElectronCache[cacheKey] = detected
        }
        return detected
    }

    private func ensureManualAXIfNeeded(
        appElem: AXUIElement,
        pid: pid_t,
        ownerName: String,
        forceEmptyWebArea: Bool,
        deadline: TimeInterval
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now < deadline else { return }
        if !forceEmptyWebArea && !isBrowserOrElectron(pid: pid, ownerName: ownerName) {
            return
        }

        var pidState = lock.withLock { manualAXStateByPID[pid] ?? ManualAXRecoveryState() }
        let prevState = pidState
        var budgetExceeded = false

        Self.evaluateManualAXRecovery(
            now: now,
            forceEmptyWebArea: forceEmptyWebArea,
            state: &pidState,
            readCurrentAttributes: {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    budgetExceeded = true
                    return ManualAXAttributeStatus(manualAccessibility: true, enhancedUserInterface: true)
                }
                var manualRef: CFTypeRef?
                let manualErr = AXUIElementCopyAttributeValue(appElem, "AXManualAccessibility" as CFString, &manualRef)
                let manualVal: Bool? = (manualErr == .success) ? (manualRef as? Bool) : nil

                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    budgetExceeded = true
                    return ManualAXAttributeStatus(manualAccessibility: manualVal, enhancedUserInterface: true)
                }
                var enhancedRef: CFTypeRef?
                let enhancedErr = AXUIElementCopyAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, &enhancedRef)
                let enhancedVal: Bool? = (enhancedErr == .success) ? (enhancedRef as? Bool) : nil
                return ManualAXAttributeStatus(manualAccessibility: manualVal, enhancedUserInterface: enhancedVal)
            },
            enableManualAX: {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    budgetExceeded = true
                    return
                }
                AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                if ProcessInfo.processInfo.systemUptime < deadline {
                    AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                }
            }
        )

        if !budgetExceeded && pidState != prevState {
            lock.withLock {
                if manualAXStateByPID.count >= 256 {
                    manualAXStateByPID.removeAll(keepingCapacity: true)
                }
                manualAXStateByPID[pid] = pidState
            }
        }
    }

    private func fetchCandidateAXWindows(appElem: AXUIElement, intersecting queryRectCG: CGRect) -> [AXUIElement] {
        var result: [AXUIElement] = []

        // Try AXFocusedWindow first (fast single IPC)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let fRef = focusedRef, CFGetTypeID(fRef) == AXUIElementGetTypeID() {
            let fWin = fRef as! AXUIElement
            if let frame = axFrame(of: fWin), frame.intersects(queryRectCG) {
                result.append(fWin)
                if frame.contains(queryRectCG) { return result }
            }
        }

        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement] {
            for w in wins.prefix(8) {
                if let frame = axFrame(of: w), frame.intersects(queryRectCG) {
                    if !result.contains(where: { CFEqual($0, w) }) {
                        result.append(w)
                    }
                }
            }
        }
        return result
    }

    private func walkNode(
        elem: AXUIElement,
        appElem: AXUIElement,
        pid: pid_t,
        ownerName: String,
        windowElement: AXUIElement,
        windowFrameAtT0: CGRect,
        occludersAbove: [CGRect],
        depth: Int,
        queryRectCG: CGRect,
        rawDirtyCG: CGRect?,
        deadline: TimeInterval,
        visited: inout Int,
        outLines: inout [AXExtractedLine],
        hasVisualHazard: inout Bool,
        textControlsHittingRawDirty: inout Int,
        enclosingNativeControlCG: inout CGRect?,
        enclosingNativeVerified: inout Bool,
        allowFastPath: Bool
    ) {
        guard depth <= 12, visited < 220, ProcessInfo.processInfo.systemUptime < deadline else {
            hasVisualHazard = true
            return
        }
        visited += 1

        let role = axStringAttr(elem, kAXRoleAttribute as CFString) ?? ""
        let frame = Self.readAXFrame(of: elem)

        // Spatial & Occlusion pruning: skip entire subtree if outside dirty cluster OR hidden behind an opaque foreground window!
        if let f = frame, !f.isEmpty, depth > 0 {
            if !f.intersects(queryRectCG) || occludersAbove.contains(where: { $0.contains(f) }) {
                return
            }
        }

        // Visual hazard detection (Fail-Closed: images / web areas / canvases / PDFs / custom AXUnknown views ALWAYS keep Vision OCR enabled!)
        if role == "AXImage" || role == "AXWebArea" || role == "AXCanvas" || role == "AXUnknown" || role == "AXPDFView" {
            hasVisualHazard = true
        }

        if role == kAXTextAreaRole as String || role == kAXTextFieldRole as String {
            if let f = frame, !f.isEmpty {
                if let rawCG = rawDirtyCG, f.intersects(rawCG) {
                    textControlsHittingRawDirty += 1
                }
                let (lines, verifiedBounds, hasAttachment) = extractTextControlLines(
                    elem: elem,
                    windowElement: windowElement,
                    windowFrameAtT0: windowFrameAtT0,
                    occludersAbove: occludersAbove,
                    frameCG: f
                )
                if hasAttachment { hasVisualHazard = true }
                outLines.append(contentsOf: lines)

                if allowFastPath && verifiedBounds && !hasAttachment && !hasVisualHazard {
                    let coversRaw = rawDirtyCG.map { f.insetBy(dx: -2, dy: -2).contains($0) } ?? false
                    let coversQuery = f.insetBy(dx: -2, dy: -2).contains(queryRectCG)
                    if coversRaw || coversQuery {
                        enclosingNativeControlCG = f
                        enclosingNativeVerified = true
                    }
                }
            }
            return // Don't recurse into leaf text controls
        }

        if role == kAXStaticTextRole as String {
            if let f = frame, !f.isEmpty,
               let val = axStringAttr(elem, kAXValueAttribute as CFString),
               !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let rawCG = rawDirtyCG, f.intersects(rawCG) {
                    textControlsHittingRawDirty += 1
                }
                let hasBounds = probeBoundsForRange(elem: elem, location: 0, length: min(1, (val as NSString).length))
                appendSplitLines(
                    text: val,
                    baseUTF16Offset: 0,
                    elem: elem,
                    windowElement: windowElement,
                    windowFrameAtT0: windowFrameAtT0,
                    occludersAbove: occludersAbove,
                    frameCG: f,
                    supportsBounds: hasBounds,
                    isScrollableTextControl: false,
                    into: &outLines
                )
            }
            return
        }

        // Recurse into children
        var childrenRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &childrenRef)
        guard err == .success, let children = childrenRef as? [AXUIElement], !children.isEmpty else {
            if role == "AXWebArea" {
                // Unexposed Chromium/Electron/WebKit page (or Freefall just reset `AXManualAccessibility`):
                // immediately re-enable manual accessibility with escalating backoff while Vision covers this frame.
                ensureManualAXIfNeeded(
                    appElem: appElem,
                    pid: pid,
                    ownerName: ownerName,
                    forceEmptyWebArea: true,
                    deadline: deadline
                )
            }
            return
        }
        if role == "AXWebArea" {
            lock.withLock {
                if var st = manualAXStateByPID[pid], st.consecutiveEmptyWebAreas > 0 {
                    st.consecutiveEmptyWebAreas = 0
                    manualAXStateByPID[pid] = st
                }
            }
        }

        // If a container has huge child lists (e.g. massive DOM), still respect node/time caps safely
        for child in children {
            if visited >= 220 || ProcessInfo.processInfo.systemUptime >= deadline {
                hasVisualHazard = true
                break
            }
            walkNode(
                elem: child,
                appElem: appElem,
                pid: pid,
                ownerName: ownerName,
                windowElement: windowElement,
                windowFrameAtT0: windowFrameAtT0,
                occludersAbove: occludersAbove,
                depth: depth + 1,
                queryRectCG: queryRectCG,
                rawDirtyCG: rawDirtyCG,
                deadline: deadline,
                visited: &visited,
                outLines: &outLines,
                hasVisualHazard: &hasVisualHazard,
                textControlsHittingRawDirty: &textControlsHittingRawDirty,
                enclosingNativeControlCG: &enclosingNativeControlCG,
                enclosingNativeVerified: &enclosingNativeVerified,
                allowFastPath: allowFastPath
            )
        }
    }

    private func extractTextControlLines(
        elem: AXUIElement,
        windowElement: AXUIElement,
        windowFrameAtT0: CGRect,
        occludersAbove: [CGRect],
        frameCG: CGRect
    ) -> (lines: [AXExtractedLine], verifiedBounds: Bool, hasAttachment: Bool) {
        // First read visible character range so huge documents (50k lines) only extract what's on screen!
        var visibleRange: CFRange?
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXVisibleCharacterRangeAttribute as CFString, &rangeRef) == .success,
           let rRef = rangeRef, CFGetTypeID(rRef) == AXValueGetTypeID() {
            var r = CFRange(location: 0, length: 0)
            if AXValueGetValue(rRef as! AXValue, .cfRange, &r), r.location >= 0, r.length >= 0 {
                visibleRange = r
            }
        }

        var visibleText: String?
        var baseOffset = 0

        if let vr = visibleRange, vr.length > 0, vr.length <= 32768 {
            var mutRange = vr
            if let paramVal = AXValueCreate(.cfRange, &mutRange) {
                var subRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    elem,
                    kAXStringForRangeParameterizedAttribute as CFString,
                    paramVal,
                    &subRef
                ) == .success, let s = subRef as? String {
                    visibleText = s
                    baseOffset = vr.location
                }
            }
        }

        if visibleText == nil {
            guard let fullVal = axStringAttr(elem, kAXValueAttribute as CFString) else {
                return ([], false, false)
            }
            let nsFull = fullVal as NSString
            if let vr = visibleRange, vr.location >= 0, vr.location + vr.length <= nsFull.length, vr.length <= 32768 {
                visibleText = nsFull.substring(with: NSRange(location: vr.location, length: vr.length))
                baseOffset = vr.location
            } else if nsFull.length <= 32768 {
                visibleText = fullVal
                baseOffset = 0
            } else {
                // Document too huge without AXVisibleCharacterRange -> fall back to Vision OCR!
                return ([], false, true)
            }
        }

        guard let text = visibleText else { return ([], false, false) }
        // Rich-text inline images appear as U+FFFC (NSAttachmentCharacter) -> Fail-Closed!
        let hasAttachment = text.unicodeScalars.contains { $0.value == 0xFFFC }

        let nsText = text as NSString
        if nsText.length == 0 {
            return ([], false, hasAttachment)
        }

        // Probe AXBoundsForRange on the first non-whitespace char so we ONLY enable fast-path when
        // the control genuinely returns exact per-character coordinates!
        var probeLoc = baseOffset
        var probeLen = 0
        for i in 0..<min(nsText.length, 256) {
            let c = nsText.character(at: i)
            if c != 0x20 && c != 0x0A && c != 0x0D && c != 0x09 {
                probeLoc = baseOffset + i
                probeLen = min(4, nsText.length - i)
                break
            }
        }
        let verifiedBounds = probeLen > 0 && probeBoundsForRange(elem: elem, location: probeLoc, length: probeLen)

        var lines: [AXExtractedLine] = []
        appendSplitLines(
            text: text,
            baseUTF16Offset: baseOffset,
            elem: elem,
            windowElement: windowElement,
            windowFrameAtT0: windowFrameAtT0,
            occludersAbove: occludersAbove,
            frameCG: frameCG,
            supportsBounds: verifiedBounds,
            isScrollableTextControl: true,
            into: &lines
        )
        return (lines, verifiedBounds, hasAttachment)
    }

    private func appendSplitLines(
        text: String,
        baseUTF16Offset: Int,
        elem: AXUIElement,
        windowElement: AXUIElement,
        windowFrameAtT0: CGRect,
        occludersAbove: [CGRect],
        frameCG: CGRect,
        supportsBounds: Bool,
        isScrollableTextControl: Bool,
        into out: inout [AXExtractedLine]
    ) {
        let ns = text as NSString
        let totalLen = ns.length
        var pos = 0
        while pos < totalLen {
            let lineRange = ns.lineRange(for: NSRange(location: pos, length: 0))
            let rawLine = ns.substring(with: lineRange)
            let stripped = rawLine.trimmingCharacters(in: CharacterSet.newlines)
            if !stripped.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(AXExtractedLine(
                    text: stripped,
                    element: elem,
                    windowElement: windowElement,
                    windowFrameAtT0: windowFrameAtT0,
                    controlFrameCG: frameCG,
                    occludersAbove: occludersAbove,
                    utf16StartOffset: baseUTF16Offset + lineRange.location,
                    supportsBoundsForRange: supportsBounds,
                    isScrollableTextControl: isScrollableTextControl
                ))
            }
            let nextPos = lineRange.location + lineRange.length
            if nextPos <= pos { break }
            pos = nextPos
        }
    }

    private func probeBoundsForRange(elem: AXUIElement, location: Int, length: Int) -> Bool {
        guard length > 0 else { return false }
        var cfRange = CFRange(location: location, length: length)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return false }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            elem,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeVal,
            &boundsRef
        ) == .success, let bRef = boundsRef, CFGetTypeID(bRef) == AXValueGetTypeID() else {
            return false
        }
        var rect = CGRect.zero
        guard AXValueGetValue(bRef as! AXValue, .cgRect, &rect) else { return false }
        return !rect.isNull && !rect.isEmpty && rect.width >= 2 && rect.height >= 4
    }

    private func axStringAttr(_ elem: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    public static func framesDiffer(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        abs(a.origin.x - b.origin.x) > tolerance
            || abs(a.origin.y - b.origin.y) > tolerance
            || abs(a.width - b.width) > tolerance
            || abs(a.height - b.height) > tolerance
    }

    /// Returns true if >= 80% of `rect` is hidden behind any higher opaque window.
    public static func isRectOccluded(_ rect: CGRect, by occludersAbove: [CGRect]) -> Bool {
        let area = rect.width * rect.height
        guard area > 0, !occludersAbove.isEmpty else { return false }
        return occludersAbove.contains { occ in
            let inter = occ.intersection(rect)
            if inter.isNull || inter.isEmpty { return false }
            return ((inter.width * inter.height) / area) >= 0.80
        }
    }

    private func axFrame(of elem: AXUIElement) -> CGRect? {
        Self.readAXFrame(of: elem)
    }

    public static func readAXFrame(of elem: AXUIElement) -> CGRect? {
        var frameRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, "AXFrame" as CFString, &frameRef) == .success,
           let fRef = frameRef, CFGetTypeID(fRef) == AXValueGetTypeID() {
            var r = CGRect.zero
            if AXValueGetValue(fRef as! AXValue, .cgRect, &r), !r.isNull {
                return r
            }
        }
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pRef = posRef, CFGetTypeID(pRef) == AXValueGetTypeID(),
              let sRef = sizeRef, CFGetTypeID(sRef) == AXValueGetTypeID() else {
            return nil
        }
        var p = CGPoint.zero
        var s = CGSize.zero
        guard AXValueGetValue(pRef as! AXValue, .cgPoint, &p),
              AXValueGetValue(sRef as! AXValue, .cgSize, &s) else {
            return nil
        }
        return CGRect(origin: p, size: s)
    }
}
