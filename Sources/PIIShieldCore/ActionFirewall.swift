import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

public struct BlockedActionInfo: Sendable {
    public let timestamp: Date
    public let sourcePID: pid_t
    public let sourceAppName: String
    public let targetAppName: String
    public let targetRole: String
    public let targetLabel: String
    public let matchedRule: String
    public let location: CGPoint
    public let isRightClick: Bool
}

public struct ActionFirewallPolicy: Sendable {
    public var highRiskButtonKeywords: [String]
    public var dangerousShellSnippets: [String]
    public var terminalAppNames: Set<String>
    public var allowedSourcePIDs: Set<pid_t>
    public var showApprovalDialog: Bool

    public static let `default` = ActionFirewallPolicy(
        highRiskButtonKeywords: [
            "delete", "remove", "destroy", "drop", "erase", "format", "purge",
            "send", "transfer", "wire", "pay", "purchase", "checkout",
            "confirm", "submit", "publish", "merge", "deploy", "revoke"
        ],
        dangerousShellSnippets: [
            "rm -rf", "rm -fr", "drop table", "drop database",
            "git push --force", "git push -f", "mkfs", "dd if=",
            "curl ", "sudo ", "chmod 777"
        ],
        terminalAppNames: [
            "Terminal", "iTerm2", "Ghostty", "Warp", "Alacritty", "kitty", "WezTerm",
            "Code", "Electron", "Cursor", "Antigravity"
        ],
        allowedSourcePIDs: [],
        showApprovalDialog: true
    )

    public init(
        highRiskButtonKeywords: [String],
        dangerousShellSnippets: [String],
        terminalAppNames: Set<String>,
        allowedSourcePIDs: Set<pid_t>,
        showApprovalDialog: Bool
    ) {
        self.highRiskButtonKeywords = highRiskButtonKeywords
        self.dangerousShellSnippets = dangerousShellSnippets
        self.terminalAppNames = terminalAppNames
        self.allowedSourcePIDs = allowedSourcePIDs
        self.showApprovalDialog = showApprovalDialog
    }
}

/// Synchronous HID Action Firewall (`CGEventTap`) for synthetic clicks, dangerous terminal commands, and UI self-protection.
/// Physical hardware events (`srcPID == 0`) return immediately with zero Accessibility IPC.
public final class ActionFirewall: @unchecked Sendable {
    public var onBlockedAction: ((BlockedActionInfo) -> Void)?
    public var onAllowedOnce: ((BlockedActionInfo) -> Void)?
    public var onDebugClickObserved: ((pid_t, Int64, CGPoint, String, String, String) -> Void)?

    private let lock = NSLock()
    private var policy: ActionFirewallPolicy
    private var compiledASCIIRegex: NSRegularExpression?
    private var nonASCIIKeywords: [String] = []
    private var isEnabled: Bool = true
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapExitSemaphore: DispatchSemaphore?

    private var cachedFrontmostAppName: String = ""
    private var cachedFrontmostPID: pid_t = 0
    private var isApprovalPanelVisible: Bool = false
    private var cachedDangerousPasteRule: String? = nil
    private var clickThroughWindowIDs: Set<CGWindowID> = []
    private var swallowNextLeftUp: Bool = false
    private var swallowNextRightUp: Bool = false

    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    private let replayMagicUserData: Int64 = Int64.random(in: 0x1000_0000...0x7FFF_FFFF)

    private var syntheticKeyBuffer: String = ""
    private var lastKeyUptime: TimeInterval = 0

    // MainActor-only approval modal handle
    private var activeApprovalWindow: NSWindow?
    private static var approvalHandlerKey: UInt8 = 0

    public var isTapRunning: Bool {
        lock.withLock { eventTap != nil }
    }

    public init(policy: ActionFirewallPolicy = .default) {
        self.policy = policy
        rebuildCompiledMatchers(for: policy)
    }

    deinit {
        stop()
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock { isEnabled = enabled }
    }

    public func updatePolicy(_ newPolicy: ActionFirewallPolicy) {
        lock.withLock {
            policy = newPolicy
            rebuildCompiledMatchers(for: newPolicy)
        }
    }

