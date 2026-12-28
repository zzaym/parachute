import CoreGraphics
import Foundation

/// Zero-quality-loss anti-spinner cooldown tracker.
///
/// Problem: Continuous small UI animations (e.g. IDE/chat loading spinners, blinking carets, hover glows)
/// trigger real GPU pixel changes every frame inside a tiny localized area without changing any text,
/// burning ~15–20% CPU running `.accurate` Vision OCR at ~10Hz on unchanged text.
///
/// Solution: If 2+ consecutive scans of the SAME quantized small dirty region (`<= 130x90 pt`) produce
/// the EXACT same OCR text hash (0 characters changed), smoothly escalate cooldown:
/// `80ms -> 250ms -> 450ms`.
///
/// Zero-quality-loss invariants (instant 0ms reset back to `80ms`):
/// 1. ANY dirty pixel outside the backed-off small region resets immediately.
/// 2. Dirty union growing larger than the spinner threshold resets immediately.
/// 3. Even 1 single character changing in extracted text (e.g. typing next to a blinking cursor) resets immediately.
/// 4. Any full sweep resets immediately.
public struct SpinnerBackoffTracker: Sendable {
    public let baseCooldown: TimeInterval
    public let tier1Cooldown: TimeInterval
    public let tier2Cooldown: TimeInterval
    public let maxSpinnerWidthPx: CGFloat
    public let maxSpinnerHeightPx: CGFloat
    public let quantizeStepPx: CGFloat

    private var lastRegionKey: String?
    private var lastTextHash: UInt64 = 0
    private var consecutiveIdenticalCount: Int = 0
    private var backedOffRegionPx: CGRect?

    public init(
        baseCooldown: TimeInterval = 0.08,
        tier1Cooldown: TimeInterval = 0.25,
        tier2Cooldown: TimeInterval = 0.45,
        maxSpinnerWidthPx: CGFloat = 260,
        maxSpinnerHeightPx: CGFloat = 180,
        quantizeStepPx: CGFloat = 64
    ) {
        self.baseCooldown = baseCooldown
        self.tier1Cooldown = tier1Cooldown
        self.tier2Cooldown = tier2Cooldown
        self.maxSpinnerWidthPx = maxSpinnerWidthPx
        self.maxSpinnerHeightPx = maxSpinnerHeightPx
        self.quantizeStepPx = quantizeStepPx
    }

    public mutating func reset() {
        lastRegionKey = nil
        lastTextHash = 0
        consecutiveIdenticalCount = 0
        backedOffRegionPx = nil
    }

    /// Returns the pacing cooldown to enforce before starting the next incremental OCR pass.
    /// Immediately resets to `baseCooldown` if dirty pixels expand or appear outside the animated region.
    public mutating func effectiveCooldown(forDirtyRects dirtyRects: [CGRect], isFullSweep: Bool) -> TimeInterval {
        if isFullSweep {
            reset()
            return baseCooldown
        }
        guard let unionRect = Self.union(of: dirtyRects) else {
            return baseCooldown
        }
        guard let activeRegion = backedOffRegionPx else {
            return baseCooldown
        }
        let withinSmallBounds = unionRect.width <= maxSpinnerWidthPx && unionRect.height <= maxSpinnerHeightPx
        let withinBackedOffZone = activeRegion.insetBy(dx: -quantizeStepPx, dy: -quantizeStepPx).contains(unionRect)
        if withinSmallBounds && withinBackedOffZone {
            return currentTierCooldown()
        }
        // Activity moved outside the spinner or grew into real typing/scrolling -> instant 0ms reset!
        reset()
        return baseCooldown
    }

    /// Updates backoff state after an incremental scan finishes with its extracted lines.
    @discardableResult
    public mutating func recordScan(dirtyRects: [CGRect], isFullSweep: Bool, extractedLines: [String]) -> TimeInterval {
        if isFullSweep {
            reset()
            return baseCooldown
        }
        guard let unionRect = Self.union(of: dirtyRects),
              unionRect.width <= maxSpinnerWidthPx,
              unionRect.height <= maxSpinnerHeightPx else {
            reset()
            return baseCooldown
        }

        let key = quantizedKey(for: unionRect)
        let hash = Self.fnv1a64(extractedLines)

        if key == lastRegionKey && hash == lastTextHash {
            consecutiveIdenticalCount = min(100, consecutiveIdenticalCount + 1)
            backedOffRegionPx = (backedOffRegionPx ?? unionRect).union(unionRect)
        } else {
            lastRegionKey = key
            lastTextHash = hash
            consecutiveIdenticalCount = 1
            backedOffRegionPx = nil
        }
        return currentTierCooldown()
    }

    private func currentTierCooldown() -> TimeInterval {
        if consecutiveIdenticalCount >= 4 { return tier2Cooldown }
        if consecutiveIdenticalCount >= 2 { return tier1Cooldown }
        return baseCooldown
    }

    private func quantizedKey(for r: CGRect) -> String {
        let q = max(1, quantizeStepPx)
        let qx = Int((r.origin.x / q).rounded(.down))
        let qy = Int((r.origin.y / q).rounded(.down))
        let qw = Int((r.width / q).rounded(.up))
        let qh = Int((r.height / q).rounded(.up))
        return "\(qx),\(qy),\(qw),\(qh)"
    }

    private static func union(of rects: [CGRect]) -> CGRect? {
        var u = CGRect.null
        for r in rects where !r.isNull && !r.isEmpty {
            u = u.union(r)
        }
        return (u.isNull || u.isEmpty) ? nil : u
    }

    private static func fnv1a64(_ lines: [String]) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for line in lines {
            for b in line.utf8 {
                hash ^= UInt64(b)
                hash = hash &* 1099511628211
            }
            hash ^= 0x0A
            hash = hash &* 1099511628211
        }
        return hash
    }
}
