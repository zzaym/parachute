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
/// - Skips PIIShield's own windows (`kCGWindowOwnerPID == ownPID`) so internal UI never punches holes.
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
        let activeRule = currentRule()
        var results: [ShieldRect] = []

        if activeRule.shieldNotificationCorner {
            let notifW: CGFloat = 380
            let notifH: CGFloat = 125
            let notifRect = CGRect(
                x: max(0, primaryScreenSize.width - notifW - 8),
                y: max(0, primaryScreenSize.height - 28 - notifH),
                width: notifW,
                height: notifH
            )
            results.append(ShieldRect(
                id: "zone:notifications",
                appKitRect: notifRect,
                label: "[NOTIFICATIONS SHIELDED]",
                kind: .notificationZone
            ))
        }

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return results
        }

        let screenCG = CGRect(origin: .zero, size: primaryScreenSize)
        var higherOpaqueOccluders: [CGRect] = []

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0 && layer < 150 else { continue }
            let ownerPID = (info[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if ownerPID == ownPID { continue }

            let windowNum = (info[kCGWindowNumber as String] as? Int) ?? 0
            if excludedWindowIDs.contains(CGWindowID(windowNum)) { continue }

            // Skip invisible helper windows (e.g. alpha == 0 panels owned by 1Password/Bitwarden)
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha < 0.05 { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgBounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let clamped = cgBounds.intersection(screenCG)
            guard !clamped.isEmpty && clamped.width > 16 && clamped.height > 16 else { continue }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let windowTitle = (info[kCGWindowName as String] as? String) ?? ""

            let matchedApp = activeRule.appNames.contains(ownerName)
            let matchedTitle = !windowTitle.isEmpty && activeRule.titleKeywords.contains { kw in
                windowTitle.localizedCaseInsensitiveContains(kw)
            }

            if matchedApp || matchedTitle {
                let exposedPieces = subtractRects(from: clamped, occluders: higherOpaqueOccluders)
                let label = matchedApp
                    ? "[SHIELDED APP: \(ownerName)]"
                    : "[SHIELDED WINDOW: \(ownerName)]"

                for (idx, piece) in exposedPieces.enumerated() where piece.width >= 4 && piece.height >= 4 {
                    let appKitRect = CGRect(
                        x: piece.origin.x,
                        y: primaryScreenSize.height - piece.origin.y - piece.size.height,
                        width: piece.size.width,
                        height: piece.size.height
                    )
                    results.append(ShieldRect(
                        id: "win:\(windowNum):\(idx)",
                        appKitRect: appKitRect,
                        label: label,
                        kind: .blacklistedWindow
                    ))
                }
            } else {
                // Only truly opaque, capturable standard/floating windows may occlude a blacklisted window underneath!
                let sharingState = (info[kCGWindowSharingState as String] as? Int) ?? 1
                if layer <= 3 && alpha >= 0.99 && sharingState != 0 && clamped.width > 40 && clamped.height > 40 {
                    higherOpaqueOccluders.append(clamped)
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