    public func updateFrontmostApp(name: String, pid: pid_t) {
        lock.withLock {
            cachedFrontmostAppName = name
            cachedFrontmostPID = pid
        }
    }

    /// Evaluates clipboard text safely on MainActor (whenever `NSPasteboard.changeCount` updates) and stores ONLY
    /// the matched dangerous shell rule name — NEVER retains raw clipboard contents!
    public func updateClipboardTextForDangerCheck(_ text: String?) {
        let snippets = lock.withLock { policy.dangerousShellSnippets }
        let matched: String?
        if let text, !text.isEmpty {
            let normalized = Self.normalizeShellCommand(text)
            matched = snippets.first(where: { normalized.contains($0) })
        } else {
            matched = nil
        }
        lock.withLock { cachedDangerousPasteRule = matched }
    }

    /// Registers click-through overlay `CGWindowID`s so WindowServer hit-testing skips them
    /// while still blocking synthetic clicks targeting interactive UI (Approval Panel, Audit Log, Menu Bar).
    public func updateClickThroughWindowIDs(_ ids: Set<CGWindowID>) {
        lock.withLock { clickThroughWindowIDs = ids }
    }

    public func start() throws {
        guard AXIsProcessTrusted() else {
            throw NSError(domain: "PIIShield.ActionFirewall", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Accessibility permission required for Action Firewall."
            ])
        }
        if lock.withLock({ eventTap != nil }) { return }

        if Thread.isMainThread, let app = NSWorkspace.shared.frontmostApplication {
            updateFrontmostApp(name: app.localizedName ?? "", pid: app.processIdentifier)
        }

        let startSem = DispatchSemaphore(value: 0)
        let exitSem = DispatchSemaphore(value: 0)
        var startError: Error?

        lock.withLock { self.tapExitSemaphore = exitSem }

