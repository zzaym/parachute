import AppKit
import CoreGraphics
import Foundation

public struct ShieldRect: Equatable, Sendable {
    public let id: String
    public let appKitRect: CGRect
    public let label: String
    public let kind: Kind

    public enum Kind: String, Sendable {
        case piiToken
        case blacklistedWindow
        case notificationZone
    }

    public init(id: String, appKitRect: CGRect, label: String, kind: Kind) {
        self.id = id
        self.appKitRect = appKitRect
        self.label = label
        self.kind = kind
    }
}

public struct WindowBlacklistRule: Sendable {
    public var appNames: Set<String>
    public var titleKeywords: [String]
    public var shieldNotificationCorner: Bool

    public static let `default` = WindowBlacklistRule(
        appNames: [
            "1Password",
            "Keychain Access",
            "Passwords",
            "Messages",
            "Bitwarden",
            "KeePassXC"
        ],
        titleKeywords: [
            ".env",
            "Password",
            "Private Browsing",
            "Incognito",
            "Secret",
            "API Keys"
        ],
        shieldNotificationCorner: false
    )

    public init(appNames: Set<String>, titleKeywords: [String], shieldNotificationCorner: Bool) {
        self.appNames = appNames
        self.titleKeywords = titleKeywords
        self.shieldNotificationCorner = shieldNotificationCorner
    }
}

