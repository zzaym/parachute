import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ParachuteCore

/// Crisp native-styled menu bar row button with hover highlight for our floating control panel.
@MainActor
private final class PanelMenuRowButton: NSButton {
    private var trackingAreaRef: NSTrackingArea?

    init(title: String, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        self.isBordered = false
        self.alignment = .left
        self.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        self.contentTintColor = .labelColor
        self.wantsLayer = true
        self.layer?.cornerRadius = 6
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingAreaRef = ta
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    func setChecked(_ checked: Bool, label: String, enabled: Bool = true) {
        let prefix = checked ? "✓  " : "     "
        self.title = "  \(prefix)\(label)"
        self.isEnabled = enabled
        self.alphaValue = enabled ? 1.0 : 0.42
        if !enabled {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    func setActionLabel(_ label: String, color: NSColor = .labelColor, indented: Bool = true) {
        self.title = indented ? "       \(label)" : label
        self.isEnabled = true
        self.alphaValue = 1.0
        self.contentTintColor = color
    }

    func setNotice(_ label: String, color: NSColor, interactive: Bool) {
        self.title = "  \(label)"
        self.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        self.contentTintColor = color
        self.isEnabled = interactive
        self.alphaValue = 1.0
        if !interactive {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

@MainActor
final class ParachuteAppDelegate: NSObject, NSApplicationDelegate {
    private let controller = ShieldController()
    private var statusItem: NSStatusItem!
    private var inspectorWindow: NSWindow?
    private var inspectorTextView: NSTextView?

    // Floating control panel above the two shield overlays.
    private var statusPanel: NSPanel?
    private var statusMenuContent: NSView?
    private var initialStartPending = true
    private var initialSetupTask: Task<Void, Never>?
    private var setupNoticeTask: Task<Void, Never>?
    private var showSetupReadyNotice = false
    private var startingShield = false
    private var shieldStartFailed = false
    private var screenCaptureAuthorized = false
    private lazy var screenRecordingSetup = ScreenRecordingSetup()
    private var customRulesEditor: CustomRulesEditor?
    private var globalDismissMonitor: Any?
    private var localDismissMonitor: Any?

    private let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    // Ultra-clean consolidated controls
    private var headerTitleLabel: NSTextField!
    private var summaryLabel: NSTextField!
    private var notifStatusBtn: PanelMenuRowButton!
    private var screenShieldBtn: PanelMenuRowButton!
    private var humanClearBtn: PanelMenuRowButton!
    private var semanticModelBtn: PanelMenuRowButton!
    private var editRulesBtn: PanelMenuRowButton!
    private var inspectorBtn: PanelMenuRowButton!
    private var quitBtn: PanelMenuRowButton!

    func applicationDidFinishLaunching(_ notification: Notification) {
        screenCaptureAuthorized = CGPreflightScreenCaptureAccess()
        setupStatusBar()
        buildStatusPanel()

        controller.onStatsChanged = { [weak self] stats in
            if stats.isRunning { self?.customRulesEditor?.hide() }
            self?.refreshUI(stats: stats)
        }
        controller.auditLogger.onChange = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshInspectorLogIfVisible()
            }
        }

        guard screenCaptureAuthorized else {
            screenRecordingSetup.show()
            return
        }
        beginInitialShieldSetup()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        checkForRevokedScreenCaptureAccess()
    }

    private func checkForRevokedScreenCaptureAccess() {
        guard screenCaptureAuthorized, !CGPreflightScreenCaptureAccess() else { return }
        screenCaptureAuthorized = false
        cancelInitialShieldSetup()
        controller.emergencyDisarmSync()
        refreshUI(stats: controller.stats)
        Task { @MainActor in await controller.stop() }
    }

    private func beginInitialShieldSetup() {
        showSetupReadyNotice = statusPanel?.isVisible == true
        setupNoticeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                // Cancellation means setup finished or the user chose Set Up Later.
                return
            }
            guard !Task.isCancelled, let self, self.initialSetupTask != nil else { return }
            if self.statusPanel?.isVisible == false { self.openStatusPanel() }
        }
        initialSetupTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            // Screen capture and the opaque cover begin only after the synthetic request completes.
            await ZeroLeakFullScreenEngine.waitForVisionWarmup()
            guard !Task.isCancelled, let self else { return }
            self.setupNoticeTask?.cancel()
            self.setupNoticeTask = nil
            self.initialSetupTask = nil
            self.initialStartPending = false
            self.startingShield = true
            self.refreshUI(stats: self.controller.stats)
            do {
                try await self.controller.start(enableFirewall: false, enableSemanticModel: false)
            } catch {
                self.shieldStartFailed = true
                self.controller.auditLogger.record(kind: .system, summary: "Startup error: \(error.localizedDescription)")
                self.checkForRevokedScreenCaptureAccess()
            }
            self.startingShield = false
            self.refreshUI(stats: self.controller.stats)
        }
        refreshUI(stats: controller.stats)
    }

    private func cancelInitialShieldSetup() {
        initialSetupTask?.cancel()
        initialSetupTask = nil
        setupNoticeTask?.cancel()
        setupNoticeTask = nil
        showSetupReadyNotice = false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        cancelInitialShieldSetup()
        closeStatusPanel()
        controller.emergencyDisarmSync()
        Task { @MainActor in
            await controller.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private static func makeParachuteTemplateIcon(pointSize: CGFloat = 16) -> NSImage {
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let scale = min(rect.width, rect.height) / 100.0
            context.saveGState()
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: 50, y: 50)
            context.rotate(by: -0.22)
            context.translateBy(x: -50, y: -50)

            let ink = NSColor.black.cgColor
            context.setFillColor(ink)
            context.setStrokeColor(ink)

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
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = Self.makeParachuteTemplateIcon(pointSize: 16)
            btn.imagePosition = .imageLeading
            btn.title = ""
            btn.target = self
            btn.action = #selector(toggleStatusPanel)
            btn.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
    }

    private func buildStatusPanel() {
        // Layout math: 252 - 12(top) - 19(hdr) - 2 - 15(sum) - 2 - 20(notif) - 9(sep) - 3*26(toggles) - 9(sep) - 3*26(footer) = 8pt bottom margin!
        let panelW: CGFloat = 286
        let panelH: CGFloat = 252

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelW, height: panelH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Floats cleanly above Layer 1 (150) & Layer 2 (151); never set `isFloatingPanel = true` (clobbers level to 3).
        panel.level = NSWindow.Level(rawValue: 165)
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let vfx = makeStatusPanelBackground(frame: NSRect(x: 0, y: 0, width: panelW, height: panelH))

        var y: CGFloat = panelH - 12
        let padX: CGFloat = 10
        let innerW = panelW - padX * 2

        func addLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, height: CGFloat) -> NSTextField {
            y -= height
            let lbl = NSTextField(labelWithString: text)
            lbl.font = NSFont.systemFont(ofSize: size, weight: weight)
            lbl.textColor = color
            lbl.lineBreakMode = .byTruncatingTail
            lbl.frame = NSRect(x: padX + 4, y: y, width: innerW - 8, height: height)
            vfx.addSubview(lbl)
            return lbl
        }

        func addSeparator() {
            y -= 9
            let sep = NSBox(frame: NSRect(x: padX + 4, y: y + 4, width: innerW - 8, height: 1))
            sep.boxType = .separator
            vfx.addSubview(sep)
        }

        func addRowButton(_ title: String, action: Selector) -> PanelMenuRowButton {
            y -= 26
            let btn = PanelMenuRowButton(title: title, target: self, action: action)
            btn.frame = NSRect(x: padX, y: y, width: innerW, height: 24)
            vfx.addSubview(btn)
            return btn
        }

        let headerIcon = NSImageView(frame: NSRect(x: padX + 4, y: y - 17.5, width: 16, height: 16))
        headerIcon.image = Self.makeParachuteTemplateIcon(pointSize: 16)
        headerIcon.contentTintColor = .labelColor
        vfx.addSubview(headerIcon)
        headerTitleLabel = addLabel("Parachute", size: 13.5, weight: .semibold, color: .labelColor, height: 19)
        headerTitleLabel.frame = NSRect(x: padX + 25, y: y, width: innerW - 29, height: 19)
        y -= 2
        summaryLabel = addLabel("0 hidden · 0ms", size: 11, weight: .regular, color: .secondaryLabelColor, height: 15)
        summaryLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        y -= 2
        y -= 20
        notifStatusBtn = PanelMenuRowButton(title: "", target: self, action: #selector(openNotificationSettings))
        notifStatusBtn.frame = NSRect(x: padX, y: y, width: innerW, height: 20)
        vfx.addSubview(notifStatusBtn)

        addSeparator()
        screenShieldBtn = addRowButton("Screen Shield", action: #selector(toggleScreenShield))
        humanClearBtn = addRowButton("See Original Text", action: #selector(toggleHumanClear))
        semanticModelBtn = addRowButton("AI Privacy Model", action: #selector(toggleSemanticModel))

        addSeparator()
        editRulesBtn = addRowButton("Edit Custom Rules…", action: #selector(openCustomRules))
        inspectorBtn = addRowButton("Audit Log…", action: #selector(openInspector))
        quitBtn = addRowButton("Quit Parachute", action: #selector(quitApp))

        panel.contentView = vfx
        statusMenuContent = vfx
        self.statusPanel = panel
        refreshUI(stats: controller.stats)
    }

    private func makeStatusPanelBackground(frame: NSRect) -> NSVisualEffectView {
        let view = NSVisualEffectView(frame: frame)
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 11
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 0.75
        view.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        return view
    }

    @objc private func toggleStatusPanel() {
        guard let panel = statusPanel else { return }
        if panel.isVisible {
            closeStatusPanel()
        } else {
            openStatusPanel()
        }
    }

    private func openStatusPanel() {
        guard let panel = statusPanel else { return }
        checkForRevokedScreenCaptureAccess()
        if initialSetupTask != nil { showSetupReadyNotice = true }
        controller.refreshNotificationSettingState()
        refreshUI(stats: controller.stats)

        let screen = statusItem.button?.window?.screen ?? NSScreen.screens.first
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1470, height: 956)
        let panelSize = panel.frame.size

        var originX = screenFrame.maxX - panelSize.width - 10
        var originY = screenFrame.maxY - 36 - panelSize.height
        if let btnWinFrame = statusItem.button?.window?.frame {
            originX = btnWinFrame.midX - panelSize.width / 2
            originY = btnWinFrame.minY - panelSize.height - 4
        }
        originX = max(screenFrame.minX + 8, min(originX, screenFrame.maxX - panelSize.width - 8))
        originY = max(screenFrame.minY + 8, originY)

        panel.level = NSWindow.Level(rawValue: 165)
        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
        controller.refreshCaptureExclusionFilter()
        panel.orderFrontRegardless()
        installDismissMonitors()
    }

    private func closeStatusPanel() {
        if statusPanel?.isVisible == true {
            setupNoticeTask?.cancel()
            setupNoticeTask = nil
        }
        showSetupReadyNotice = false
        statusPanel?.orderOut(nil)
        removeDismissMonitors()
        restoreStatusMenu()
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        globalDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.statusPanel, panel.isVisible else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.closeStatusPanel()
                }
            }
        }
        localDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.statusPanel, panel.isVisible else { return event }
            if event.type == .keyDown && event.keyCode == 53 {
                self.closeStatusPanel()
                return nil
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                let clickWin = event.window
                let statusBtnWin = self.statusItem.button?.window
                if clickWin !== panel && clickWin !== statusBtnWin {
                    self.closeStatusPanel()
                }
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let m = globalDismissMonitor { NSEvent.removeMonitor(m); globalDismissMonitor = nil }
        if let m = localDismissMonitor { NSEvent.removeMonitor(m); localDismissMonitor = nil }
    }

    private func refreshUI(stats: ShieldRuntimeStats) {
        let shieldActive = screenCaptureAuthorized && stats.isRunning && stats.layer1Enabled
        let warmingUp = initialSetupTask != nil
        let requested = warmingUp || startingShield || controller.effectiveScreenShieldTarget
        let coverage = "\(stats.protectedDisplayCount)/\(stats.connectedDisplayCount) displays protected"
        let status = stats.coverageStatus(requested: requested, startFailed: shieldStartFailed)
        if status == .standby || status == .partial || status == .unavailable {
            showSetupReadyNotice = false
        }
        let title: String
        let badge: String
        if screenCaptureAuthorized {
            switch status {
            case .standby: (title, badge) = ("Standby", "OFF")
            case .preparing: (title, badge) = (warmingUp ? "Setting up" : "Preparing", "…")
            case .ready: (title, badge) = ("Ready", "\(stats.activePIIBoxes)")
            case .partial: (title, badge) = ("Partial coverage", "\(stats.protectedDisplayCount)/\(stats.connectedDisplayCount)")
            case .unavailable: (title, badge) = ("Unavailable", "!")
            }
        } else {
            (title, badge) = ("Permission required", "!")
        }
        statusItem.button?.title = " \(badge)"
        statusItem.button?.setAccessibilityLabel("Parachute: \(title)")
        switch (screenCaptureAuthorized, status) {
        case (true, .ready): statusItem.button?.toolTip = "Ready for whole-display recording"
        case (true, .partial): statusItem.button?.toolTip = "Some displays are unprotected. Check coverage before recording."
        default: statusItem.button?.toolTip = "Parachute · \(title)"
        }
        headerTitleLabel?.stringValue = "Parachute · \(title)"

        let fpsStr = stats.originalViewDisplayCount > 0 ? String(format: " · %.0ffps", stats.humanFPS) : ""
        let aiStr: String
        switch stats.semanticModelState {
        case .loading: aiStr = " · AI Loading…"
        case .ready: aiStr = " · AI On"
        case .failed: aiStr = " · AI Err"
        case .disabled, .unavailable: aiStr = ""
        }
        let multiStr = stats.connectedDisplayCount > 1 ? " · \(coverage)" : ""
        let failureStr = stats.failedDisplayCount > 0 ? " · \(stats.failedDisplayCount) unavailable" : ""
        if !screenCaptureAuthorized {
            summaryLabel?.stringValue = "Screen Recording permission required"
            notifStatusBtn?.setNotice("Protection is off", color: .secondaryLabelColor, interactive: false)
        } else if warmingUp {
            summaryLabel?.stringValue = "Local OCR may take tens of seconds"
            notifStatusBtn?.setNotice("Protection is off. Record when Ready.", color: .secondaryLabelColor, interactive: false)
        } else if status == .preparing {
            summaryLabel?.stringValue = "Preparing the first redacted frame"
            notifStatusBtn?.setNotice("Wait for Ready before recording", color: .secondaryLabelColor, interactive: false)
        } else if shieldActive {
            if status == .partial {
                summaryLabel?.stringValue = coverage + failureStr
            } else if showSetupReadyNotice {
                summaryLabel?.stringValue = "Ready for whole-display recording"
            } else {
                summaryLabel?.stringValue = String(
                    format: "%d hidden · %.0fms%@%@%@%@",
                    stats.activePIIBoxes + stats.activeBlacklistBoxes,
                    stats.lastOCRMs,
                    fpsStr,
                    aiStr,
                    multiStr,
                    failureStr
                )
            }
            if stats.notificationsMutedWhileSharing {
                notifStatusBtn?.setNotice("🔕 Banners muted by macOS sharing ↗", color: .systemOrange, interactive: true)
            } else {
                notifStatusBtn?.setNotice("🔔 Banners allowed while sharing ↗", color: .secondaryLabelColor, interactive: true)
            }
        } else {
            summaryLabel?.stringValue = status == .standby ? "Screen capture off" + aiStr : coverage + failureStr
            notifStatusBtn?.setNotice("🔔 Shield capture is off", color: .secondaryLabelColor, interactive: false)
        }

        let needsRetry = status == .unavailable
        if !screenCaptureAuthorized {
            screenShieldBtn?.setActionLabel("Set Up Screen Recording…")
        } else if warmingUp {
            screenShieldBtn?.setActionLabel("Set Up Later")
        } else if initialStartPending {
            screenShieldBtn?.setActionLabel("Turn On Screen Shield")
        } else {
            screenShieldBtn?.setChecked(requested && !needsRetry, label: needsRetry ? "Retry Screen Shield" : "Screen Shield")
        }
        let canShowOriginal = screenCaptureAuthorized && (status == .ready || status == .partial) && controller.supportsOriginalView
        humanClearBtn?.toolTip = "Available on the built-in display of Apple Silicon Macs running macOS 27.0. Verify whole-display capture in the app you plan to use."
        humanClearBtn?.setChecked(
            stats.originalViewDisplayCount > 0, label: "See Original Text", enabled: canShowOriginal
        )
        let allowsExternalRuntime = SemanticPIIEngine.allowsExternalRuntime
        let aiLabel: String
        let aiHelp: String?
        if allowsExternalRuntime {
            switch stats.semanticModelState {
            case .loading: aiLabel = "AI Privacy Model (Loading…)"
            case .unavailable: aiLabel = "AI Privacy Model (Model Missing)"
            default: aiLabel = "AI Privacy Model"
            }
            aiHelp = initialStartPending ? "Turn on Screen Shield to configure the AI Privacy Model." : nil
        } else {
            aiLabel = "AI Privacy Model (Local Preview Only)"
            aiHelp = "Build Parachute from source to use the optional AI Privacy Model."
        }
        semanticModelBtn?.toolTip = aiHelp
        semanticModelBtn?.setAccessibilityHelp(aiHelp)
        semanticModelBtn?.setChecked(
            !initialStartPending && stats.semanticModelEnabled && stats.semanticModelState != .unavailable,
            label: aiLabel,
            enabled: allowsExternalRuntime && screenCaptureAuthorized && !initialStartPending && stats.semanticModelState != .unavailable
        )
        let rulesIssue = controller.customRulesIssue
        editRulesBtn?.setActionLabel(rulesIssue == nil ? "Edit Custom Rules…" : "Edit Custom Rules… (File Error)")
        editRulesBtn?.toolTip = rulesIssue
        editRulesBtn?.setAccessibilityHelp(rulesIssue)
        inspectorBtn?.setActionLabel("Audit Log…")
        quitBtn?.setActionLabel("Quit Parachute", color: .systemRed)
    }

    @objc private func toggleScreenShield() {
        checkForRevokedScreenCaptureAccess()
        guard screenCaptureAuthorized else {
            closeStatusPanel()
            screenRecordingSetup.show()
            return
        }
        if initialStartPending {
            if initialSetupTask == nil {
                customRulesEditor?.hide()
                beginInitialShieldSetup()
            } else {
                cancelInitialShieldSetup()
                refreshUI(stats: controller.stats)
            }
            return
        }
        let requested = startingShield || controller.effectiveScreenShieldTarget
        let needsRetry = controller.stats.coverageStatus(requested: requested, startFailed: shieldStartFailed) == .unavailable
        let target = needsRetry || !requested
        if target { customRulesEditor?.hide() }
        shieldStartFailed = false
        Task { @MainActor in
            await controller.setScreenShieldEnabled(target)
            shieldStartFailed = target && !controller.stats.isRunning
            if shieldStartFailed { checkForRevokedScreenCaptureAccess() }
            refreshUI(stats: controller.stats)
        }
    }

    @objc private func openNotificationSettings() {
        closeStatusPanel()
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openCustomRules() {
        guard rulesEditorNeedsStandby else {
            closeStatusPanel()
            showRulesEditor()
            return
        }
        guard let panel = statusPanel, let bounds = panel.contentView?.bounds else { return }

        let pausingInitialSetup = initialSetupTask != nil && !startingShield && !controller.effectiveScreenShieldTarget && !controller.stats.isRunning
        let confirmation = makeStatusPanelBackground(frame: bounds)
        let title = NSTextField(labelWithString: pausingInitialSetup ? "Edit custom rules before setup" : "Edit custom rules in Standby")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        let explanation = NSTextField(wrappingLabelWithString: pausingInitialSetup
            ? "Stop any screen sharing before editing. You can turn on Screen Shield afterward."
            : "Stop any screen sharing before editing. Standby turns off Screen Shield.")
        explanation.textColor = .secondaryLabelColor
        let proceed = PanelMenuRowButton(title: "", target: self, action: #selector(switchToStandbyAndEditRules))
        proceed.setActionLabel(pausingInitialSetup ? "Stop Setup and Edit" : "Switch to Standby and Edit", color: .controlAccentColor, indented: false)
        let cancel = PanelMenuRowButton(title: "", target: self, action: #selector(restoreStatusMenu))
        cancel.setActionLabel("Cancel", indented: false)

        let content = NSStackView(views: [title, explanation, proceed, cancel])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(16, after: explanation)
        content.translatesAutoresizingMaskIntoConstraints = false
        confirmation.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: confirmation.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: confirmation.trailingAnchor, constant: -16),
            content.centerYAnchor.constraint(equalTo: confirmation.centerYAnchor),
            explanation.widthAnchor.constraint(equalTo: content.widthAnchor),
            proceed.widthAnchor.constraint(equalTo: content.widthAnchor),
            proceed.heightAnchor.constraint(equalToConstant: 24),
            cancel.widthAnchor.constraint(equalTo: content.widthAnchor),
            cancel.heightAnchor.constraint(equalToConstant: 24)
        ])
        panel.contentView = confirmation
    }

    @objc private func restoreStatusMenu() {
        guard let panel = statusPanel, let statusMenuContent, panel.contentView !== statusMenuContent else { return }
        panel.contentView = statusMenuContent
    }

    @objc private func switchToStandbyAndEditRules() {
        closeStatusPanel()
        // Avoid flipping `stats.layer1Enabled` to false while initial setup has not started capture yet,
        // or the next `Turn On Screen Shield` call would launch `controller.start()` without Layer 1.
        let needsStop = startingShield || controller.effectiveScreenShieldTarget || controller.stats.isRunning
        cancelInitialShieldSetup()
        Task { @MainActor in
            if needsStop {
                await controller.setScreenShieldEnabled(false)
            }
            if rulesEditorNeedsStandby {
                openStatusPanel()
            } else {
                showRulesEditor()
            }
        }
    }

    private var rulesEditorNeedsStandby: Bool {
        initialSetupTask != nil || startingShield || controller.effectiveScreenShieldTarget || controller.stats.isRunning
    }

    private func showRulesEditor() {
        if customRulesEditor == nil {
            customRulesEditor = CustomRulesEditor { [weak self] in self?.controller.reloadCustomRules() }
        }
        customRulesEditor?.show()
    }

    @objc private func toggleHumanClear() {
        controller.setLayer2Enabled(!controller.stats.layer2Enabled)
    }

    @objc private func toggleSemanticModel() {
        controller.setSemanticModelEnabled(!controller.stats.semanticModelEnabled)
    }


    @objc private func openInspector() {
        closeStatusPanel()
        if inspectorWindow == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 680, height: 400),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            w.title = "Parachute — Audit Log"
            // AppKit NSWindow defaults `isReleasedWhenClosed = true`, which frees the
            // window on close and would leave `inspectorWindow` holding a dangling pointer.
            w.isReleasedWhenClosed = false
            w.sharingType = .none
            w.level = NSWindow.Level(rawValue: 160)
            w.center()

            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 680, height: 400))
            scroll.hasVerticalScroller = true
            scroll.autoresizingMask = [.width, .height]

            let tv = NSTextView(frame: scroll.bounds)
            tv.isEditable = false
            tv.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            tv.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
            tv.textColor = NSColor(calibratedRed: 0.88, green: 0.92, blue: 0.96, alpha: 1.0)
            tv.autoresizingMask = [.width]
            scroll.documentView = tv

            w.contentView = scroll
            inspectorWindow = w
            inspectorTextView = tv
        }
        controller.refreshCaptureExclusionFilter()
        inspectorWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshInspectorLogIfVisible()
    }

    private func refreshInspectorLogIfVisible() {
        guard let w = inspectorWindow, w.isVisible, let tv = inspectorTextView else { return }
        let snap = controller.auditLogger.snapshot()
        let header = "=== Parachute Audit Log (Rules: \(controller.detector.ruleCount)) ===\n\n"
        let lines = snap.events.map { e in
            "[\(logDateFormatter.string(from: e.timestamp))] [\(e.kind.rawValue)] \(e.summary)"
        }.joined(separator: "\n")
        tv.string = header + lines
    }

    @objc private func quitApp() {
        closeStatusPanel()
        NSApp.terminate(nil)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = ParachuteAppDelegate()
    app.delegate = delegate
    app.run()
}