        let thread = Thread { [weak self] in
            defer { exitSem.signal() }
            guard let self else {
                startSem.signal()
                return
            }

            let mask: CGEventMask =
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.leftMouseUp.rawValue) |
                (1 << CGEventType.rightMouseDown.rawValue) |
                (1 << CGEventType.rightMouseUp.rawValue) |
                (1 << CGEventType.keyDown.rawValue)

            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let firewall = Unmanaged<ActionFirewall>.fromOpaque(userInfo).takeUnretainedValue()
                return firewall.handleEvent(proxy: proxy, type: type, event: event)
            }

            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: refcon
            ) else {
                startError = NSError(domain: "PIIShield.ActionFirewall", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "CGEvent.tapCreate failed — check Accessibility permission."
                ])
                startSem.signal()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            self.lock.withLock {
                self.eventTap = tap
                self.runLoopSource = source
                self.tapRunLoop = rl
            }

            startSem.signal()
            CFRunLoopRun()

            // Clean tap teardown inside tapThread before releasing exitSem to prevent dangling pointer access.
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(rl, source, .commonModes)
            CFMachPortInvalidate(tap)
        }
        thread.name = "piishield.actionfirewall.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        startSem.wait()

        if let err = startError {
            _ = exitSem.wait(timeout: .now() + 0.5)
            lock.withLock { self.tapExitSemaphore = nil }
            throw err
        }
    }

    public func stop() {
        let (tap, rl, exitSem): (CFMachPort?, CFRunLoop?, DispatchSemaphore?) = lock.withLock {
            let t = eventTap
            let r = tapRunLoop
            let e = tapExitSemaphore
            eventTap = nil
            runLoopSource = nil
            tapRunLoop = nil
            tapExitSemaphore = nil
            return (t, r, e)
        }

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
        // Wait for tapThread to finish invalidating CFMachPort so `Unmanaged.passUnretained(self)` remains valid.
        if let exitSem {
            _ = exitSem.wait(timeout: .now() + 1.0)
        }
    }

    private func rebuildCompiledMatchers(for pol: ActionFirewallPolicy) {
        let asciiWords = pol.highRiskButtonKeywords
            .filter { $0.allSatisfy({ $0.isASCII }) }
            .map { NSRegularExpression.escapedPattern(for: $0.lowercased()) }
        if !asciiWords.isEmpty {
            let pattern = "\\b(?:" + asciiWords.joined(separator: "|") + ")\\b"
            compiledASCIIRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        } else {
            compiledASCIIRegex = nil
        }
        nonASCIIKeywords = pol.highRiskButtonKeywords
            .filter { !$0.allSatisfy({ $0.isASCII }) }
            .map { $0.lowercased() }
    }

    private func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ eventTap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let (active, currentPolicy, asciiRegex, cjkKeywords, frontAppName, frontPID, approvalVisible, dangerousPasteRule, ignoredOverlayIDs): (Bool, ActionFirewallPolicy, NSRegularExpression?, [String], String, pid_t, Bool, String?, Set<CGWindowID>) = lock.withLock {
            (isEnabled, policy, compiledASCIIRegex, nonASCIIKeywords, cachedFrontmostAppName, cachedFrontmostPID, isApprovalPanelVisible, cachedDangerousPasteRule, clickThroughWindowIDs)
        }
        guard active else { return Unmanaged.passUnretained(event) }

        // Always allow our own explicitly replayed post-approval events
        if event.getIntegerValueField(.eventSourceUserData) == replayMagicUserData {
            return Unmanaged.passUnretained(event)
        }

        let srcPID = pid_t(event.getIntegerValueField(.eventSourceUnixProcessID))
        let srcState = event.getIntegerValueField(.eventSourceStateID)

        // Skip Accessibility IPC completely on physical hardware events (`srcPID == 0`)
        if srcPID == 0 {
            return Unmanaged.passUnretained(event)
        }
        if currentPolicy.allowedSourcePIDs.contains(srcPID) {
            return Unmanaged.passUnretained(event)
        }

        // Swallow paired synthetic mouseUp if its mouseDown was blocked
        if type == .leftMouseUp {
            if swallowNextLeftUp {
                swallowNextLeftUp = false
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        if type == .rightMouseUp {
            if swallowNextRightUp {
                swallowNextRightUp = false
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // Synthetic Mouse Click inspection
        if type == .leftMouseDown || type == .rightMouseDown {
            let loc = event.location

            // Check WindowServer front-to-back hit-test first (<0.1ms, never deadlocks on ownPID via AX IPC)
            // while skipping click-through overlay windows.
            let ownHit = hitTestOwnInteractiveWindow(at: loc, ignoredWindowIDs: ignoredOverlayIDs)
            if ownHit.isOwn {
                if type == .leftMouseDown { swallowNextLeftUp = true } else { swallowNextRightUp = true }
                let label = ownHit.title.isEmpty ? "PIIShield UI" : ownHit.title
                onDebugClickObserved?(srcPID, srcState, loc, "PIIShield", "SelfWindow", label)
                let info = BlockedActionInfo(
                    timestamp: Date(),
                    sourcePID: srcPID,
                    sourceAppName: Self.processName(for: srcPID),
                    targetAppName: "PIIShield",
                    targetRole: "SelfWindow",
                    targetLabel: label,
                    matchedRule: "self-protection:anti-tamper",
                    location: loc,
                    isRightClick: type == .rightMouseDown
                )
                onBlockedAction?(info)
                return nil
            }

            let target = inspectAXTarget(at: loc)
            onDebugClickObserved?(srcPID, srcState, loc, target.app, target.role, target.displayLabel)

            // Second-line AX PID check in case of transient window/menu states
            if target.pid == ownPID {
                if type == .leftMouseDown { swallowNextLeftUp = true } else { swallowNextRightUp = true }
                let info = BlockedActionInfo(
                    timestamp: Date(),
                    sourcePID: srcPID,
                    sourceAppName: Self.processName(for: srcPID),
                    targetAppName: "PIIShield",
                    targetRole: target.role,
                    targetLabel: target.displayLabel.isEmpty ? "PIIShield UI" : target.displayLabel,
                    matchedRule: "self-protection:anti-tamper",
                    location: loc,
                    isRightClick: type == .rightMouseDown
                )
                onBlockedAction?(info)
                return nil
            }

            if let matched = matchHighRiskLabels(target.candidateLabels, asciiRegex: asciiRegex, cjkKeywords: cjkKeywords) {
                if type == .leftMouseDown { swallowNextLeftUp = true } else { swallowNextRightUp = true }
                let info = BlockedActionInfo(
                    timestamp: Date(),
                    sourcePID: srcPID,
                    sourceAppName: Self.processName(for: srcPID),
                    targetAppName: target.app,
                    targetRole: target.role,
                    targetLabel: target.displayLabel,
                    matchedRule: matched,
                    location: loc,
                    isRightClick: type == .rightMouseDown
                )
                onBlockedAction?(info)
                if currentPolicy.showApprovalDialog {
                    DispatchQueue.main.async { [weak self] in
                        self?.presentApprovalPanel(for: info)
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // Synthetic keystroke inspection (self-protection, dangerous terminal commands, Cmd+V paste guard)
        if type == .keyDown {
            // Block synthetic keys (`Cmd+Q`, `Tab+Space`, `Return`, `Esc`) while PIIShield owns focus
            // or while the approval modal is visible, preventing keyboard-driven self-approval or quit.
            if frontPID == ownPID || approvalVisible {
                let info = BlockedActionInfo(
                    timestamp: Date(),
                    sourcePID: srcPID,
                    sourceAppName: Self.processName(for: srcPID),
                    targetAppName: "PIIShield",
                    targetRole: "SelfKeyDown",
                    targetLabel: "PIIShield UI",
                    matchedRule: "self-protection:anti-tamper-key",
                    location: .zero,
                    isRightClick: false
                )
                onBlockedAction?(info)
                return nil
            }

            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastKeyUptime > 20.0 { syntheticKeyBuffer = "" }
            lastKeyUptime = now

            // Block synthetic Cmd+V paste into a terminal if clipboard carries a dangerous shell command
            if flags.contains(.maskCommand) && keyCode == 9 && currentPolicy.terminalAppNames.contains(frontAppName),
               let matchedPaste = dangerousPasteRule {
                let info = BlockedActionInfo(
                    timestamp: Date(),
                    sourcePID: srcPID,
                    sourceAppName: Self.processName(for: srcPID),
                    targetAppName: frontAppName,
                    targetRole: "AXTerminalPaste",
                    targetLabel: "[redacted paste matching '\(matchedPaste)']",
                    matchedRule: "shell-paste:\(matchedPaste)",
                    location: .zero,
                    isRightClick: false
                )
                onBlockedAction?(info)
                return nil
            }

            // Enter / KP Enter / Ctrl+M (46) / Ctrl+J (38)
            let isTerminalExecute = (keyCode == 36 || keyCode == 76)
                || (flags.contains(.maskControl) && (keyCode == 46 || keyCode == 38))

            if isTerminalExecute {
                let rawBuf = syntheticKeyBuffer
                syntheticKeyBuffer = ""
                if currentPolicy.terminalAppNames.contains(frontAppName) {
                    let normalized = Self.normalizeShellCommand(rawBuf)
                    if let matched = currentPolicy.dangerousShellSnippets.first(where: { normalized.contains($0) }) {
                        let info = BlockedActionInfo(
                            timestamp: Date(),
                            sourcePID: srcPID,
                            sourceAppName: Self.processName(for: srcPID),
                            targetAppName: frontAppName,
                            targetRole: "AXTerminalReturn",
                            // Never store raw shell buffer (may contain credentials/tokens) in AuditLogger
                            targetLabel: "[redacted command matching '\(matched)']",
                            matchedRule: "shell:\(matched)",
                            location: .zero,
                            isRightClick: false
                        )
                        onBlockedAction?(info)
                        return nil
                    }
                }
            } else if keyCode == 51 { // Backspace
                if !syntheticKeyBuffer.isEmpty { syntheticKeyBuffer.removeLast() }
            } else if !flags.contains(.maskCommand) && !flags.contains(.maskControl),
                      let chars = unicodeString(from: event) {
                syntheticKeyBuffer.append(chars)
                if syntheticKeyBuffer.count > 240 {
                    syntheticKeyBuffer = String(syntheticKeyBuffer.suffix(240))
                }
            }
        }

        return Unmanaged.passUnretained(event)
    }

    private func matchHighRiskLabels(_ labels: [String], asciiRegex: NSRegularExpression?, cjkKeywords: [String]) -> String? {
        for raw in labels where !raw.isEmpty {
            if let regex = asciiRegex {
                let ns = NSRange(raw.startIndex..<raw.endIndex, in: raw)
                if let m = regex.firstMatch(in: raw, range: ns),
                   let r = Range(m.range, in: raw) {
                    return "button:\(raw[r].lowercased())"
                }
            }
            let lower = raw.lowercased()
            for kw in cjkKeywords where lower.contains(kw) {
                return "button:\(kw)"
            }
        }
        return nil
    }

    private struct AXTargetInfo {
        let pid: pid_t
        let app: String
        let role: String
        let candidateLabels: [String]
        var displayLabel: String {
            candidateLabels.first ?? ""
        }
    }

    private func hitTestOwnInteractiveWindow(at pointCG: CGPoint, ignoredWindowIDs: Set<CGWindowID>) -> (isOwn: Bool, title: String) {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return (false, "")
        }
        for w in infoList {
            guard let widNum = w[kCGWindowNumber as String] as? UInt32 else { continue }
            let wid = CGWindowID(widNum)
            if ignoredWindowIDs.contains(wid) { continue }

            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }

            let ownerName = (w[kCGWindowOwnerName as String] as? String) ?? ""
            if ownerName == "Window Server"
                || ownerName == "WindowManager"
                || ownerName == "ControlCenter"
                || ownerName == "Dock"
                || ownerName == "SystemUIServer" {
                continue
            }

            guard let boundsDict = w[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  !bounds.isEmpty,
                  bounds.contains(pointCG) else {
                continue
            }

            let pid = pid_t((w[kCGWindowOwnerPID as String] as? Int32) ?? 0)
            let title = (w[kCGWindowName as String] as? String) ?? ""
            return (pid == ownPID, title)
        }
        return (false, "")
    }

    private func inspectAXTarget(at point: CGPoint) -> AXTargetInfo {
        let systemWide = AXUIElementCreateSystemWide()
        // Enforce 50ms timeout so unresponsive apps cannot stall CGEventTap (default is 6s)
        AXUIElementSetMessagingTimeout(systemWide, 0.05)

        var elemRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &elemRef)
        guard err == .success, let elem = elemRef else {
            return AXTargetInfo(pid: 0, app: "Unknown", role: "Unknown", candidateLabels: [])
        }
        AXUIElementSetMessagingTimeout(elem, 0.05)

        var pid: pid_t = 0
        AXUIElementGetPid(elem, &pid)
        let appName = Self.processName(for: pid)
        let role = copyAXString(elem, kAXRoleAttribute) ?? "Unknown"

        // Collect each attribute independently so long descriptions never push out parent button titles
        var labels: [String] = []
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute] {
            if let s = copyAXString(elem, attr), !s.isEmpty {
                labels.append(String(s.prefix(160)))
            }
        }

        if labels.isEmpty || role == "AXStaticText" || role == "AXImage" {
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(elem, kAXParentAttribute as CFString, &parentRef) == .success,
               let parent = parentRef,
               CFGetTypeID(parent) == AXUIElementGetTypeID() {
                let parentElem = parent as! AXUIElement
                AXUIElementSetMessagingTimeout(parentElem, 0.05)
                for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    if let s = copyAXString(parentElem, attr), !s.isEmpty {
                        labels.append(String(s.prefix(160)))
                    }
                }
            }
        }

        return AXTargetInfo(pid: pid, app: appName, role: role, candidateLabels: labels)
    }

    private func copyAXString(_ elem: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &val) == .success,
              let str = val as? String else {
            return nil
        }
        return str.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Thread-safe POSIX process name lookup via libproc (safe on the `CGEventTap` thread).
    private static func processName(for pid: pid_t) -> String {
        guard pid > 0 else { return "HardwareHID" }
        var buf = [CChar](repeating: 0, count: 256)
        let len = proc_name(pid, &buf, UInt32(buf.count))
        if len > 0 {
            return String(cString: buf)
        }
        return "pid:\(pid)"
    }

    private static func normalizeShellCommand(_ raw: String) -> String {
        // Collapse repeated whitespace and strip backslashes/quotes used to evade literal snippet checks
        let stripped = raw
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
            .lowercased()
        return stripped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func unicodeString(from event: CGEvent) -> String? {
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }

    @MainActor
    private func presentApprovalPanel(for info: BlockedActionInfo) {
        activeApprovalWindow?.orderOut(nil)
        activeApprovalWindow = nil

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 228),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "PIIShield Action Firewall — Blocked Synthetic Click"
        // Float above Layer 2 (151) for human eyes and exclude from ScreenCaptureKit (`sharingType = .none`).
        // Do not set `isFloatingPanel = true`, which resets `level` back to 3.
        panel.level = NSWindow.Level(rawValue: 165)
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.center()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 450, height: 228))

        let title = NSTextField(labelWithString: "High-Risk Synthetic Action Intercepted")
        title.font = NSFont.boldSystemFont(ofSize: 15)
        title.textColor = .systemRed
        title.frame = NSRect(x: 20, y: 186, width: 410, height: 24)
        content.addSubview(title)

        let details = """
        Source Agent : \(info.sourceAppName) (PID \(info.sourcePID))
        Target App   : \(info.targetAppName)
        Target UI    : [\(info.targetRole)] "\(info.targetLabel)"
        Matched Rule : \(info.matchedRule)
        (Physical click required — AI clicks on this panel are blocked)
        """
        let body = NSTextField(wrappingLabelWithString: details)
        body.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        body.frame = NSRect(x: 20, y: 66, width: 410, height: 110)
        content.addSubview(body)

        let denyBtn = NSButton(title: "Keep Blocked (Deny)", target: nil, action: nil)
        denyBtn.bezelStyle = .rounded
        denyBtn.keyEquivalent = "\u{1b}"
        denyBtn.frame = NSRect(x: 180, y: 20, width: 145, height: 32)

        let allowBtn = NSButton(title: "Allow Once", target: nil, action: nil)
        allowBtn.bezelStyle = .rounded
        allowBtn.frame = NSRect(x: 332, y: 20, width: 98, height: 32)

        let handler = ApprovalActionHandler(
            onDeny: { [weak self, weak panel] in
                panel?.orderOut(nil)
                self?.activeApprovalWindow = nil
                self?.lock.withLock { self?.isApprovalPanelVisible = false }
            },
            onAllow: { [weak self, weak panel] in
                panel?.orderOut(nil)
                self?.activeApprovalWindow = nil
                self?.lock.withLock { self?.isApprovalPanelVisible = false }
                self?.replayClickOnce(info: info)
            }
        )
        objc_setAssociatedObject(panel, &Self.approvalHandlerKey, handler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        denyBtn.target = handler
        denyBtn.action = #selector(ApprovalActionHandler.deny)
        allowBtn.target = handler
        allowBtn.action = #selector(ApprovalActionHandler.allow)

        content.addSubview(denyBtn)
        content.addSubview(allowBtn)
        panel.contentView = content
        panel.makeKeyAndOrderFront(nil)
        activeApprovalWindow = panel
        lock.withLock { isApprovalPanelVisible = true }
    }

    private func replayClickOnce(info: BlockedActionInfo) {
        onAllowedOnce?(info)
        let downType: CGEventType = info.isRightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = info.isRightClick ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = info.isRightClick ? .right : .left

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { [replayMagicUserData] in
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: info.location, mouseButton: btn),
               let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: info.location, mouseButton: btn) {
                down.setIntegerValueField(.eventSourceUserData, value: replayMagicUserData)
                up.setIntegerValueField(.eventSourceUserData, value: replayMagicUserData)
                down.post(tap: .cgSessionEventTap)
                up.post(tap: .cgSessionEventTap)
            }
        }
    }
}

private final class ApprovalActionHandler: NSObject {
    let onDeny: () -> Void
    let onAllow: () -> Void
    init(onDeny: @escaping () -> Void, onAllow: @escaping () -> Void) {
        self.onDeny = onDeny
        self.onAllow = onAllow
    }
    @objc func deny() { onDeny() }
    @objc func allow() { onAllow() }
}
