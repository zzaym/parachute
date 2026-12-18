import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct ShieldRuntimeStats: Sendable {
    public var isRunning: Bool = false
    public var layer1Enabled: Bool = true
    public var layer2Enabled: Bool = true
    public var firewallEnabled: Bool = false
    public var blacklistEnabled: Bool = false
    public var semanticModelEnabled: Bool = true
    public var semanticModelState: SemanticModelState = .disabled
    public var notificationsMutedWhileSharing: Bool = SystemNotificationState.areBannersMutedWhileSharing()
    public var connectedDisplayCount: Int = 1
    public var activePIIBoxes: Int = 0
    public var activeBlacklistBoxes: Int = 0
    public var uniqueTokensCount: Int = 0
    public var blockedActionsCount: Int = 0
    public var humanFPS: Double = 0
    public var lastOCRMs: Double = 0
    public var lastDirtyAreaPct: Double = 0
    public var axFastPathHits: Int = 0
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
    public let detector = PIIDetector()
    public let blacklistEngine = WindowBlacklistEngine()
    public let semanticEngine = SemanticPIIEngine()
    public let zeroLeakEngine: ZeroLeakFullScreenEngine
    public let actionFirewall: ActionFirewall
    public let auditLogger = AuditLogger()
    public let watchdog = FreezeWatchdog(timeoutSeconds: 3.0)

    public private(set) var stats = ShieldRuntimeStats()
    public private(set) var customRules: CustomRulesConfig = .default
    public var onStatsChanged: ((ShieldRuntimeStats) -> Void)?

    private var isTransitioning: Bool = false
    private var hostSessionActive: Bool = false
    private var activeScreenShieldTarget: Bool?
    private var desiredScreenShieldEnabled: Bool?
    private var shouldAutoResumeOnUnlock: Bool = false

    /// Current intended Screen Shield state (coalescing any pending transition).
    public var effectiveScreenShieldTarget: Bool {
        desiredScreenShieldEnabled ?? activeScreenShieldTarget ?? (stats.isRunning && stats.layer1Enabled)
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

    public init(firewallPolicy: ActionFirewallPolicy = .default) {
        self.zeroLeakEngine = ZeroLeakFullScreenEngine(
            detector: detector,
            blacklistEngine: blacklistEngine,
            semanticEngine: semanticEngine
        )
        self.actionFirewall = ActionFirewall(policy: firewallPolicy)
        self.stats.semanticModelEnabled = SemanticPIIEngine.isRuntimeAvailable
        switch CustomRulesConfig.loadSafely() {
        case .loaded(let cfg), .createdDefault(let cfg):
            applyCustomRules(cfg, recordAudit: false)
        case .parseError(let err):
            applyCustomRules(.default, recordAudit: false)
            auditLogger.record(kind: .system, summary: "rules.json parse error (keeping defaults, file preserved): \(err)")
        }
        wireCallbacks()
    }

    private func wireCallbacks() {
        zeroLeakEngine.onMetricsUpdate = { [weak self] metrics, labels in
            let apply: @MainActor () -> Void = {
                guard let self else { return }
                self.stats.humanFPS = metrics.humanFPS
                self.stats.lastOCRMs = metrics.ocrMs
                self.stats.lastDirtyAreaPct = metrics.dirtyAreaPercent
                self.stats.activePIIBoxes = metrics.activePIIBoxes
                self.stats.activeBlacklistBoxes = metrics.activeBlacklistBoxes
                self.stats.axFastPathHits = metrics.axFastPathHits
                self.stats.uniqueTokensCount = self.detector.vault.uniqueTokenCount()
                if !labels.isEmpty && metrics.ocrMs > 0 {
                    let sortedSig = labels.sorted().joined(separator: ",")
                    self.auditLogger.recordRedactionThrottled(
                        signature: "zl:\(sortedSig)",
                        summary: "Redacted \(labels.count) item(s): \(labels.joined(separator: ", ")) [OCR \(String(format: "%.1f", metrics.ocrMs))ms]"
                    )
                }
                self.onStatsChanged?(self.stats)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(apply)
            } else {
                Task { @MainActor in apply() }
            }
        }

        // If SCStream stops unexpectedly (screen lock / sleep / permission revoke), immediately tear down
        // all timers, watchdog, App Nap, firewall & ONNX resources, restore native display, and auto-resume on unlock!
        zeroLeakEngine.onStreamError = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.stats.isRunning else { return }
                let screenLockedOrAsleep = (CGDisplayIsAsleep(CGMainDisplayID()) != 0)
                    || ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Int == 1)

                self.desiredScreenShieldEnabled = nil
                self.hostSessionActive = false
                self.watchdog.disarm()
                self.watchdog.stopMonitoring()
                self.heartbeatTimer?.invalidate()
                self.heartbeatTimer = nil
                self.endAppNapPrevention()
                self.removeSystemObservers()
                self.actionFirewall.updateClickThroughWindowIDs([])
                self.actionFirewall.stop()
                self.semanticEngine.stopAsync()

                self.stats.isRunning = false
                self.stats.humanFPS = 0
                self.stats.lastOCRMs = 0
                self.stats.lastDirtyAreaPct = 0
                self.stats.activePIIBoxes = 0
                self.stats.activeBlacklistBoxes = 0
                if screenLockedOrAsleep {
                    self.shouldAutoResumeOnUnlock = true
                    self.installUnlockResumeObservers()
                    self.auditLogger.record(kind: .system, summary: "Paused on screen lock/sleep — will auto-resume on unlock.")
                } else {
                    self.auditLogger.record(kind: .system, summary: "Capture stream stopped: \(error.localizedDescription) — native display restored.")
                }
                self.onStatsChanged?(self.stats)
            }
        }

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
                    self.zeroLeakEngine.triggerFreshFullSweep()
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
                zeroLeakEngine.triggerFreshFullSweep()
            }
        case .parseError(let err):
            // Never overwrite user's rules.json on syntax typo / partial editor write!
            auditLogger.record(kind: .system, summary: "Skipped malformed rules.json (previous rules retained): \(err)")
        }
    }

    private func applyCustomRules(_ config: CustomRulesConfig, recordAudit: Bool) {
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
        do {
            if let explicit = enableSemanticModel {
                stats.semanticModelEnabled = explicit
            }
            try await startInternal(enableFirewall: enableFirewall)
            isTransitioning = false
        } catch {
            isTransitioning = false
            throw error
        }
        await drainPendingScreenReconfigureIfNeeded()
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

    private func startZeroLeakStream(layer1On: Bool) async throws {
        guard let screen = NSScreen.screens.first else {
            throw NSError(domain: "PIIShield", code: 10, userInfo: [NSLocalizedDescriptionKey: "No active display"])
        }
        stats.connectedDisplayCount = NSScreen.screens.count
        stats.notificationsMutedWhileSharing = SystemNotificationState.areBannersMutedWhileSharing()
        beginAppNapPrevention()

        do {
            try await zeroLeakEngine.start(
                on: screen,
                layer1On: layer1On,
                layer2On: stats.layer2Enabled,
                blacklistOn: stats.blacklistEnabled
            )
            actionFirewall.updateClickThroughWindowIDs(zeroLeakEngine.overlayWindowIDs)
            stats.layer1Enabled = layer1On
            stats.isRunning = true
            watchdog.beat()
            if layer1On { watchdog.arm() } else { watchdog.disarm() }
        } catch {
            endAppNapPrevention()
            watchdog.disarm()
            stats.isRunning = false
            throw error
        }
    }

    private func stopZeroLeakStream(disablingLayer1: Bool) async {
        watchdog.disarm()
        endAppNapPrevention()
        actionFirewall.updateClickThroughWindowIDs([])
        await zeroLeakEngine.stop()
        stats.isRunning = false
        if disablingLayer1 {
            stats.layer1Enabled = false
        }
        stats.humanFPS = 0
        stats.lastOCRMs = 0
        stats.lastDirtyAreaPct = 0
        stats.activePIIBoxes = 0
        stats.activeBlacklistBoxes = 0
    }

    private func startInternal(enableFirewall: Bool) async throws {
        guard let _ = NSScreen.screens.first else {
            throw NSError(domain: "PIIShield", code: 10, userInfo: [NSLocalizedDescriptionKey: "No active display"])
        }
        startHostServices(enableFirewall: enableFirewall)
        do {
            try await startZeroLeakStream(layer1On: stats.layer1Enabled)
        } catch {
            await stopInternal()
            throw error
        }

        let firewallSegment = stats.firewallEnabled ? ", Firewall=ON" : ""
        auditLogger.record(
            kind: .system,
            summary: "PIIShield started (Shield=\(stats.layer1Enabled ? "ON" : "OFF"), OriginalView=\(stats.layer2Enabled ? "ON" : "OFF")\(firewallSegment), Displays=\(stats.connectedDisplayCount))"
        )
        onStatsChanged?(stats)
    }

    public func stop() async {
        desiredScreenShieldEnabled = nil
        pendingScreenReconfigure = false
        while isTransitioning {
            try? await Task.sleep(for: .milliseconds(15))
        }
        isTransitioning = true
        defer { isTransitioning = false }
        shouldAutoResumeOnUnlock = false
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
        await zeroLeakEngine.stop()
        stats.isRunning = false
        stats.humanFPS = 0
        stats.lastOCRMs = 0
        stats.lastDirtyAreaPct = 0
        stats.activePIIBoxes = 0
        stats.activeBlacklistBoxes = 0
        auditLogger.record(kind: .system, summary: "PIIShield stopped")
        onStatsChanged?(stats)
    }

    /// Toggles Screen Shield while genuinely starting/stopping `SCStream` (`ZeroLeakFullScreenEngine`),
    /// so disabling Screen Shield puts PIIShield into zero-capture Standby and restores macOS notifications.
    public func setScreenShieldEnabled(_ enabled: Bool) async {
        shouldAutoResumeOnUnlock = false
        removeUnlockResumeObservers()
        desiredScreenShieldEnabled = enabled
        guard !isTransitioning else { return }

        isTransitioning = true
        defer {
            isTransitioning = false
            activeScreenShieldTarget = nil
            desiredScreenShieldEnabled = nil
        }

        while let target = desiredScreenShieldEnabled {
            desiredScreenShieldEnabled = nil
            activeScreenShieldTarget = target
            if target {
                if !hostSessionActive {
                    startHostServices(enableFirewall: stats.firewallEnabled && AXIsProcessTrusted())
                }
                if !stats.isRunning {
                    do {
                        try await startZeroLeakStream(layer1On: true)
                        auditLogger.record(kind: .system, summary: "Screen Shield ON (SCStream started)")
                    } catch {
                        stats.layer1Enabled = false
                        auditLogger.record(kind: .system, summary: "Screen Shield start error: \(error.localizedDescription)")
                    }
                } else if !stats.layer1Enabled {
                    setLayer1Enabled(true)
                }
            } else {
                if stats.isRunning {
                    await stopZeroLeakStream(disablingLayer1: true)
                    auditLogger.record(kind: .system, summary: "Screen Shield OFF (SCStream stopped — Standby mode)")
                } else {
                    stats.layer1Enabled = false
                }
            }
            stats.notificationsMutedWhileSharing = SystemNotificationState.areBannersMutedWhileSharing()
            onStatsChanged?(stats)
        }
        if pendingScreenReconfigure {
            Task { @MainActor [weak self] in
                await self?.drainPendingScreenReconfigureIfNeeded()
            }
        }
    }

    public func refreshCaptureExclusionFilter(force: Bool = false) {
        guard stats.isRunning else { return }
        zeroLeakEngine.refreshContentFilterIfNeeded(force: force)
    }

    private func refreshActiveDisplayInsetsIfNeeded() {
        guard stats.isRunning, !isTransitioning, let screen = NSScreen.screens.first else { return }
        _ = zeroLeakEngine.refreshDisplayInsetsIfNeeded(for: screen)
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
        let shouldKeepRunning = stats.isRunning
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
                stats.connectedDisplayCount = NSScreen.screens.count
                // Respect an incoming user Screen Shield OFF toggle immediately instead of wasting a restart.
                if desiredScreenShieldEnabled == false {
                    onStatsChanged?(stats)
                    break
                }
                guard shouldKeepRunning else {
                    onStatsChanged?(stats)
                    continue
                }
                auditLogger.record(kind: .system, summary: "Display changed (\(stats.connectedDisplayCount) display(s)) — reconfiguring...")
                if stats.isRunning {
                    await stopZeroLeakStream(disablingLayer1: false)
                }
                do {
                    try await startZeroLeakStream(layer1On: keepL1)
                } catch {
                    auditLogger.record(kind: .system, summary: "Display reconfigure error: \(error.localizedDescription)")
                }
                onStatsChanged?(stats)
            } while pendingScreenReconfigure
        }
        // Drain any Screen Shield toggle clicked while display reconfiguration held `isTransitioning`.
        if let target = nextUserToggle {
            await setScreenShieldEnabled(target)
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
        zeroLeakEngine.setLayer1Enabled(enabled)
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
        zeroLeakEngine.setLayer2Enabled(enabled)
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
        zeroLeakEngine.setBlacklistEnabled(enabled)
        auditLogger.record(kind: .system, summary: "Sensitive Apps Shield \(enabled ? "ON" : "OFF")")
        onStatsChanged?(stats)
    }

    public func setSemanticModelEnabled(_ enabled: Bool) {
        stats.semanticModelEnabled = enabled
        if enabled {
            semanticEngine.startAsync()
        } else {
            // Non-blocking teardown so MainActor never stalls waiting for an in-flight ONNX batch (`ortLock`)!
            semanticEngine.stopAsync()
            if stats.isRunning && stats.layer1Enabled {
                zeroLeakEngine.triggerFreshFullSweep()
            } else {
                zeroLeakEngine.requestFullSweep()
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
            reason: "PIIShield active zero-leak screen protection"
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
                // Hot-reload `~/.config/piishield/rules.json`, notification sharing pref,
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
                self?.zeroLeakEngine.requestFullSweep()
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
                self.zeroLeakEngine.requestFullSweep()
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
                  ZeroLeakFullScreenEngine.defaultExcludedOverlayBundleIDs.contains(bid) else {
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
                  ZeroLeakFullScreenEngine.defaultExcludedOverlayBundleIDs.contains(bid) else {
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
                self.zeroLeakEngine.requestFullSweep()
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
                guard let self, self.shouldAutoResumeOnUnlock, !self.stats.isRunning, !self.isTransitioning else { return }
                try? await Task.sleep(for: .milliseconds(400))
                guard self.shouldAutoResumeOnUnlock, !self.stats.isRunning, !self.isTransitioning else { return }
                // Require BOTH display awake AND session unlocked! (`screensDidWakeNotification` fires while Lock Screen
                // is still up, so clearing observers before unlock left PIIShield permanently OFF!)
                let displayAwake = CGDisplayIsAsleep(CGMainDisplayID()) == 0
                let isLocked = ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Int) == 1
                guard displayAwake && !isLocked else { return }

                do {
                    try await self.start(enableFirewall: self.stats.firewallEnabled, enableSemanticModel: self.stats.semanticModelEnabled)
                    self.shouldAutoResumeOnUnlock = false
                    self.removeUnlockResumeObservers()
                } catch {
                    self.auditLogger.record(kind: .system, summary: "Auto-resume after unlock deferred: \(error.localizedDescription)")
                }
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