/// Window Blackout Engine (< 1ms, thread-safe for T0 synchronous snapshots in `SCStream`):
/// - Skips Parachute's own windows (`kCGWindowOwnerPID == ownPID`) so internal UI never punches holes.
/// - Evaluates blacklisted windows across `0 <= layer < 150` (catches floating password-manager popovers).
/// - Only treats a higher non-blacklisted window as an occluder if opaque (`alpha >= 0.99`) and capturable.
/// - Preserves exposed strips down to 4pt and caps `subtractRects` fragments.
public final class WindowBlacklistEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var rule: WindowBlacklistRule
    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier

    public init(rule: WindowBlacklistRule = .default) {
        self.rule = rule
    }

    public func updateRule(_ newRule: WindowBlacklistRule) {
        lock.withLock { rule = newRule }
    }

    public func currentRule() -> WindowBlacklistRule {
        lock.withLock { rule }
    }

    public func computeShieldRects(primaryScreenSize: CGSize, excludedWindowIDs: Set<CGWindowID> = []) -> [ShieldRect] {
        let mapper = CoordinateMapper(
            primaryWidthPoints: primaryScreenSize.width, primaryHeightPoints: primaryScreenSize.height,
            imageWidthPixels: Int(primaryScreenSize.width), imageHeightPixels: Int(primaryScreenSize.height)
        )
        return computeShieldRects(
            mapper: mapper, displayBounds: CGRect(origin: .zero, size: primaryScreenSize),
            windowList: Self.onScreenWindows() ?? [], excludedWindowIDs: excludedWindowIDs
        )
    }

    static func onScreenWindows() -> [[String: Any]]? {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    }

    /// Each display's OCR sees only its portion of a spanning window. Cover both portions,
    /// including narrow slivers, without relying on either OCR pass to recognize a partial token.
    public static func spanningWindowPortion(
        _ window: CGRect, on display: CGRect, otherDisplays: [CGRect]
    ) -> CGRect? {
        let portion = window.intersection(display)
        guard !portion.isEmpty,
              otherDisplays.contains(where: { !window.intersection($0).isEmpty }) else { return nil }
        return portion
    }

    package func computeShieldRects(
        mapper: CoordinateMapper, displayBounds: CGRect, windowList: [[String: Any]],
        excludedWindowIDs: Set<CGWindowID>, otherDisplays: [CGRect] = [], applyBlacklist: Bool = true
    ) -> [ShieldRect] {
        let activeRule = applyBlacklist ? currentRule() : nil
        var results: [ShieldRect] = []

        if activeRule?.shieldNotificationCorner == true {
            let notifW: CGFloat = 380
            let notifH: CGFloat = 125
            let notifRect = CGRect(
                x: max(mapper.displayFrame.minX, mapper.displayFrame.maxX - notifW - 8),
                y: max(mapper.displayFrame.minY, mapper.displayFrame.maxY - 28 - notifH),
                width: notifW,
                height: notifH
            ).intersection(mapper.displayFrame)
            results.append(ShieldRect(
                id: "zone:notifications",
                appKitRect: notifRect,
                label: "[NOTIFICATIONS SHIELDED]",
                kind: .notificationZone
            ))
        }

        var higherOpaqueOccluders: [CGRect] = []

        for info in windowList {
            let ownerPID = (info[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if ownerPID == ownPID { continue }

            let windowNum = (info[kCGWindowNumber as String] as? Int) ?? 0
            if excludedWindowIDs.contains(CGWindowID(windowNum)) { continue }

            // Skip invisible helper windows (e.g. alpha == 0 panels owned by 1Password/Bitwarden),
            // system/desktop layers outside normal app windows, and capture-excluded windows.
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0 && layer < 150 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha >= 0.05 else { continue }
            let sharingState = (info[kCGWindowSharingState as String] as? Int) ?? 1

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgBounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let clamped = cgBounds.intersection(displayBounds)
            guard !clamped.isEmpty, cgBounds.width > 16 && cgBounds.height > 16 else { continue }

            if sharingState != 0,
               let portion = Self.spanningWindowPortion(cgBounds, on: displayBounds, otherDisplays: otherDisplays) {
                results.append(ShieldRect(
                    id: "spanning:\(windowNum)",
                    appKitRect: mapper.cgGlobalToAppKit(portion.insetBy(dx: -1, dy: -1).intersection(displayBounds)),
                    label: "[CROSS-DISPLAY WINDOW SHIELDED]",
                    kind: .blacklistedWindow
                ))
                continue
            }
            guard let activeRule else { continue }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let windowTitle = (info[kCGWindowName as String] as? String) ?? ""

            let matchedApp = activeRule.appNames.contains(ownerName)
            let matchedTitle = !windowTitle.isEmpty && activeRule.titleKeywords.contains { kw in
                windowTitle.localizedCaseInsensitiveContains(kw)
            }

            if matchedApp || matchedTitle {
                // Subtract before clipping so a narrow strip of a window spanning two displays is preserved.
                let exposedPieces = subtractRects(from: cgBounds, occluders: higherOpaqueOccluders)
                let label = matchedApp
                    ? "[SHIELDED APP: \(ownerName)]"
                    : "[SHIELDED WINDOW: \(ownerName)]"

                for (idx, piece) in exposedPieces.enumerated() where piece.width >= 4 && piece.height >= 4 {
                    let visiblePiece = piece.intersection(displayBounds)
                    guard !visiblePiece.isEmpty else { continue }
                    results.append(ShieldRect(
                        id: "win:\(windowNum):\(idx)",
                        appKitRect: mapper.cgGlobalToAppKit(visiblePiece),
                        label: label,
                        kind: .blacklistedWindow
                    ))
                }
            } else {
                // Only truly opaque, capturable standard/floating windows may occlude a blacklisted window underneath!
                if layer <= 3 && alpha >= 0.99 && sharingState != 0 && cgBounds.width > 40 && cgBounds.height > 40 {
                    higherOpaqueOccluders.append(cgBounds)
                }
            }
        }

        return results
    }

    private func subtractRects(from target: CGRect, occluders: [CGRect]) -> [CGRect] {
        var pieces = [target]
        for occ in occluders {
            var next: [CGRect] = []
            for p in pieces {
                let inter = p.intersection(occ)
                if inter.isNull || inter.isEmpty {
                    next.append(p)
                    continue
                }
                if inter.minY > p.minY {
                    next.append(CGRect(x: p.minX, y: p.minY, width: p.width, height: inter.minY - p.minY))
                }
                if inter.maxY < p.maxY {
                    next.append(CGRect(x: p.minX, y: inter.maxY, width: p.width, height: p.maxY - inter.maxY))
                }
                if inter.minX > p.minX {
                    next.append(CGRect(x: p.minX, y: inter.minY, width: inter.minX - p.minX, height: inter.height))
                }
                if inter.maxX < p.maxX {
                    next.append(CGRect(x: inter.maxX, y: inter.minY, width: p.maxX - inter.maxX, height: inter.height))
                }
            }
            pieces = next
            if pieces.isEmpty { break }
            // Cap fragment count with conservative bounding union
            if pieces.count > 64 {
                let conservative = pieces.reduce(CGRect.null) { $0.union($1) }
                pieces = conservative.isNull ? [] : [conservative]
            }
        }
        return pieces
    }
}
