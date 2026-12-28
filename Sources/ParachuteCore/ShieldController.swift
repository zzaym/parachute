import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit

public struct ShieldRuntimeStats: Sendable {
    public var isRunning: Bool = false
    public var layer1Enabled: Bool = true
    public var layer2Enabled: Bool = ZeroLeakFullScreenEngine.originalViewEnabledByDefault
    public var firewallEnabled: Bool = false
    public var blacklistEnabled: Bool = false
    public var semanticModelEnabled: Bool = true
    public var semanticModelState: SemanticModelState = .disabled
    public var notificationsMutedWhileSharing: Bool = SystemNotificationState.areBannersMutedWhileSharing()
    public var connectedDisplayCount: Int = 1
    public var protectedDisplayCount: Int = 0
    public var failedDisplayCount: Int = 0
    public var originalViewDisplayCount: Int = 0
    public var activePIIBoxes: Int = 0
    public var activeBlacklistBoxes: Int = 0
    public var uniqueTokensCount: Int = 0
    public var blockedActionsCount: Int = 0
    public var humanFPS: Double = 0
    public var lastOCRMs: Double = 0
    public var lastDirtyAreaPct: Double = 0
    public var axFastPathHits: Int = 0

    package init() {}

    package enum CoverageStatus: Equatable {
        case standby, preparing, ready, partial, unavailable
    }

    package func coverageStatus(requested: Bool, startFailed: Bool = false) -> CoverageStatus {
        if protectedDisplayCount > 0 {
            return protectedDisplayCount < connectedDisplayCount || failedDisplayCount > 0 ? .partial : .ready
        }
        if startFailed || failedDisplayCount > 0 { return .unavailable }
        return requested ? .preparing : .standby
    }
}

public enum SystemNotificationState {
    /// Parses macOS `com.apple.ncprefs` -> `dnd_prefs` binary plist payload.
    /// When `dndMirrored` is true (default), `donotdisturbd` mutes notification banners whenever any `SCStream`
    /// triggers WindowServer `SharingDisplay` (`isScreenShared=1`).
    public static func parseBannersMutedWhileSharing(fromDndPrefsData data: Data?) -> Bool {
        guard let data,
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let val = dict["dndMirrored"] as? NSNumber else {
            return true
        }
        return val.boolValue
    }

    public static func areBannersMutedWhileSharing(
        defaults: UserDefaults? = UserDefaults(suiteName: "com.apple.ncprefs")
    ) -> Bool {
        let data = defaults?.data(forKey: "dnd_prefs")
        return parseBannersMutedWhileSharing(fromDndPrefsData: data)
    }
}

/// Coordinates the Zero-Leak double-buffer engine, HID Action Firewall, watchdog, and display lifecycle.
@MainActor
public final class ShieldController {
    private static let logger = Logger(subsystem: "io.github.zzaym.parachute", category: "DisplayLifecycle")

    public let detector = PIIDetector()
    public let blacklistEngine = WindowBlacklistEngine()
    public let semanticEngine = SemanticPIIEngine()
    public let actionFirewall: ActionFirewall
    public let auditLogger = AuditLogger()
    public let watchdog = FreezeWatchdog(timeoutSeconds: 3.0)

    public private(set) var stats = ShieldRuntimeStats()
    public private(set) var customRules: CustomRulesConfig = .default
    public private(set) var customRulesIssue: String?
    public var onStatsChanged: ((ShieldRuntimeStats) -> Void)?

    private struct DisplayPipeline {
        let geometry: ZeroLeakFullScreenEngine.DisplayGeometry
        let engine: ZeroLeakFullScreenEngine
        var captureActive = false
        var metrics: ZeroLeakMetrics?
    }

    private var pipelines: [CGDirectDisplayID: DisplayPipeline] = [:]
    private var failedDisplayIDs: Set<CGDirectDisplayID> = []
    private var missingDisplayIDCount = 0
    private var isRefreshingCaptureFilter = false
    private var pendingCaptureFilterRefresh = false

    public var captureDisplayIDs: Set<CGDirectDisplayID> {
        Set(pipelines.compactMap { $0.value.captureActive ? $0.key : nil })
    }

    public var protectedDisplayIDs: Set<CGDirectDisplayID> {
        guard stats.layer1Enabled else { return [] }
        return Set(pipelines.compactMap { $0.value.metrics != nil ? $0.key : nil })
    }

    public var overlayWindowIDs: Set<CGWindowID> {
        pipelines.values.reduce(into: []) { $0.formUnion($1.engine.overlayWindowIDs) }
    }

    public var supportsOriginalView: Bool {
        pipelines.values.contains { $0.captureActive && $0.engine.hasOriginalViewRenderer }
    }

    private var isTransitioning: Bool = false
    private var hostSessionActive: Bool = false
    private var activeScreenShieldTarget: Bool?
    private var desiredScreenShieldEnabled: Bool?
    private var shouldAutoResumeOnUnlock: Bool = false
    private var pendingPauseForSleep = false
    private var captureRecoveryTask: Task<Void, Never>?
    private var captureRecoveryID: UUID?

    /// Current intended Screen Shield state (coalescing any pending transition).
    public var effectiveScreenShieldTarget: Bool {
        desiredScreenShieldEnabled ?? activeScreenShieldTarget ?? (hostSessionActive && stats.layer1Enabled)
    }
    private var appNapActivityToken: NSObjectProtocol?
    private var heartbeatTimer: Timer?
    private var rulesPollCounter: Int = 0
    private var lastRulesModDate: Date?
    private var lastPasteboardChangeCount: Int = -1
    private var workspaceObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    private var appLaunchObserver: NSObjectProtocol?
    private var appTerminateObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var screenUnlockObserver: NSObjectProtocol?
    private var screenParamsObserver: NSObjectProtocol?
    private var pendingScreenReconfigure = false
    private let loadCaptureInventory: @MainActor () async throws -> ZeroLeakFullScreenEngine.CaptureInventory
    private let sessionIsInactive: @MainActor () -> Bool

    public convenience init(firewallPolicy: ActionFirewallPolicy = .default) {
        self.init(firewallPolicy: firewallPolicy, loadCaptureInventory: ZeroLeakFullScreenEngine.CaptureInventory.load) {
            Self.systemSessionIsInactive
        }
    }

    package init(
        firewallPolicy: ActionFirewallPolicy = .default,
        loadCaptureInventory: @escaping @MainActor () async throws -> ZeroLeakFullScreenEngine.CaptureInventory,
        sessionIsInactive: @escaping @MainActor () -> Bool
    ) {
        self.loadCaptureInventory = loadCaptureInventory
        self.sessionIsInactive = sessionIsInactive
        self.actionFirewall = ActionFirewall(policy: firewallPolicy)
        self.stats.semanticModelEnabled = SemanticPIIEngine.isRuntimeAvailable
        switch CustomRulesConfig.loadSafely() {
        case .loaded(let cfg), .createdDefault(let cfg):
            applyCustomRules(cfg, recordAudit: false)
        case .parseError(let err), .fileError(let err):
            applyCustomRules(.default, recordAudit: false)
            reportCustomRulesIssue(err, fallback: "defaults in use")
        }
        wireCallbacks()
    }

    private func makeEngine(for id: CGDirectDisplayID) -> ZeroLeakFullScreenEngine {
        let engine = ZeroLeakFullScreenEngine(detector: detector, blacklistEngine: blacklistEngine, semanticEngine: semanticEngine)
        engine.onMetricsUpdate = { [weak self, weak engine] metrics, labels in
            MainActor.assumeIsolated {
                guard let self, let engine, self.pipelines[id]?.engine === engine else { return }
                self.pipelines[id]?.metrics = metrics
                self.refreshDisplayStats()
                self.stats.uniqueTokensCount = self.detector.vault.uniqueTokenCount()
                if !labels.isEmpty && metrics.ocrMs > 0 {
                    let signature = labels.sorted().joined(separator: ",")
                    self.auditLogger.recordRedactionThrottled(
                        signature: "zl:\(id):\(signature)",
                        summary: "Display \(id) redacted \(labels.count) item(s): \(labels.joined(separator: ", ")) [OCR \(String(format: "%.1f", metrics.ocrMs))ms]"
                    )
                }
                self.onStatsChanged?(self.stats)
            }
        }
        engine.onStreamError = { [weak self, weak engine] error in
            MainActor.assumeIsolated {
                guard let self, let engine, self.pipelines[id]?.engine === engine else { return }
                self.handleStreamError(error, displayID: id)
            }
        }
        return engine
    }

    package func handleStreamError(_ error: Error, displayID: CGDirectDisplayID) {
        pipelines.removeValue(forKey: displayID)
        failedDisplayIDs.insert(displayID)
        updateCaptureActivity()
        if sessionIsInactive() && effectiveScreenShieldTarget {
            pendingPauseForSleep = true
            Task { await drainPendingSleepPause() }
        } else {
            recordDisplayError(error, operation: "Capture stream stopped", displayID: displayID)
            scheduleCaptureRecoveryIfNeeded(error, displayID: displayID)
        }
        onStatsChanged?(stats)
    }

    nonisolated package static func isRecoverableCaptureInterruption(_ error: Error) -> Bool {
        let report = error as NSError
        return report.domain == SCStreamErrorDomain
            && report.code == SCStreamError.Code.failedApplicationConnectionInterrupted.rawValue
    }

    private func scheduleCaptureRecoveryIfNeeded(_ error: Error, displayID: CGDirectDisplayID) {
        guard Self.isRecoverableCaptureInterruption(error),
              hostSessionActive, effectiveScreenShieldTarget,
              captureRecoveryTask == nil else { return }

        let delays: [Duration] = [.milliseconds(250), .milliseconds(750), .seconds(2)]
        let recoveryID = UUID()
        captureRecoveryID = recoveryID
        captureRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.captureRecoveryID == recoveryID {
                    self.captureRecoveryTask = nil
                    self.captureRecoveryID = nil
                }
            }

            for (attempt, delay) in delays.enumerated() {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.hostSessionActive, self.effectiveScreenShieldTarget else { return }
                while self.isTransitioning {
                    do {
                        try await Task.sleep(for: .milliseconds(50))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, self.hostSessionActive, self.effectiveScreenShieldTarget else { return }
                }

                self.isTransitioning = true
                do {
                    try await self.reconcileDisplays(layer1On: self.stats.layer1Enabled)
                } catch {
                    self.recordDisplayError(error, operation: "Recover interrupted capture", displayID: displayID)
                }
                self.isTransitioning = false

                if let target = self.desiredScreenShieldEnabled {
                    await self.setScreenShieldEnabled(target)
                    if !target { return }
                } else {
                    await self.drainPendingSleepPause()
                    await self.drainPendingScreenReconfigureIfNeeded()
                }
                guard self.hostSessionActive, self.effectiveScreenShieldTarget else { return }

                if self.protectedDisplayIDs.count == self.stats.connectedDisplayCount
                    && self.stats.failedDisplayCount == 0 {
                    self.auditLogger.record(
                        kind: .system, summary: "Screen capture recovered after \(attempt + 1) retry attempt(s)."
                    )
                    self.onStatsChanged?(self.stats)
                    return
                }
            }

            self.auditLogger.record(
                kind: .system, summary: "Capture connection recovery exhausted for display \(displayID). Retry Screen Shield from the menu bar."
            )
            self.onStatsChanged?(self.stats)
        }
    }

    private func cancelCaptureRecovery() {
        captureRecoveryTask?.cancel()
        captureRecoveryTask = nil
        captureRecoveryID = nil
    }

    package func captureEngine(for displayID: CGDirectDisplayID) -> ZeroLeakFullScreenEngine? {
        pipelines[displayID]?.engine
    }

    private static var systemSessionIsInactive: Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0 ||
            ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Int == 1)
    }

    private func drainPendingSleepPause() async {
        guard pendingPauseForSleep, !isTransitioning else { return }
        pendingPauseForSleep = false
        guard effectiveScreenShieldTarget else { return }
        isTransitioning = true
        await stopInternal()
        isTransitioning = false
        if let target = desiredScreenShieldEnabled {
            await setScreenShieldEnabled(target)
            return
        }
        shouldAutoResumeOnUnlock = true
        installUnlockResumeObservers()
        auditLogger.record(kind: .system, summary: "Paused on screen lock/sleep — will auto-resume on unlock.")
        // The wake or unlock event may already have arrived during reconfiguration.
        await resumeAfterSleepIfReady()
    }

    private func recordDisplayError(_ error: Error, operation: String, displayID: CGDirectDisplayID? = nil) {
        let report = error as NSError
        let display = displayID.map { " for display \($0)" } ?? ""
        auditLogger.record(kind: .system, summary: "\(operation)\(display): \(report.localizedDescription)")
        let stack = Thread.callStackSymbols.joined(separator: "\n")
        Self.logger.error("\(operation, privacy: .public)\(display, privacy: .public): \(report.domain, privacy: .public) \(report.code, privacy: .public)\n\(stack, privacy: .public)")
    }

    private func refreshDisplayStats() {
        let metrics = pipelines.values.compactMap(\.metrics)
        stats.protectedDisplayCount = protectedDisplayIDs.count
        stats.failedDisplayCount = failedDisplayIDs.count + missingDisplayIDCount
        stats.originalViewDisplayCount = stats.layer2Enabled && stats.layer1Enabled
            ? pipelines.values.filter { $0.captureActive && $0.engine.hasOriginalViewRenderer }.count
            : 0
        stats.humanFPS = metrics.map(\.humanFPS).max() ?? 0
        stats.lastOCRMs = metrics.map(\.ocrMs).max() ?? 0
        stats.lastDirtyAreaPct = metrics.map(\.dirtyAreaPercent).max() ?? 0
        stats.activePIIBoxes = metrics.reduce(0) { $0 + $1.activePIIBoxes }
        stats.activeBlacklistBoxes = metrics.reduce(0) { $0 + $1.activeBlacklistBoxes }
        stats.axFastPathHits = metrics.reduce(0) { $0 + $1.axFastPathHits }
    }

    private func updateCaptureActivity() {
        let wasRunning = stats.isRunning
        stats.isRunning = pipelines.values.contains { $0.captureActive }
        if stats.isRunning && !wasRunning {
            beginAppNapPrevention()
            watchdog.beat()
            if stats.layer1Enabled { watchdog.arm() }
        } else if !stats.isRunning {
            watchdog.disarm()
            endAppNapPrevention()
        }
        actionFirewall.updateClickThroughWindowIDs(overlayWindowIDs)
        refreshDisplayStats()
    }

    private func wireCallbacks() {
        actionFirewall.onBlockedAction = { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Never log raw PII/secrets extracted from AXValue into AuditLogger!
                let safeLabel = self.detector.redactString(info.targetLabel)
                self.auditLogger.record(
                    kind: .actionBlocked,
                    summary: "BLOCKED \(info.sourceAppName)(pid=\(info.sourcePID)) -> \(info.targetAppName) \"\(safeLabel)\" [\(info.matchedRule)]"
                )
                self.stats.blockedActionsCount = self.auditLogger.blockedActionCount
                self.onStatsChanged?(self.stats)
            }
        }

        actionFirewall.onAllowedOnce = { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let safeLabel = self.detector.redactString(info.targetLabel)
                self.auditLogger.record(
                    kind: .actionAllowedOnce,
                    summary: "ALLOWED ONCE -> \(info.targetAppName) \"\(safeLabel)\""
                )
            }
        }

        semanticEngine.onStateChanged = { [weak self] newState, detail in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stats.semanticModelState = newState
                if let detail {
                    self.auditLogger.record(kind: .system, summary: detail)
                }
                if newState == .ready && self.stats.isRunning && self.stats.layer1Enabled {
                    self.requestFullSweep(immediate: true)
                }
                self.onStatsChanged?(self.stats)
            }
        }
    }

    public func reloadCustomRules() {
        self.lastRulesModDate = (try? FileManager.default.attributesOfItem(atPath: CustomRulesConfig.configURL.path)[.modificationDate]) as? Date
        switch CustomRulesConfig.loadSafely() {
        case .loaded(let loaded), .createdDefault(let loaded):
            applyCustomRules(loaded, recordAudit: true)
            if stats.isRunning && stats.layer1Enabled {
                requestFullSweep(immediate: true)
            }
        case .parseError(let err), .fileError(let err):
            reportCustomRulesIssue(err, fallback: "previous rules retained")
        }
    }

    private func reportCustomRulesIssue(_ message: String, fallback: String) {
        self.customRulesIssue = message
        auditLogger.record(kind: .system, summary: "rules.json (\(fallback)): \(message)")
        onStatsChanged?(stats)
    }

    private func applyCustomRules(_ config: CustomRulesConfig, recordAudit: Bool) {
        self.customRulesIssue = nil
        self.customRules = config
        self.lastRulesModDate = (try? FileManager.default.attributesOfItem(atPath: CustomRulesConfig.configURL.path)[.modificationDate]) as? Date
        let compiled = config.compile()
        detector.updateCustomRules(keywords: compiled.keywords, regexRules: compiled.regexRules)
        semanticEngine.updateRules(labels: compiled.aiLabels, threshold: compiled.aiThreshold)

        var blRule = WindowBlacklistRule.default
        blRule.appNames.formUnion(compiled.shieldedApps)
        blRule.titleKeywords.append(contentsOf: compiled.shieldedWindowKeywords)
        blacklistEngine.updateRule(blRule)

        if recordAudit {
            auditLogger.record(
                kind: .system,
                summary: "Reloaded rules.json (\(compiled.keywords.count) custom keyword(s), \(compiled.aiLabels.count) AI label(s), threshold=\(String(format: "%.2f", compiled.aiThreshold)))"
            )
        }
        onStatsChanged?(stats)
    }

    /// Immediate synchronous disarmament used during app termination.
    public func emergencyDisarmSync() {
        watchdog.disarm()
        watchdog.stopMonitoring()
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        endAppNapPrevention()
        actionFirewall.stop()
        semanticEngine.stop()
    }

    public func start(enableFirewall: Bool = false, enableSemanticModel: Bool? = nil) async throws {
        guard !isTransitioning else { return }
        isTransitioning = true
        let result: Result<Void, Error>
        do {
            if let explicit = enableSemanticModel {
                stats.semanticModelEnabled = explicit && SemanticPIIEngine.allowsExternalRuntime
            }
            try await startInternal(enableFirewall: enableFirewall)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        isTransitioning = false
        if let target = desiredScreenShieldEnabled {
            await setScreenShieldEnabled(target)
        } else {
            await drainPendingSleepPause()
            await drainPendingScreenReconfigureIfNeeded()
        }
        try result.get()
    }

    private func startHostServices(enableFirewall: Bool) {
        guard !hostSessionActive else { return }
        hostSessionActive = true
        watchdog.startMonitoring()
        startHeartbeatTimer()
        installSystemObservers()

        if let front = NSWorkspace.shared.frontmostApplication {
            actionFirewall.updateFrontmostApp(name: front.localizedName ?? "", pid: front.processIdentifier)
        }

        stats.firewallEnabled = enableFirewall
        if enableFirewall {
            lastPasteboardChangeCount = NSPasteboard.general.changeCount
            actionFirewall.updateClipboardTextForDangerCheck(NSPasteboard.general.string(forType: .string))
            do {
                try actionFirewall.start()
            } catch {
                auditLogger.record(kind: .system, summary: "Action Firewall unavailable: \(error.localizedDescription)")
                stats.firewallEnabled = false
            }
        }

        if stats.semanticModelEnabled && semanticEngine.currentState == .disabled {
            semanticEngine.startAsync()
        }
    }

    private typealias DisplayTarget = (screen: NSScreen, geometry: ZeroLeakFullScreenEngine.DisplayGeometry)

    private func currentDisplayTargets() -> [DisplayTarget] {
        var targets: [DisplayTarget] = []
        missingDisplayIDCount = 0
        for screen in NSScreen.screens {
            guard let geometry = ZeroLeakFullScreenEngine.DisplayGeometry(screen: screen) else {
                missingDisplayIDCount += 1
                continue
            }
            // A mirror displays an existing drawable desktop; do not capture the same desktop twice.
            if CGDisplayMirrorsDisplay(geometry.id) == kCGNullDirectDisplay {
                targets.append((screen, geometry))
            }
        }
        stats.connectedDisplayCount = targets.count + missingDisplayIDCount
        return targets
    }

    private func reconcileDisplays(layer1On: Bool) async throws {
        let targets = currentDisplayTargets()
        let targetIDs = Set(targets.map { $0.geometry.id })
        failedDisplayIDs.formIntersection(targetIDs)
        stats.notificationsMutedWhileSharing = SystemNotificationState.areBannersMutedWhileSharing()

        // Cover every new display before the first asynchronous capture operation.
        var prepared: [CGDirectDisplayID: ZeroLeakFullScreenEngine] = [:]
        for (screen, geometry) in targets {
            if let current = pipelines[geometry.id], current.geometry == geometry {
                _ = current.engine.refreshDisplayInsetsIfNeeded(for: screen)
                continue
            }
            let engine = makeEngine(for: geometry.id)
            engine.prepare(on: screen, geometry: geometry, layer1On: layer1On,
                           layer2On: stats.layer2Enabled, blacklistOn: stats.blacklistEnabled)
            prepared[geometry.id] = engine
        }

        for id in Array(pipelines.keys) where !targetIDs.contains(id) {
            if let removed = pipelines.removeValue(forKey: id) {
                await removed.engine.stop()
            }
        }

        // Read WindowServer inventory only when a new stream is needed, then share it across displays.
        var inventory: ZeroLeakFullScreenEngine.CaptureInventory?
        var inventoryError: Error?
        if !prepared.isEmpty {
            do {
                inventory = try await loadCaptureInventory()
            } catch {
                inventoryError = error
            }
        }
        var firstError: Error?
        for (_, geometry) in targets {
            if desiredScreenShieldEnabled == false || pendingPauseForSleep { break }
            let id = geometry.id
            guard let engine = prepared.removeValue(forKey: id) else { continue }

            let previous = pipelines.removeValue(forKey: id)
            do {
                guard let inventoryForStart = inventory else {
                    throw inventoryError ?? NSError(
                        domain: "Parachute", code: 10, userInfo: [NSLocalizedDescriptionKey: "No capture inventory for display \(id)"]
                    )
                }
                pipelines[id] = DisplayPipeline(geometry: geometry, engine: engine)
                inventory = try await engine.startPrepared(inventory: inventoryForStart)
                if pipelines[id]?.engine === engine {
                    pipelines[id]?.captureActive = true
                    failedDisplayIDs.remove(id)
                    engine.setLayer2Enabled(stats.layer2Enabled)
                }
            } catch {
                if pipelines[id]?.engine === engine { pipelines.removeValue(forKey: id) }
                await engine.stop()
                failedDisplayIDs.insert(id)
                if firstError == nil { firstError = error }
                recordDisplayError(error, operation: "Start capture", displayID: id)
            }
            // A replacement's opaque startup cover is ordered before the old overlay is removed.
            if let previous { await previous.engine.stop() }
            updateCaptureActivity()
        }
        for engine in prepared.values { await engine.stop() }
        updateCaptureActivity()
        if !stats.isRunning && desiredScreenShieldEnabled != false {
            throw firstError ?? NSError(domain: "Parachute", code: 10, userInfo: [NSLocalizedDescriptionKey: "No active display can be protected"])
        }
    }

    private func stopZeroLeakStream(disablingLayer1: Bool) async {
        cancelCaptureRecovery()
        watchdog.disarm()
        if disablingLayer1 { stats.layer1Enabled = false }
        let active = pipelines.values.map(\.engine)
        pipelines.removeAll()
        failedDisplayIDs.removeAll()
        missingDisplayIDCount = 0
        pendingCaptureFilterRefresh = false
        updateCaptureActivity()
        for engine in active { await engine.stop() }
    }

    private func startInternal(enableFirewall: Bool) async throws {
        guard !NSScreen.screens.isEmpty else {
            throw NSError(domain: "Parachute", code: 10, userInfo: [NSLocalizedDescriptionKey: "No active display"])
        }
        try await startCaptureWithHostServices(layer1On: stats.layer1Enabled, enableFirewall: enableFirewall)

        let firewallSegment = stats.firewallEnabled ? ", Firewall=ON" : ""
        auditLogger.record(
            kind: .system,
            summary: "Parachute started (Shield=\(stats.layer1Enabled ? "ON" : "OFF"), OriginalView=\(stats.originalViewDisplayCount > 0 ? "ON" : "OFF")\(firewallSegment), Displays=\(stats.connectedDisplayCount))"
        )
        onStatsChanged?(stats)
    }

    private func startCaptureWithHostServices(layer1On: Bool, enableFirewall: Bool) async throws {
        let hadHostSession = hostSessionActive
        startHostServices(enableFirewall: enableFirewall)
        do {
            try await reconcileDisplays(layer1On: layer1On)
        } catch {
            if !hadHostSession && !stats.isRunning {
                pendingPauseForSleep = false
                await stopInternal()
            }
            throw error
        }
    }

    public func stop() async {
        cancelCaptureRecovery()
        desiredScreenShieldEnabled = nil
        pendingScreenReconfigure = false
        while isTransitioning {
            try? await Task.sleep(for: .milliseconds(15))
        }
        isTransitioning = true
        defer { isTransitioning = false }
        shouldAutoResumeOnUnlock = false
        pendingPauseForSleep = false
        pendingScreenReconfigure = false
        removeUnlockResumeObservers()
        await stopInternal()
    }

    private func stopInternal() async {
        hostSessionActive = false
        pendingScreenReconfigure = false
        watchdog.disarm()
        watchdog.stopMonitoring()
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        endAppNapPrevention()
        removeSystemObservers()
        actionFirewall.updateClickThroughWindowIDs([])
        actionFirewall.stop()
        semanticEngine.stopAsync()
        await stopZeroLeakStream(disablingLayer1: false)
        auditLogger.record(kind: .system, summary: "Parachute stopped")
        onStatsChanged?(stats)
    }

    /// Toggles Screen Shield while genuinely starting/stopping `SCStream` (`ZeroLeakFullScreenEngine`),
    /// so disabling Screen Shield puts Parachute into zero-capture Standby and restores macOS notifications.
    public func setScreenShieldEnabled(_ enabled: Bool) async {
        shouldAutoResumeOnUnlock = false
        pendingPauseForSleep = false
        removeUnlockResumeObservers()
        desiredScreenShieldEnabled = enabled
        guard !isTransitioning else { return }

        isTransitioning = true
        while let target = desiredScreenShieldEnabled {
            desiredScreenShieldEnabled = nil
            activeScreenShieldTarget = target
            if target {
                if !stats.isRunning {
                    do {
                        stats.layer1Enabled = true
                        try await startCaptureWithHostServices(
                            layer1On: true, enableFirewall: stats.firewallEnabled && AXIsProcessTrusted()
                        )
                        auditLogger.record(kind: .system, summary: "Screen Shield ON")
                    } catch {
                        recordDisplayError(error, operation: "Screen Shield start failed")
                    }
                } else if !stats.layer1Enabled {
                    setLayer1Enabled(true)
                }
            } else {
                await stopZeroLeakStream(disablingLayer1: true)
                auditLogger.record(kind: .system, summary: "Screen Shield OFF (Standby mode)")
            }
            stats.notificationsMutedWhileSharing = SystemNotificationState.areBannersMutedWhileSharing()
            onStatsChanged?(stats)
        }
        activeScreenShieldTarget = nil
        isTransitioning = false
        await drainPendingSleepPause()
        await drainPendingScreenReconfigureIfNeeded()
    }

    public func refreshCaptureExclusionFilter(force: Bool = false) {
        guard stats.isRunning else { return }
        if isRefreshingCaptureFilter {
            pendingCaptureFilterRefresh = true
            return
        }
        if !force {
            guard let excluded = ZeroLeakFullScreenEngine.currentForeignOverlayIDs(),
                  pipelines.values.contains(where: { $0.engine.needsCaptureFilterUpdate(foreignOverlayIDs: excluded) }) else { return }
        }
        isRefreshingCaptureFilter = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isRefreshingCaptureFilter = false
                if self.pendingCaptureFilterRefresh {
                    self.pendingCaptureFilterRefresh = false
                    self.refreshCaptureExclusionFilter(force: true)
                }
            }
            do {
                let inventory = try await ZeroLeakFullScreenEngine.CaptureInventory.load()
                for (id, pipeline) in self.pipelines where self.pipelines[id]?.engine === pipeline.engine {
                    do {
                        try await pipeline.engine.updateCaptureFilter(using: inventory)
                    } catch {
                        self.recordDisplayError(error, operation: "Refresh capture exclusions", displayID: id)
                    }
                }
            } catch {
                self.recordDisplayError(error, operation: "Read capture exclusions")
            }
        }
    }

    private func refreshActiveDisplayInsetsIfNeeded() {
        guard hostSessionActive else { return }
        if isTransitioning {
            pendingScreenReconfigure = true
            return
        }
        for (screen, geometry) in currentDisplayTargets() {
            if pipelines[geometry.id]?.geometry == geometry {
                _ = pipelines[geometry.id]?.engine.refreshDisplayInsetsIfNeeded(for: screen)
            }
        }
    }

    private func requestFullSweep(immediate: Bool = false) {
        for pipeline in pipelines.values {
            if immediate {
                pipeline.engine.triggerFreshFullSweep()
            } else {
                pipeline.engine.requestFullSweep()
            }
        }
    }

    private func handleDisplayParametersChanged() async {
        if isTransitioning {
            pendingScreenReconfigure = true
            return
        }
        await reconfigureForDisplayChange()
    }

    private func drainPendingScreenReconfigureIfNeeded() async {
        guard pendingScreenReconfigure, !isTransitioning else { return }
        await reconfigureForDisplayChange()
    }

    private func reconfigureForDisplayChange() async {
        var nextUserToggle: Bool? = nil
        isTransitioning = true
        let shouldKeepRunning = hostSessionActive && (stats.isRunning || stats.layer1Enabled)
        let keepL1 = stats.layer1Enabled
        activeScreenShieldTarget = shouldKeepRunning && keepL1
        do {
            defer {
                nextUserToggle = desiredScreenShieldEnabled
                desiredScreenShieldEnabled = nil
                activeScreenShieldTarget = nil
                isTransitioning = false
            }
            repeat {
                pendingScreenReconfigure = false
                if desiredScreenShieldEnabled == false || pendingPauseForSleep { break }
                if shouldKeepRunning {
                    do {
                        try await reconcileDisplays(layer1On: keepL1)
                    } catch {
                        if keepL1 && sessionIsInactive() && desiredScreenShieldEnabled != false {
                            pendingPauseForSleep = true
                        }
                        recordDisplayError(error, operation: "Reconcile displays")
                    }
                } else {
                    _ = currentDisplayTargets()
                }
                onStatsChanged?(stats)
            } while pendingScreenReconfigure
        }
        // Drain any Screen Shield toggle clicked while display reconfiguration held `isTransitioning`.
        if let target = nextUserToggle {
            await setScreenShieldEnabled(target)
        } else {
            await drainPendingSleepPause()
        }
    }

    @discardableResult
    public func refreshNotificationSettingState() -> Bool {
        let muted = SystemNotificationState.areBannersMutedWhileSharing()
        if stats.notificationsMutedWhileSharing != muted {
            stats.notificationsMutedWhileSharing = muted
            onStatsChanged?(stats)
        }
        return muted
    }

    public func setLayer1Enabled(_ enabled: Bool) {
        stats.layer1Enabled = enabled
        for id in Array(pipelines.keys) {
            pipelines[id]?.metrics = nil
            pipelines[id]?.engine.setLayer1Enabled(enabled)
        }
        refreshDisplayStats()
        if stats.isRunning && enabled {
            watchdog.arm()
        } else {
            watchdog.disarm()
        }
        auditLogger.record(kind: .system, summary: "Screen Shield \(enabled ? "ON" : "OFF")")
        onStatsChanged?(stats)
    }

    public func setLayer2Enabled(_ enabled: Bool) {
        stats.layer2Enabled = enabled
        for pipeline in pipelines.values { pipeline.engine.setLayer2Enabled(enabled) }
        refreshDisplayStats()
        auditLogger.record(kind: .system, summary: "See Original Text \(enabled ? "ON" : "OFF")")
        onStatsChanged?(stats)
    }

    public func setFirewallEnabled(_ enabled: Bool) {
        if enabled && (stats.isRunning || hostSessionActive) && !actionFirewall.isTapRunning {
            do {
                try actionFirewall.start()
            } catch {
                stats.firewallEnabled = false
                actionFirewall.setEnabled(false)
                auditLogger.record(kind: .system, summary: "Action Firewall could not start: \(error.localizedDescription)")
                onStatsChanged?(stats)
                return
            }
        }
        stats.firewallEnabled = enabled
        actionFirewall.setEnabled(enabled)
        auditLogger.record(kind: .system, summary: "Action Firewall \(enabled ? "ON" : "OFF")")
        onStatsChanged?(stats)
    }

    public func setBlacklistEnabled(_ enabled: Bool) {
        stats.blacklistEnabled = enabled
        for pipeline in pipelines.values { pipeline.engine.setBlacklistEnabled(enabled) }
        auditLogger.record(kind: .system, summary: "Sensitive Apps Shield \(enabled ? "ON" : "OFF")")
        onStatsChanged?(stats)
    }

    public func setSemanticModelEnabled(_ enabled: Bool) {
        guard SemanticPIIEngine.allowsExternalRuntime else { return }
        stats.semanticModelEnabled = enabled
        if enabled {
            semanticEngine.startAsync()
        } else {
            // Non-blocking teardown so MainActor never stalls waiting for an in-flight ONNX batch (`ortLock`)!
            semanticEngine.stopAsync()
            if stats.isRunning && stats.layer1Enabled {
                requestFullSweep(immediate: true)
            } else {
                requestFullSweep()
            }
        }
        auditLogger.record(kind: .system, summary: "AI Privacy Model \(enabled ? "ON" : "OFF")")
        onStatsChanged?(stats)
    }

    // MARK: - Timers, App Nap Prevention & System Lifecycle Observers

    /// Prevents macOS App Nap from coalescing `RunLoop.main` timers to 2–10s or throttling Layer 2 GPU
    /// presentation on `.accessory` menu-bar apps after ~2 minutes without focus, while still permitting
    /// normal system idle sleep when the user steps away.
    private func beginAppNapPrevention() {
        guard appNapActivityToken == nil else { return }
        appNapActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Parachute active zero-leak screen protection"
        )
    }

    private func endAppNapPrevention() {
        if let token = appNapActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivityToken = nil
        }
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Beat synchronously on RunLoop.main (zero Swift Concurrency Task-hop latency!)
            self.watchdog.beat()
            MainActor.assumeIsolated {
                if self.stats.firewallEnabled {
                    // O(1) pasteboard changeCount check for synthetic Cmd+V terminal paste guard
                    let pbCount = NSPasteboard.general.changeCount
                    if pbCount != self.lastPasteboardChangeCount {
                        self.lastPasteboardChangeCount = pbCount
                        self.actionFirewall.updateClipboardTextForDangerCheck(NSPasteboard.general.string(forType: .string))
                    }
                }
                // Hot-reload rules.json, notification sharing pref,
                // dynamic menu bar height (auto-hide/full-screen), and external overlay filter drift every 2s
                self.rulesPollCounter &+= 1
                if self.rulesPollCounter % 10 == 0 {
                    if let mtime = (try? FileManager.default.attributesOfItem(atPath: CustomRulesConfig.configURL.path)[.modificationDate]) as? Date,
                       mtime != self.lastRulesModDate {
                        self.reloadCustomRules()
                    }
                    self.refreshNotificationSettingState()
                    self.refreshActiveDisplayInsetsIfNeeded()
                    self.refreshCaptureExclusionFilter()
                    for pipeline in self.pipelines.values { pipeline.engine.refreshSafetySweepIfDue() }
                }
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func installSystemObservers() {
        removeSystemObservers()
        let wsNC = NSWorkspace.shared.notificationCenter

        workspaceObserver = wsNC.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.actionFirewall.updateFrontmostApp(name: app.localizedName ?? "", pid: app.processIdentifier)
            }
            Task { @MainActor [weak self] in
                self?.refreshActiveDisplayInsetsIfNeeded()
                self?.refreshCaptureExclusionFilter()
                self?.requestFullSweep()
            }
        }

        activeSpaceObserver = wsNC.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshActiveDisplayInsetsIfNeeded()
                self.requestFullSweep()
                // Re-check once after macOS native Full Screen Space transition finishes updating `visibleFrame`.
                try? await Task.sleep(for: .milliseconds(350))
                self.refreshActiveDisplayInsetsIfNeeded()
            }
        }

        appLaunchObserver = wsNC.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bid = app.bundleIdentifier,
                  ZeroLeakFullScreenEngine.configuredOverlayBundleIDs.contains(bid) else {
                return
            }
            Task { @MainActor [weak self] in
                self?.refreshCaptureExclusionFilter()
                try? await Task.sleep(for: .milliseconds(600))
                self?.refreshCaptureExclusionFilter()
            }
        }

        appTerminateObserver = wsNC.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bid = app.bundleIdentifier,
                  ZeroLeakFullScreenEngine.configuredOverlayBundleIDs.contains(bid) else {
                return
            }
            Task { @MainActor [weak self] in
                self?.refreshCaptureExclusionFilter()
            }
        }

        sleepObserver = wsNC.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.watchdog.disarm()
        }

        wakeObserver = wsNC.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.stats.isRunning else { return }
                self.watchdog.beat()
                if self.stats.layer1Enabled {
                    self.watchdog.arm()
                }
                self.refreshActiveDisplayInsetsIfNeeded()
                self.requestFullSweep()
            }
        }

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleDisplayParametersChanged()
            }
        }
    }

    private func removeSystemObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        if let obs = workspaceObserver { wsNC.removeObserver(obs); workspaceObserver = nil }
        if let obs = activeSpaceObserver { wsNC.removeObserver(obs); activeSpaceObserver = nil }
        if let obs = appLaunchObserver { wsNC.removeObserver(obs); appLaunchObserver = nil }
        if let obs = appTerminateObserver { wsNC.removeObserver(obs); appTerminateObserver = nil }
        if let obs = sleepObserver { wsNC.removeObserver(obs); sleepObserver = nil }
        if let obs = wakeObserver { wsNC.removeObserver(obs); wakeObserver = nil }
        if let obs = screenParamsObserver { NotificationCenter.default.removeObserver(obs); screenParamsObserver = nil }
    }

    private func installUnlockResumeObservers() {
        removeUnlockResumeObservers()
        let resumeBlock: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(400))
                } catch {
                    return
                }
                await self?.resumeAfterSleepIfReady()
            }
        }
        screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main,
            using: resumeBlock
        )
        screenUnlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main,
            using: resumeBlock
        )
    }

    private func resumeAfterSleepIfReady() async {
        guard shouldAutoResumeOnUnlock, !isTransitioning, !stats.isRunning, !sessionIsInactive() else { return }
        do {
            try await start(enableFirewall: stats.firewallEnabled, enableSemanticModel: stats.semanticModelEnabled)
            shouldAutoResumeOnUnlock = false
            removeUnlockResumeObservers()
        } catch {
            recordDisplayError(error, operation: "Auto-resume after unlock deferred")
        }
    }

    private func removeUnlockResumeObservers() {
        if let obs = screenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            screenWakeObserver = nil
        }
        if let obs = screenUnlockObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            screenUnlockObserver = nil
        }
    }
}
