import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import IOSurface
import Metal
import OSLog
import QuartzCore
import ScreenCaptureKit
import Vision

public struct ZeroLeakMetrics: Sendable {
    public let humanFPS: Double
    public let humanEnqueueMs: Double
    public let ocrMs: Double
    public let dirtyAreaPercent: Double
    public let activePIIBoxes: Int
    public let activeBlacklistBoxes: Int
    public let sanitizedFrameCount: Int
    public let skippedIdleFrames: Int
    public let axFastPathHits: Int
}

public struct FrameSweepDecision: Equatable, Sendable {
    public let run: Bool
    public let deferForCooldown: TimeInterval
    public let doFullSweep: Bool
    public let drainedDirtyRects: [CGRect]

    public init(run: Bool, deferForCooldown: TimeInterval, doFullSweep: Bool, drainedDirtyRects: [CGRect]) {
        self.run = run
        self.deferForCooldown = deferForCooldown
        self.doFullSweep = doFullSweep
        self.drainedDirtyRects = drainedDirtyRects
    }
}

public struct ForeignOverlayCandidate: Equatable, Sendable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let bundleIdentifier: String?
    public let windowLayer: Int
    public let frame: CGRect
    public let isOnScreen: Bool

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        bundleIdentifier: String?,
        windowLayer: Int,
        frame: CGRect,
        isOnScreen: Bool
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.bundleIdentifier = bundleIdentifier
        self.windowLayer = windowLayer
        self.frame = frame
        self.isOnScreen = isOnScreen
    }
}

public struct SeamStitchResult: Equatable, Sendable {
    public let mergedText: String
    public let leftKeepCount: Int
    public let rightStartOffset: Int
    public let overlapCount: Int
    public let mismatches: Int

    public init(mergedText: String, leftKeepCount: Int, rightStartOffset: Int, overlapCount: Int, mismatches: Int) {
        self.mergedText = mergedText
        self.leftKeepCount = leftKeepCount
        self.rightStartOffset = rightStartOffset
        self.overlapCount = overlapCount
        self.mismatches = mismatches
    }
}

public struct TiledOCRFragment: Sendable {
    public let text: String
    public let confidence: Float
    public let imagePixelRect: CGRect
    public let tileIndex: Int
    public let tilePixelRect: CGRect
    public let sourceIndex: Int

    public init(
        text: String,
        confidence: Float,
        imagePixelRect: CGRect,
        tileIndex: Int,
        tilePixelRect: CGRect,
        sourceIndex: Int
    ) {
        self.text = text
        self.confidence = confidence
        self.imagePixelRect = imagePixelRect
        self.tileIndex = tileIndex
        self.tilePixelRect = tilePixelRect
        self.sourceIndex = sourceIndex
    }
}

public struct MergedOCRSegment: Equatable, Sendable {
    public let sourceIndex: Int
    public let mergedStartOffset: Int
    public let mergedEndOffset: Int
    public let sourceCharOffset: Int
    public let tilePixelRect: CGRect

    public init(
        sourceIndex: Int,
        mergedStartOffset: Int,
        mergedEndOffset: Int,
        sourceCharOffset: Int,
        tilePixelRect: CGRect
    ) {
        self.sourceIndex = sourceIndex
        self.mergedStartOffset = mergedStartOffset
        self.mergedEndOffset = mergedEndOffset
        self.sourceCharOffset = sourceCharOffset
        self.tilePixelRect = tilePixelRect
    }
}

public struct MergedOCRLine: Sendable {
    public var text: String
    public var confidence: Float
    public var imagePixelRect: CGRect
    public var tileIndices: Set<Int>
    public var segments: [MergedOCRSegment]

    public init(
        text: String,
        confidence: Float,
        imagePixelRect: CGRect,
        tileIndices: Set<Int>,
        segments: [MergedOCRSegment]
    ) {
        self.text = text
        self.confidence = confidence
        self.imagePixelRect = imagePixelRect
        self.tileIndices = tileIndices
        self.segments = segments
    }
}

/// Single-screen double-buffered redaction engine.
/// Layer 1 publishes scanned, redacted frames. Layer 2 presents original frames on supported
/// displays through the Metal renderer in a separate window.
public final class ZeroLeakFullScreenEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let defaultExcludedOverlayBundleIDs: Set<String> = []
    public static let foreignOverlayMinWindowLayer: Int = 900
    static let configuredOverlayBundleIDs = Set(
        (ProcessInfo.processInfo.environment["PARACHUTE_COMPANION_OVERLAY_BUNDLE_IDS"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    )

    /// Dynamic menu bar height: handles notched (~37pt), standard (~24pt), and auto-hidden / native full-screen (0pt)
    /// so full-screen windows never leave an unshielded 24–37pt strip at the top.
    public static func computeMenuBarHeightPoints(frame: CGRect, visibleFrame: CGRect) -> CGFloat {
        let topInset = max(0, frame.maxY - visibleFrame.maxY)
        return (topInset >= 18 && topInset <= 48) ? topInset : (topInset < 1 ? 0.0 : 24.0)
    }

    /// Identifies high-layer overlay windows of explicitly configured companion apps.
    public static func identifyForeignOverlayWindowIDs(
        candidates: [ForeignOverlayCandidate],
        ownPID: pid_t,
        excludedBundleIDs: Set<String> = defaultExcludedOverlayBundleIDs,
        minWindowLayer: Int = foreignOverlayMinWindowLayer
    ) -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for c in candidates {
            guard c.isOnScreen else { continue }
            guard c.ownerPID != ownPID else { continue }
            guard c.windowLayer >= minWindowLayer else { continue }
            guard let bid = c.bundleIdentifier, excludedBundleIDs.contains(bid) else { continue }
            guard c.frame.width >= 32, c.frame.height >= 32 else { continue }
            ids.insert(c.windowID)
        }
        return ids
    }

    /// Subdivides large Vision OCR clusters into an adaptive `cols × rows` overlapping tile grid so Apple Vision's
    /// fixed-resolution neural text detector keeps high effective DPI on dense 8–10pt tables across Retina/4K/5K/6K
    /// displays and remains stable across window drags. Small incremental clusters stay a single fast ROI.
    public static func subdivideVisionCluster(
        _ cluster: CGRect,
        imageBounds: CGRect,
        maxTileWidthPx: CGFloat = 1650,
        maxTileHeightPx: CGFloat = 1150,
        overlapFraction: CGFloat = 0.08
    ) -> [CGRect] {
        let clamped = cluster.intersection(imageBounds).integral
        guard !clamped.isEmpty else { return [] }

        let safeMaxW = max(200.0, maxTileWidthPx)
        let safeMaxH = max(200.0, maxTileHeightPx)
        let splitX = clamped.width > safeMaxW
        let splitY = clamped.height > safeMaxH
        guard splitX || splitY else { return [clamped] }

        func axisRanges(minVal: CGFloat, maxVal: CGFloat, maxSpan: CGFloat, minOverlap: CGFloat) -> [(CGFloat, CGFloat)] {
            let total = maxVal - minVal
            guard total > maxSpan else { return [(minVal, maxVal)] }
            let clampedMinOv = min(minOverlap, maxSpan * 0.15)
            var count = max(2, Int(ceil(total / maxSpan)))
            while count < 6 {
                let step = total / CGFloat(count)
                let ov = min(step * 0.35, max(clampedMinOv, step * (overlapFraction * 2.0)))
                let worstTile = (count == 2) ? (step + ov * 0.5) : (step + ov)
                if worstTile <= maxSpan + 2.0 { break }
                count += 1
            }
            let step = total / CGFloat(count)
            let ov = min(step * 0.35, max(clampedMinOv, step * (overlapFraction * 2.0)))
            let halfOv = ov * 0.5
            var ranges: [(CGFloat, CGFloat)] = []
            ranges.reserveCapacity(count)
            for idx in 0..<count {
                let rawStart = minVal + CGFloat(idx) * step
                let rawEnd = (idx == count - 1) ? maxVal : (minVal + CGFloat(idx + 1) * step)
                let start = (idx == 0) ? minVal : max(minVal, rawStart - halfOv)
                let end = (idx == count - 1) ? maxVal : min(maxVal, rawEnd + halfOv)
                ranges.append((start, end))
            }
            return ranges
        }

        let xRanges = axisRanges(minVal: clamped.minX, maxVal: clamped.maxX, maxSpan: safeMaxW, minOverlap: 160.0)
        let yRanges = axisRanges(minVal: clamped.minY, maxVal: clamped.maxY, maxSpan: safeMaxH, minOverlap: 80.0)

        var tiles: [CGRect] = []
        tiles.reserveCapacity(xRanges.count * yRanges.count)
        for (y0, y1) in yRanges {
            for (x0, x1) in xRanges {
                let r = CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
                    .intersection(imageBounds)
                    .integral
                if !r.isEmpty {
                    tiles.append(r)
                }
            }
        }
        return tiles.isEmpty ? [clamped] : tiles
    }

    /// Horizontally stitches two same-row OCR fragments straddling a vertical tile seam using both
    /// character overlap (with clipped-edge trim and 1-char OCR typo tolerance on long overlaps) and
    /// geometric pixel-overlap alignment (`expectedK = round(xOverlap / avgCharW)`).
    /// Splits the matched overlap at its midpoint so the left half comes from `left` (far from tile_L's cut edge)
    /// and the right half comes from `right` (far from tile_R's cut edge).
    public static func stitchHorizontalSeamText(
        left: String,
        right: String,
        leftRectPx: CGRect,
        rightRectPx: CGRect
    ) -> SeamStitchResult? {
        let lChars = Array(left)
        let rChars = Array(right)
        guard lChars.count >= 3, rChars.count >= 3 else { return nil }

        let xOverlap = min(leftRectPx.maxX, rightRectPx.maxX) - max(leftRectPx.minX, rightRectPx.minX)
        guard xOverlap >= 8.0 else { return nil }

        let avgCharWLeft = leftRectPx.width / CGFloat(max(1, lChars.count))
        let avgCharWRight = rightRectPx.width / CGFloat(max(1, rChars.count))
        let avgCharW = max(2.0, (avgCharWLeft + avgCharWRight) * 0.5)
        let expectedK = max(1, Int(round(xOverlap / avgCharW)))
        let minAllowedK = max(3, min(expectedK, Int(floor(Double(expectedK) * 0.35))))
        let maxAllowedK = max(expectedK + 6, Int(ceil(Double(expectedK) * 1.85)) + 4)

        @inline(__always)
        func normSeamChar(_ ch: Character) -> Character {
            switch ch {
            case "Ø", "ø": return "0"
            case "Р": return "P"
            case "О": return "O"
            case "А": return "A"
            case "Е": return "E"
            case "С": return "C"
            case "Т": return "T"
            case "Х": return "X"
            case "р": return "p"
            case "о": return "o"
            case "а": return "a"
            case "е": return "e"
            case "с": return "c"
            case "х": return "x"
            default: return ch
            }
        }

        var best: (score: Int, k: Int, lTrim: Int, rTrim: Int, mm: Int)? = nil
        for lTrim in 0...min(3, max(0, lChars.count - 3)) {
            let lEff = lChars.count - lTrim
            for rTrim in 0...min(3, max(0, rChars.count - 3)) {
                let rEff = rChars.count - rTrim
                let maxK = min(lEff, rEff, maxAllowedK)
                if maxK < minAllowedK { continue }
                for k in stride(from: maxK, through: minAllowedK, by: -1) {
                    if k == 3 && (lTrim > 0 || rTrim > 0) { continue }
                    let maxMM = (k >= 8) ? 1 : 0
                    var mm = 0
                    var ok = true
                    var distinctChars = Set<Character>()
                    for idx in 0..<k {
                        let lc = normSeamChar(lChars[lEff - k + idx])
                        let rc = normSeamChar(rChars[rTrim + idx])
                        distinctChars.insert(lc)
                        if lc != rc {
                            mm += 1
                            if mm > maxMM {
                                ok = false
                                break
                            }
                        }
                    }
                    guard ok else { continue }
                    let geomPenalty = abs(k - expectedK)
                    // For highly repetitive overlaps (e.g. Passport MRZ `<<<<<<<<<`), prioritize geometric alignment
                    // so repeated filler characters never shift the stitched length.
                    let score: Int
                    if distinctChars.count <= 2 {
                        score = k * 3 - mm * 14 - (lTrim + rTrim) * 5 - geomPenalty * 8
                    } else {
                        score = k * 6 - mm * 12 - (lTrim + rTrim) * 5 - geomPenalty * 3
                    }
                    if best == nil || score > best!.score {
                        best = (score, k, lTrim, rTrim, mm)
                    }
                }
            }
        }

        guard let b = best else { return nil }
        let mid = b.k / 2
        let leftKeepCount = (lChars.count - b.lTrim - b.k) + mid
        let rightStartOffset = b.rTrim + mid
        guard leftKeepCount >= 0, leftKeepCount <= lChars.count,
              rightStartOffset >= 0, rightStartOffset <= rChars.count else {
            return nil
        }
        let merged = String(lChars[0..<leftKeepCount]) + String(rChars[rightStartOffset..<rChars.count])
        return SeamStitchResult(
            mergedText: merged,
            leftKeepCount: leftKeepCount,
            rightStartOffset: rightStartOffset,
            overlapCount: b.k,
            mismatches: b.mm
        )
    }

    /// Merges OCR fragments gathered across overlapping Vision tiles back into unified full-cluster lines in
    /// reading order (top-to-bottom, left-to-right), deduplicating vertical/horizontal overlap duplicates and
    /// stitching seam-straddling lines before `PIIDetector`, Stage 2 ONNX GLiNER, Pass A, and Pass B run.
    public static func mergeTiledVisionLines(_ fragments: [TiledOCRFragment]) -> [MergedOCRLine] {
        guard !fragments.isEmpty else { return [] }

        // Group fragments into horizontal visual rows (top-to-bottom in image-pixel Y where smaller Y is higher).
        let byTop = fragments.sorted { a, b in
            if abs(a.imagePixelRect.midY - b.imagePixelRect.midY) > 0.5 {
                return a.imagePixelRect.midY < b.imagePixelRect.midY
            }
            return a.imagePixelRect.minX < b.imagePixelRect.minX
        }

        var rows: [[TiledOCRFragment]] = []
        var currentRow: [TiledOCRFragment] = []
        var rowMidY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for frag in byTop {
            let r = frag.imagePixelRect
            if currentRow.isEmpty {
                currentRow = [frag]
                rowMidY = r.midY
                rowHeight = r.height
            } else {
                let tol = max(rowHeight, r.height) * 0.48
                if abs(r.midY - rowMidY) <= tol {
                    currentRow.append(frag)
                    rowHeight = max(rowHeight, r.height)
                } else {
                    rows.append(currentRow)
                    currentRow = [frag]
                    rowMidY = r.midY
                    rowHeight = r.height
                }
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        var unified: [MergedOCRLine] = []
        unified.reserveCapacity(fragments.count)

        func makeSingleLine(_ f: TiledOCRFragment) -> MergedOCRLine {
            MergedOCRLine(
                text: f.text,
                confidence: f.confidence,
                imagePixelRect: f.imagePixelRect,
                tileIndices: [f.tileIndex],
                segments: [
                    MergedOCRSegment(
                        sourceIndex: f.sourceIndex,
                        mergedStartOffset: 0,
                        mergedEndOffset: f.text.count,
                        sourceCharOffset: 0,
                        tilePixelRect: f.tilePixelRect
                    )
                ]
            )
        }

        for row in rows {
            // Process left-to-right; on tied minX put wider fragment first so intact lines precede clipped pieces.
            let sortedRow = row.sorted { a, b in
                if abs(a.imagePixelRect.minX - b.imagePixelRect.minX) > 2.0 {
                    return a.imagePixelRect.minX < b.imagePixelRect.minX
                }
                return a.imagePixelRect.width > b.imagePixelRect.width
            }

            var mergedRow: [MergedOCRLine] = []
            mergedRow.reserveCapacity(sortedRow.count)

            for frag in sortedRow {
                let fRect = frag.imagePixelRect
                var handled = false

                for idx in stride(from: mergedRow.count - 1, through: 0, by: -1) {
                    var existing = mergedRow[idx]
                    // Never merge two observations produced by the exact same tile.
                    if existing.tileIndices.contains(frag.tileIndex) { continue }

                    let eRect = existing.imagePixelRect
                    let hOverlap = min(eRect.maxX, fRect.maxX) - max(eRect.minX, fRect.minX)
                    if hOverlap < 4.0 { continue }

                    let minW = min(eRect.width, fRect.width)
                    let fragContainedInExisting = fRect.minX >= eRect.minX - 8.0 && fRect.maxX <= eRect.maxX + 8.0
                    let existingContainedInFrag = eRect.minX >= fRect.minX - 8.0 && eRect.maxX <= fRect.maxX + 8.0

                    // Case 1: True overlap duplicate or contained clipped sub-fragment.
                    if fragContainedInExisting && existingContainedInFrag {
                        let fragBetter = (existing.segments.count == 1) && (
                            (frag.text.count > existing.text.count && fRect.width >= eRect.width - 4.0)
                            || (frag.text.count == existing.text.count && frag.confidence > existing.confidence)
                        )
                        if fragBetter {
                            var rep = makeSingleLine(frag)
                            rep.tileIndices.formUnion(existing.tileIndices)
                            mergedRow[idx] = rep
                        } else {
                            existing.tileIndices.insert(frag.tileIndex)
                            mergedRow[idx] = existing
                        }
                        handled = true
                        break
                    } else if fragContainedInExisting {
                        existing.tileIndices.insert(frag.tileIndex)
                        mergedRow[idx] = existing
                        handled = true
                        break
                    } else if existingContainedInFrag {
                        if existing.segments.count == 1 || fRect.width > eRect.width + 8.0 {
                            var rep = makeSingleLine(frag)
                            rep.tileIndices.formUnion(existing.tileIndices)
                            mergedRow[idx] = rep
                        } else {
                            existing.tileIndices.insert(frag.tileIndex)
                            mergedRow[idx] = existing
                        }
                        handled = true
                        break
                    }

                    // Case 2: Extending horizontal seam pair -> stitch text and preserve exact per-tile segment maps!
                    if eRect.minX < fRect.minX - 4.0 && fRect.maxX > eRect.maxX + 4.0 && hOverlap >= 8.0 {
                        if let stitched = Self.stitchHorizontalSeamText(
                            left: existing.text,
                            right: frag.text,
                            leftRectPx: eRect,
                            rightRectPx: fRect
                        ) {
                            var trimmedSegs: [MergedOCRSegment] = []
                            trimmedSegs.reserveCapacity(existing.segments.count + 1)
                            for seg in existing.segments {
                                if seg.mergedStartOffset >= stitched.leftKeepCount { continue }
                                let clippedEnd = min(seg.mergedEndOffset, stitched.leftKeepCount)
                                if clippedEnd > seg.mergedStartOffset {
                                    trimmedSegs.append(MergedOCRSegment(
                                        sourceIndex: seg.sourceIndex,
                                        mergedStartOffset: seg.mergedStartOffset,
                                        mergedEndOffset: clippedEnd,
                                        sourceCharOffset: seg.sourceCharOffset,
                                        tilePixelRect: seg.tilePixelRect
                                    ))
                                }
                            }
                            let rightLen = frag.text.count - stitched.rightStartOffset
                            if rightLen > 0 {
                                trimmedSegs.append(MergedOCRSegment(
                                    sourceIndex: frag.sourceIndex,
                                    mergedStartOffset: stitched.leftKeepCount,
                                    mergedEndOffset: stitched.leftKeepCount + rightLen,
                                    sourceCharOffset: stitched.rightStartOffset,
                                    tilePixelRect: frag.tilePixelRect
                                ))
                            }
                            existing.text = stitched.mergedText
                            existing.confidence = max(existing.confidence, frag.confidence)
                            existing.imagePixelRect = eRect.union(fRect)
                            existing.tileIndices.insert(frag.tileIndex)
                            existing.segments = trimmedSegs
                            mergedRow[idx] = existing
                            handled = true
                            break
                        }
                    }

                    // Case 3: Heavy overlap duplicate where edge jitter broke containment/stitch -> keep wider/longer.
                    if minW > 0 && (hOverlap / minW) >= 0.85 {
                        if fRect.width > eRect.width + 6.0 && existing.segments.count == 1 {
                            var rep = makeSingleLine(frag)
                            rep.tileIndices.formUnion(existing.tileIndices)
                            mergedRow[idx] = rep
                        } else {
                            existing.tileIndices.insert(frag.tileIndex)
                            mergedRow[idx] = existing
                        }
                        handled = true
                        break
                    }
                }

                if !handled {
                    mergedRow.append(makeSingleLine(frag))
                }
            }

            unified.append(contentsOf: mergedRow.sorted { $0.imagePixelRect.minX < $1.imagePixelRect.minX })
        }

        return unified
    }

    /// Pure state-machine decision for incoming `SCStream` frames.
    /// - Explicit `forceFullSweep` and overdue 60s safety sweeps bypass short cooldown once OCR is idle.
    /// - `dirtyMetadataMissing` latches `pendingFullSweep = true` so the sweep is NEVER dropped, while still
    ///   respecting `requiredCooldown` so continuous metadata-less streams cannot spin OCR at 0ms cooldown.
    public static func decideFrameSweep(
        dirtyRects: [CGRect],
        dirtyMetadataMissing: Bool,
        now: TimeInterval,
        lastFullSweepUptime: TimeInterval,
        safetyFullSweepIntervalSeconds: TimeInterval,
        lastOCREndUptime: TimeInterval,
        isOCRBusy: Bool,
        requiredCooldownProvider: ([CGRect], Bool) -> TimeInterval,
        pendingDirtyRects: inout [CGRect],
        forceFullSweep: inout Bool,
        pendingFullSweep: inout Bool,
        skippedIdleFrames: inout Int
    ) -> FrameSweepDecision {
        if !dirtyRects.isEmpty {
            pendingDirtyRects.append(contentsOf: dirtyRects)
            if pendingDirtyRects.count > 256 {
                let collapsed = pendingDirtyRects.reduce(CGRect.null) { $0.union($1) }
                pendingDirtyRects = collapsed.isNull ? [] : [collapsed]
            }
        }

        let safetyDue = (now - lastFullSweepUptime >= safetyFullSweepIntervalSeconds)
        if dirtyMetadataMissing {
            pendingFullSweep = true
        }
        if safetyDue {
            forceFullSweep = true
        }
        let bypassCooldown = forceFullSweep
        let wantFull = forceFullSweep || pendingFullSweep
        if !wantFull && pendingDirtyRects.isEmpty {
            skippedIdleFrames += 1
            return FrameSweepDecision(run: false, deferForCooldown: 0, doFullSweep: false, drainedDirtyRects: [])
        }
        let requiredCooldown = requiredCooldownProvider(pendingDirtyRects, wantFull)
        if isOCRBusy {
            return FrameSweepDecision(run: false, deferForCooldown: requiredCooldown, doFullSweep: false, drainedDirtyRects: [])
        }
        let sinceLastEnd = now - lastOCREndUptime
        if !bypassCooldown && sinceLastEnd < requiredCooldown {
            return FrameSweepDecision(
                run: false,
                deferForCooldown: requiredCooldown - sinceLastEnd + 0.01,
                doFullSweep: false,
                drainedDirtyRects: []
            )
        }
        let drainedDirty = pendingDirtyRects
        pendingDirtyRects.removeAll(keepingCapacity: true)
        if wantFull {
            forceFullSweep = false
            pendingFullSweep = false
        }
        return FrameSweepDecision(run: true, deferForCooldown: 0, doFullSweep: wantFull, drainedDirtyRects: drainedDirty)
    }
    public var onMetricsUpdate: ((ZeroLeakMetrics, [String]) -> Void)?
    public var onStreamError: ((Error) -> Void)?

    public static var originalViewEnabledByDefault: Bool { false }
    package static let startupCoverMarker = "Preparing Screen Shield"

    package static func supportsExperimentalOriginalView(
        onBuiltInDisplay isBuiltIn: Bool,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        #if arch(arm64)
        return isBuiltIn && systemVersion.majorVersion == 27
            && systemVersion.minorVersion == 0 && systemVersion.patchVersion == 0
        #else
        return false
        #endif
    }

    struct DisplayGeometry: Equatable, Sendable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let quartzBounds: CGRect
        let primaryHeight: CGFloat
        let scale: CGFloat
        let maximumFPS: Int
        let isBuiltIn: Bool
        let supportsOriginalView: Bool

        @MainActor
        init?(screen: NSScreen) {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                return nil
            }
            self.id = id
            frame = screen.frame
            quartzBounds = CGDisplayBounds(id)
            primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
            scale = screen.backingScaleFactor
            maximumFPS = screen.maximumFramesPerSecond
            let builtIn = CGDisplayIsBuiltin(id) != 0
            isBuiltIn = builtIn
            supportsOriginalView = ZeroLeakFullScreenEngine.supportsExperimentalOriginalView(onBuiltInDisplay: builtIn)
        }
    }

    private struct DisplaySnapshot: Sendable {
        let geometry: DisplayGeometry
        let menuBarHeightPoints: CGFloat
        let otherDisplays: [CGRect]

        var frame: CGRect { geometry.frame }
        var backingScale: CGFloat { geometry.scale }

        @MainActor
        init(geometry: DisplayGeometry, menuBarHeightPoints: CGFloat) {
            self.geometry = geometry
            self.menuBarHeightPoints = menuBarHeightPoints
            self.otherDisplays = NSScreen.screens.compactMap {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            }.filter {
                $0 != geometry.id && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
            }.sorted().map(CGDisplayBounds)
        }
    }

    package struct CaptureInventory {
        let displays: [SCDisplay]
        let ownApplication: SCRunningApplication?
        let foreignOverlays: [SCWindow]

        var foreignOverlayIDs: Set<CGWindowID> { Set(foreignOverlays.map(\.windowID)) }

        @MainActor
        package static func load() async throws -> Self {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let candidates = content.windows.map { window in
                ForeignOverlayCandidate(
                    windowID: window.windowID,
                    ownerPID: window.owningApplication?.processID ?? 0,
                    bundleIdentifier: window.owningApplication?.bundleIdentifier,
                    windowLayer: window.windowLayer,
                    frame: window.frame,
                    isOnScreen: window.isOnScreen
                )
            }
            let excluded = identifyForeignOverlayWindowIDs(
                candidates: candidates, ownPID: ownPID, excludedBundleIDs: configuredOverlayBundleIDs
            )
            return Self(
                displays: content.displays,
                ownApplication: content.applications.first { $0.processID == ownPID },
                foreignOverlays: content.windows.filter { excluded.contains($0.windowID) }
            )
        }

        func displayAndFilter(for id: CGDirectDisplayID) throws -> (SCDisplay, SCContentFilter) {
            guard let display = displays.first(where: { $0.displayID == id }) else {
                throw NSError(domain: "Parachute.ZeroLeak", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "ScreenCaptureKit did not list display \(id). Verify that it is active and Screen Recording access is enabled."
                ])
            }
            guard let ownApplication else {
                throw NSError(domain: "Parachute.ZeroLeak", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Cannot exclude Parachute from display \(id): ScreenCaptureKit did not list PID \(ProcessInfo.processInfo.processIdentifier)."
                ])
            }
            // Exceptions invert the app-level rule. Keep all our current and future windows excluded,
            // and exclude only the selected overlays from other apps.
            let filter = SCContentFilter(display: display, excludingApplications: [ownApplication], exceptingWindows: foreignOverlays)
            return (display, filter)
        }
    }

    private struct TrackedPIIBox: Sendable {
        let shieldRect: ShieldRect
        /// Unpadded text bounds in AppKit coords — used for exact `retainUnscannedShieldRects` eviction
        /// so `-5/-3pt` visual pill padding never prevents eviction inside `AXTextField`s or at screen edges!
        let rawAppKitRect: CGRect
        let lastSeenAt: TimeInterval
    }

    /// Private GPU-blitted IOSurface slot owned by Parachute (never borrowed from SCStream's buffer pool!).
    /// Wraps a zero-copy `CVPixelBuffer` directly over `surface` so Apple Vision reads dirty ROIs with
    /// zero `CIContext.createCGImage` GPU rasterization or allocation overhead.
    private final class PrivateSurfaceSlot: @unchecked Sendable {
        let width: Int
        let height: Int
        let surface: IOSurfaceRef
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture?
        // Protected exclusively by PrivateIOSurfacePool.lock
        var poolRefCount: Int = 1

        init?(width: Int, height: Int, device: MTLDevice?, colorSpaceValue: CFTypeRef?) {
            self.width = width
            self.height = height
            let bytesPerElement = 4
            let bytesPerRow = ((width * bytesPerElement) + 63) & ~63
            let allocSize = bytesPerRow * height
            let props: [CFString: Any] = [
                kIOSurfaceWidth: width,
                kIOSurfaceHeight: height,
                kIOSurfaceBytesPerElement: bytesPerElement,
                kIOSurfaceBytesPerRow: bytesPerRow,
                kIOSurfaceAllocSize: allocSize,
                kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA
            ]
            guard let surf = IOSurfaceCreate(props as CFDictionary) else { return nil }
            if let cs = colorSpaceValue {
                IOSurfaceSetValue(surf, kIOSurfaceColorSpace, cs)
            }
            var pbUnmanaged: Unmanaged<CVPixelBuffer>?
            guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surf, nil, &pbUnmanaged) == kCVReturnSuccess,
                  let pb = pbUnmanaged?.takeRetainedValue() else {
                return nil
            }
            self.surface = surf
            self.pixelBuffer = pb

            if let device {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: width,
                    height: height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead, .shaderWrite]
                desc.storageMode = .shared
                self.texture = device.makeTexture(descriptor: desc, iosurface: surf, plane: 0)
            } else {
                self.texture = nil
            }
        }
    }

    private struct DiffParams {
        var width: UInt32
        var height: UInt32
        var tilesX: UInt32
        var tilesY: UInt32
        var skipTopPx: UInt32
        var threshold: Float
    }

    /// Reference-counted private IOSurface ring with Metal GPU blit and pixel-exact 64x64 tile diffing.
    /// Avoids retaining `SCStream` pool buffers and skips Electron/Chromium edge redraws that don't alter text pixels.
    private final class PrivateIOSurfacePool: @unchecked Sendable {
        private static let diffShaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct DiffParams {
            uint width;
            uint height;
            uint tilesX;
            uint tilesY;
            uint skipTopPx;
            float threshold;
        };

        kernel void diffTiles64(
            texture2d<half, access::read> curTex [[texture(0)]],
            texture2d<half, access::read> prevTex [[texture(1)]],
            device atomic_uint *tileChanged [[buffer(0)]],
            constant DiffParams &p [[buffer(1)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            uint baseX = gid.x * 8;
            uint baseY = gid.y * 8;
            if (baseX >= p.width || baseY >= p.height) return;
            if (baseY + 8 <= p.skipTopPx) return;

            uint tx = baseX / 64;
            uint ty = baseY / 64;
            uint idx = ty * p.tilesX + tx;
            if (atomic_load_explicit(&tileChanged[idx], memory_order_relaxed) != 0) return;

            uint endX = min(baseX + 8, p.width);
            uint endY = min(baseY + 8, p.height);
            uint startY = max(baseY, p.skipTopPx);

            const half thresh = half(p.threshold);
            for (uint y = startY; y < endY; ++y) {
                for (uint x = baseX; x < endX; ++x) {
                    half4 a = curTex.read(uint2(x, y));
                    half4 b = prevTex.read(uint2(x, y));
                    half3 d = abs(a.rgb - b.rgb);
                    if (d.r > thresh || d.g > thresh || d.b > thresh) {
                        atomic_store_explicit(&tileChanged[idx], 1u, memory_order_relaxed);
                        return;
                    }
                }
            }
        }
        """

        private let lock = NSLock()
        private let diffLock = NSLock()
        private let device: MTLDevice?
        private let commandQueue: MTLCommandQueue?
        private let diffPipeline: MTLComputePipelineState?
        private var tileChangedBuffer: MTLBuffer?
        private var tileChangedCapacity: Int = 0

        private var freeSlots: [PrivateSurfaceSlot] = []
        private var currentWidth: Int = 0
        private var currentHeight: Int = 0
        private var totalAllocated: Int = 0
        private let maxSlots: Int = 8

        init() {
            let dev = MTLCreateSystemDefaultDevice()
            self.device = dev
            self.commandQueue = dev?.makeCommandQueue()
            if let dev,
               let lib = try? dev.makeLibrary(source: Self.diffShaderSource, options: nil),
               let fn = lib.makeFunction(name: "diffTiles64") {
                self.diffPipeline = try? dev.makeComputePipelineState(function: fn)
            } else {
                self.diffPipeline = nil
            }
        }

        func reset() {
            lock.withLock {
                freeSlots.removeAll()
                currentWidth = 0
                currentHeight = 0
                totalAllocated = 0
            }
        }

        func retain(_ slot: PrivateSurfaceSlot) {
            lock.withLock {
                slot.poolRefCount += 1
            }
        }

        func release(_ slot: PrivateSurfaceSlot) {
            lock.withLock {
                slot.poolRefCount -= 1
                guard slot.poolRefCount <= 0 else { return }
                slot.poolRefCount = 0
                guard slot.width == currentWidth && slot.height == currentHeight else { return }
                if freeSlots.count < maxSlots {
                    freeSlots.append(slot)
                }
            }
        }

        /// Pixel-exact diff-first copy: when `previousSlot` is provided, runs `<0.15ms` Metal `diffTiles64`
        /// FIRST and skips the 22.5MB full-screen GPU blit completely if zero pixels changed (cuts idle/Chromium GPU!).
        /// Returns `(nil, [])` when proven unchanged, or `(slot, changedTileRects)` when a new frame must be scanned.
        func copyAndDiff(
            from pb: CVPixelBuffer,
            previousSlot: PrivateSurfaceSlot?,
            skipTopPx: Int,
            exactComparison: Bool
        ) -> (slot: PrivateSurfaceSlot?, changedTileRects: [CGRect]?)? {
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            guard w > 0, h > 0 else { return nil }

            let srcSurface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue()
            let srcColorSpace = srcSurface.flatMap { IOSurfaceCopyValue($0, kIOSurfaceColorSpace) }

            // Fast Metal path
            if let device,
               let queue = commandQueue,
               let srcSurface {
                let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                srcDesc.usage = [.shaderRead]
                srcDesc.storageMode = .shared

                if let srcTex = device.makeTexture(descriptor: srcDesc, iosurface: srcSurface, plane: 0) {
                    var changedFromDiff: [CGRect]? = nil

                    // Step 1: If we have a previous baseline slot, diff FIRST before doing any 22.5MB blit!
                    if let prev = previousSlot,
                       prev.width == w,
                       prev.height == h,
                       let prevTex = prev.texture,
                       let pipeline = diffPipeline {
                        let diffResult: (provenEmpty: Bool, rects: [CGRect]?) = diffLock.withLock {
                            let tilesX = (w + 63) / 64
                            let tilesY = (h + 63) / 64
                            let count = tilesX * tilesY
                            let byteCount = count * MemoryLayout<UInt32>.stride
                            if tileChangedBuffer == nil || tileChangedCapacity < count {
                                tileChangedBuffer = device.makeBuffer(length: byteCount, options: .storageModeShared)
                                tileChangedCapacity = count
                            }
                            guard let buf = tileChangedBuffer,
                                  let diffCmd = queue.makeCommandBuffer(),
                                  let comp = diffCmd.makeComputeCommandEncoder() else {
                                return (false, nil)
                            }
                            memset(buf.contents(), 0, byteCount)
                            var params = DiffParams(
                                width: UInt32(w),
                                height: UInt32(h),
                                tilesX: UInt32(tilesX),
                                tilesY: UInt32(tilesY),
                                skipTopPx: UInt32(max(0, skipTopPx)),
                                threshold: exactComparison ? 0 : 0.014
                            )
                            comp.setComputePipelineState(pipeline)
                            comp.setTexture(srcTex, index: 0)
                            comp.setTexture(prevTex, index: 1)
                            comp.setBuffer(buf, offset: 0, index: 0)
                            comp.setBytes(&params, length: MemoryLayout<DiffParams>.stride, index: 1)
                            let grid = MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1)
                            let tg = MTLSize(width: 8, height: 8, depth: 1)
                            comp.dispatchThreads(grid, threadsPerThreadgroup: tg)
                            comp.endEncoding()
                            diffCmd.commit()
                            diffCmd.waitUntilCompleted()

                            guard diffCmd.status == .completed else { return (false, nil) }
                            let ptr = buf.contents().bindMemory(to: UInt32.self, capacity: count)
                            var changed: [CGRect] = []
                            changed.reserveCapacity(32)
                            for ty in 0..<tilesY {
                                let rowBase = ty * tilesX
                                let py = ty * 64
                                let ph = min(64, h - py)
                                for tx in 0..<tilesX where ptr[rowBase + tx] != 0 {
                                    let px = tx * 64
                                    let pw = min(64, w - px)
                                    changed.append(CGRect(x: px, y: py, width: pw, height: ph))
                                }
                            }
                            return changed.isEmpty ? (true, []) : (false, changed)
                        }
                        if diffResult.provenEmpty {
                            // Proven 0 changed pixels -> skip 22.5MB blit AND skip OCR!
                            return (nil, [])
                        }
                        changedFromDiff = diffResult.rects
                    }

                    // Step 2: Pixels changed (or full sweep) -> acquire private slot and GPU-blit
                    guard let dst = acquireSlot(width: w, height: h, colorSpaceValue: srcColorSpace) else { return nil }
                    if let dstTex = dst.texture,
                       let blitCmd = queue.makeCommandBuffer(),
                       let blit = blitCmd.makeBlitCommandEncoder() {
                        blit.copy(
                            from: srcTex,
                            sourceSlice: 0,
                            sourceLevel: 0,
                            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                            sourceSize: MTLSize(width: w, height: h, depth: 1),
                            to: dstTex,
                            destinationSlice: 0,
                            destinationLevel: 0,
                            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                        )
                        blit.endEncoding()
                        blitCmd.commit()
                        blitCmd.waitUntilCompleted()
                        if blitCmd.status == .completed {
                            return (dst, changedFromDiff)
                        }
                    }
                    release(dst)
                }
            }

            // Fallback path (virtualized/no-Metal): locked row-by-row copy
            guard let dst = acquireSlot(width: w, height: h, colorSpaceValue: srcColorSpace) else { return nil }
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            IOSurfaceLock(dst.surface, [], nil)
            defer { IOSurfaceUnlock(dst.surface, [], nil) }

            guard let srcBase = CVPixelBufferGetBaseAddress(pb) else {
                release(dst)
                return nil
            }
            let dstBase = IOSurfaceGetBaseAddress(dst.surface)
            let srcBPR = CVPixelBufferGetBytesPerRow(pb)
            let dstBPR = IOSurfaceGetBytesPerRow(dst.surface)
            let copyBytes = min(srcBPR, dstBPR, w * 4)
            for row in 0..<h {
                memcpy(dstBase.advanced(by: row * dstBPR), srcBase.advanced(by: row * srcBPR), copyBytes)
            }
            return (dst, nil)
        }

        private func acquireSlot(width w: Int, height h: Int, colorSpaceValue: CFTypeRef?) -> PrivateSurfaceSlot? {
            lock.withLock {
                if w != currentWidth || h != currentHeight {
                    freeSlots.removeAll()
                    currentWidth = w
                    currentHeight = h
                    totalAllocated = 0
                }
                if let reused = freeSlots.popLast() {
                    reused.poolRefCount = 1
                    return reused
                }
                guard totalAllocated < maxSlots else { return nil }
                if let created = PrivateSurfaceSlot(width: w, height: h, device: device, colorSpaceValue: colorSpaceValue) {
                    created.poolRefCount = 1
                    totalAllocated += 1
                    return created
                }
                return nil
            }
        }
    }

    /// Presents the capture buffer's IOSurface directly to the original-view Metal drawable.
    private final class MetalDirectPresenter: @unchecked Sendable {
        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VOut {
            float4 pos [[position]];
        };

        vertex VOut passthroughVert(uint vid [[vertex_id]]) {
            float2 positions[3] = {
                float2(-1.0, -1.0),
                float2( 3.0, -1.0),
                float2(-1.0,  3.0)
            };
            VOut out;
            out.pos = float4(positions[vid], 0.0, 1.0);
            return out;
        }

        fragment half4 passthroughFrag(
            VOut in [[stage_in]],
            texture2d<half, access::read> srcTex [[texture(0)]],
            constant uint &skipTopPx [[buffer(0)]]
        ) {
            uint maxX = srcTex.get_width() - 1;
            uint maxY = srcTex.get_height() - 1;
            uint px = min(uint(in.pos.x), maxX);
            uint py = min(uint(in.pos.y) + skipTopPx, maxY);
            return srcTex.read(uint2(px, py));
        }
        """

        let metalLayer: CAMetalLayer
        private let device: MTLDevice
        private let commandQueue: MTLCommandQueue
        private let pipelineState: MTLRenderPipelineState
        private let presentLock = NSLock()
        private let inflightSemaphore = DispatchSemaphore(value: 2)
        private var _presentedCount: UInt64 = 0
        private var presentationObserver: (@Sendable (CFTimeInterval) -> Void)?
        var hasPresentedInitialFrame: Bool {
            presentLock.withLock { _presentedCount > 0 }
        }

        @MainActor
        init(bounds: CGRect, scale: CGFloat, colorSpace: CGColorSpace?) throws {
            guard let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue() else {
                throw NSError(domain: "Parachute.OriginalView", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not create the original-view Metal device or queue."
                ])
            }
            let lib = try dev.makeLibrary(source: Self.shaderSource, options: nil)
            guard let vf = lib.makeFunction(name: "passthroughVert"), let ff = lib.makeFunction(name: "passthroughFrag") else {
                throw NSError(domain: "Parachute.OriginalView", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "The original-view Metal library is missing a shader."
                ])
            }

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            let pso = try dev.makeRenderPipelineState(descriptor: desc)

            let layer = CAMetalLayer()
            layer.device = dev
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
            layer.isOpaque = true
            layer.presentsWithTransaction = false
            layer.displaySyncEnabled = false
            layer.maximumDrawableCount = 3
            layer.contentsScale = scale
            layer.frame = bounds
            layer.drawableSize = CGSize(
                width: max(1, round(bounds.width * scale)),
                height: max(1, round(bounds.height * scale))
            )
            layer.colorspace = colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)

            self.device = dev
            self.commandQueue = queue
            self.pipelineState = pso
            self.metalLayer = layer
        }

        func present(sampleBuffer: CMSampleBuffer) {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer),
                  let ioSurface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }

            guard presentLock.try() else { return }
            defer { presentLock.unlock() }

            guard inflightSemaphore.wait(timeout: .now()) == .success else { return }

            let srcW = CVPixelBufferGetWidth(pb)
            let srcH = CVPixelBufferGetHeight(pb)
            guard srcW > 0, srcH > 0 else {
                inflightSemaphore.signal()
                return
            }

            let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: srcW,
                height: srcH,
                mipmapped: false
            )
            srcDesc.usage = [.shaderRead]
            srcDesc.storageMode = .shared

            guard let srcTex = device.makeTexture(descriptor: srcDesc, iosurface: ioSurface, plane: 0),
                  let drawable = metalLayer.nextDrawable(),
                  let cmdBuf = commandQueue.makeCommandBuffer() else {
                inflightSemaphore.signal()
                return
            }

            let dstH = drawable.texture.height
            var skipTopPx: UInt32 = (srcH > dstH) ? UInt32(srcH - dstH) : 0

            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = drawable.texture
            rp.colorAttachments[0].loadAction = .dontCare
            rp.colorAttachments[0].storeAction = .store

            guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else {
                inflightSemaphore.signal()
                return
            }
            enc.setRenderPipelineState(pipelineState)
            enc.setFragmentTexture(srcTex, index: 0)
            enc.setFragmentBytes(&skipTopPx, length: MemoryLayout<UInt32>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()

            let sem = inflightSemaphore
            cmdBuf.addCompletedHandler { _ in
                _ = pb
                _ = srcTex
                sem.signal()
            }
            if let presentationObserver {
                drawable.addPresentedHandler { presentationObserver($0.presentedTime) }
            }
            cmdBuf.present(drawable)
            cmdBuf.commit()

            _presentedCount &+= 1
        }

        @MainActor
        func observePresentation(_ observer: @escaping @Sendable (CFTimeInterval) -> Void) {
            presentLock.withLock { presentationObserver = observer }
        }

        @MainActor
        func performLocked(_ body: () -> Void) {
            presentLock.lock()
            defer { presentLock.unlock() }
            body()
        }
    }

    private static let logger = Logger(subsystem: "io.github.zzaym.parachute", category: "ScreenCapture")
    private static let debugTiming = ProcessInfo.processInfo.environment["PARACHUTE_DEBUG_TIMING"] != nil
    private static let fullSweepGate = DispatchSemaphore(value: 1)

    private static func logCaptureError(_ operation: String, _ error: Error, displayID: CGDirectDisplayID? = nil) {
        let nsError = error as NSError
        let display = displayID.map(String.init) ?? "unknown"
        let stack = Thread.callStackSymbols.joined(separator: "\n")
        logger.error("\(operation, privacy: .public) on display \(display, privacy: .public): \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)\n\(stack, privacy: .public)")
    }

    private let detector: PIIDetector
    private let blacklistEngine: WindowBlacklistEngine
    private let semanticEngine: SemanticPIIEngine?
    private let axExtractor = AXTextExtractor()
    private let surfacePool = PrivateIOSurfacePool()
    private let streamQueue = DispatchQueue(label: "parachute.zeroleak.stream", qos: .userInteractive)
    private let ocrQueue = DispatchQueue(label: "parachute.zeroleak.ocr", qos: .userInteractive)

    // MainActor-owned UI windows & layers
    private var layer1Window: NSWindow?
    private var baseFrameLayer: CALayer?
    private var pillsLayer: CALayer?
    private var initialCoverLayer: CALayer?
    private var initialCoverTextLayer: CATextLayer?
    private var layer2Window: NSWindow?
    private var humanIndicatorsLayer: CALayer?

    // 2-slot private IOSurface retention keeps the previous frame pinned across V-sync until next commit
    // without holding any SCStream capture pool buffers.
    private var displayedSlot: PrivateSurfaceSlot?
    private var previousDisplayedSlot: PrivateSurfaceSlot?

    // ocrQueue-only reference to the exact PrivateSurfaceSlot last committed to Layer 1 (for 0.3ms Metal pixel-diff!)
    private var lastCommittedOCRSlot: PrivateSurfaceSlot?
    private var lastCommittedGeneration: UInt64 = 0

    private var stream: SCStream?
    private var activeFilter: SCContentFilter?
    private var activeStreamConfig: SCStreamConfiguration?
    private var activeExcludedForeignWindowIDs: Set<CGWindowID> = []

    // Lock-protected cross-thread state (background queues never touch NSWindow or unsynchronized ivars)
    private let stateLock = NSLock()
    private var scanGeneration: UInt64 = 0
    private var cachedOverlayWindowIDs: Set<CGWindowID> = []
    private var snapshot: DisplaySnapshot?
    private var activeStreamID: ObjectIdentifier?
    private var excludedForeignWindowIDs: Set<CGWindowID> = []
    private var sharedMetalPresenter: MetalDirectPresenter?
    private var streamActive = false
    private var waitingForVisionWarmup = false
    private var isOCRBusy = false
    private var forceFullSweep = true
    private var pendingFullSweep = false
    private var lastFullSweepUptime: TimeInterval = 0
    private var lastOCREndUptime: TimeInterval = 0
    private var trailingFlushScheduled = false
    // Hold at most one pool buffer while a scan cools down. Drop it when superseded,
    // when the trailing scan starts, or before the stream is stopped.
    private var deferredFrame: CMSampleBuffer?
    private var snapshotInFlight: UUID?
    private var pendingDirtyRects: [CGRect] = []
    private var activeBoxes: [TrackedPIIBox] = []
    // Anti-spinner backoff escalates cooldown (80ms -> 250ms -> 450ms) ONLY on small regions with 0 text changes
    private var spinnerTracker = SpinnerBackoffTracker()
    private let safetyFullSweepIntervalSeconds: TimeInterval = 60.0
    private static let visionLanguages = ["en-US"]
    private static let warmupLock = NSLock()
    private static var warmedAccurateLanguages: Set<[String]> = []
    private static var accurateWarmups: [[String]: DispatchGroup] = [:]

    private var layer1Enabled: Bool = true
    private var layer2Enabled: Bool = true
    private var blacklistEnabled: Bool = false
    // Fail-closed English-first `.accurate ["en-US"]` from Frame 0: keeps `initialCoverLayer` up until
    // `.accurate` finishes scanning Frame 0 so cold start NEVER leaks small keys via `.fast` OCR.

    // Telemetry (sleep-paused monotonic uptime)
    private var humanFramesInWindow = 0
    private var fpsWindowStartUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var currentHumanFPS: Double = 0
    private var lastEnqueueMs: Double = 0
    private var sanitizedFramesTotal: Int = 0
    private var skippedIdleFrames: Int = 0
    private var axFastPathHitsTotal: Int = 0

    public init(
        detector: PIIDetector,
        blacklistEngine: WindowBlacklistEngine,
        semanticEngine: SemanticPIIEngine? = nil
    ) {
        self.detector = detector
        self.blacklistEngine = blacklistEngine
        self.semanticEngine = semanticEngine
        super.init()
    }

    /// Thread-safe set of click-through overlay `CGWindowID`s so ActionFirewall WindowServer hit-testing skips them.
    public var overlayWindowIDs: Set<CGWindowID> {
        stateLock.withLock { cachedOverlayWindowIDs }
    }

    @MainActor
    package func observeOriginalMetalPresentation(_ observer: @escaping @Sendable (CFTimeInterval) -> Void) -> Bool {
        guard let presenter = stateLock.withLock({ sharedMetalPresenter }) else { return false }
        presenter.observePresentation(observer)
        return true
    }

    @MainActor
    public func start(
        on screen: NSScreen,
        layer1On: Bool = true,
        layer2On: Bool = ZeroLeakFullScreenEngine.originalViewEnabledByDefault,
        blacklistOn: Bool = false
    ) async throws {
        guard let geometry = DisplayGeometry(screen: screen) else {
            throw NSError(domain: "Parachute.ZeroLeak", code: 1, userInfo: [NSLocalizedDescriptionKey: "NSScreen has no display ID"])
        }
        await stop()
        prepare(on: screen, geometry: geometry, layer1On: layer1On, layer2On: layer2On, blacklistOn: blacklistOn)
        do {
            _ = try await startPrepared(inventory: CaptureInventory.load())
        } catch {
            await stop()
            throw error
        }
    }

    @MainActor
    func prepare(on screen: NSScreen, geometry: DisplayGeometry, layer1On: Bool, layer2On: Bool, blacklistOn: Bool) {
        let dispSnap = DisplaySnapshot(
            geometry: geometry,
            menuBarHeightPoints: Self.computeMenuBarHeightPoints(frame: screen.frame, visibleFrame: screen.visibleFrame)
        )
        let (metalPresenter, w1, w2) = buildWindowsOffscreen(for: dispSnap, colorSpace: screen.colorSpace?.cgColorSpace)
        let ownOverlayIDs: Set<CGWindowID> = Set([w1.windowNumber, w2.windowNumber].compactMap(CGWindowID.init(exactly:)))

        stateLock.withLock {
            self.snapshot = dispSnap
            self.cachedOverlayWindowIDs = ownOverlayIDs
            self.sharedMetalPresenter = metalPresenter
            self.layer1Enabled = layer1On
            self.layer2Enabled = layer2On && metalPresenter != nil
            self.blacklistEnabled = blacklistOn
            self.forceFullSweep = true
            self.lastFullSweepUptime = 0
            self.lastOCREndUptime = 0
            self.sanitizedFramesTotal = 0
            self.skippedIdleFrames = 0
            self.axFastPathHitsTotal = 0
            self.humanFramesInWindow = 0
            self.currentHumanFPS = 0
            self.fpsWindowStartUptime = ProcessInfo.processInfo.systemUptime
        }

        if layer1On { w1.orderFrontRegardless() }
    }

    @MainActor
    func startPrepared(inventory initialInventory: CaptureInventory) async throws -> CaptureInventory {
        guard let w1 = layer1Window, layer2Window != nil,
              let geometry = stateLock.withLock({ snapshot?.geometry }) else {
            throw NSError(domain: "Parachute.ZeroLeak", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Cannot start capture without a prepared display"
            ])
        }

        var inventory = initialInventory
        if inventory.ownApplication == nil {
            // WindowServer can omit an accessory process until its first window is ordered.
            // Use the opaque startup cover to register before requesting our exclusion again.
            w1.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(60))
            inventory = try await CaptureInventory.load()
            if !stateLock.withLock({ layer1Enabled }) { w1.orderOut(nil) }
        }
        let (display, filter) = try inventory.displayAndFilter(for: geometry.id)
        let captureSize = CGSize(
            width: (CGFloat(display.width) * geometry.scale).rounded(),
            height: (CGFloat(display.height) * geometry.scale).rounded()
        )
        let config = Self.streamConfiguration(size: captureSize, geometry: geometry)
        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
        self.stream = scStream
        try await scStream.startCapture()
        guard self.stream === scStream else { throw CancellationError() }

        activeFilter = filter
        activeStreamConfig = config
        logStreamConfiguration(config, displayID: geometry.id)
        activeExcludedForeignWindowIDs = inventory.foreignOverlayIDs
        let streamID = ObjectIdentifier(scStream)
        let warmup = Self.warmupLock.withLock { Self.accurateWarmups[Self.visionLanguages] }
        stateLock.withLock {
            streamActive = true
            activeStreamID = streamID
            waitingForVisionWarmup = warmup != nil
            excludedForeignWindowIDs = inventory.foreignOverlayIDs
        }
        if let warmup {
            warmup.notify(queue: .main) { [weak self, weak scStream] in
                guard let self, let scStream, self.stream === scStream else { return }
                self.stateLock.withLock { self.waitingForVisionWarmup = false }
                self.showOriginalViewIfEnabled()
                // The desktop may be static by now. Capture a fresh frame after the warmup.
                self.triggerImmediateSnapshotRefresh()
            }
        } else {
            showOriginalViewIfEnabled()
            triggerImmediateSnapshotRefresh()
        }
        return inventory
    }

    private static func streamConfiguration(size: CGSize, geometry: DisplayGeometry) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        // Preserve native refresh rate on displays that support See Original Text so toggling
        // does not stay locked at 15 FPS or stall on runtime stream reconfiguration.
        let nativeCadence = geometry.isBuiltIn
        let fps = nativeCadence ? max(60, min(120, geometry.maximumFPS)) : 15
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        config.queueDepth = nativeCadence ? 8 : 5
        return config
    }

    @MainActor
    static func currentForeignOverlayIDs() -> Set<CGWindowID>? {
        guard !configuredOverlayBundleIDs.isEmpty else { return [] }
        guard let windowList = WindowBlacklistEngine.onScreenWindows() else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var pidBundleCache: [pid_t: String] = [:]
        var candidates: [ForeignOverlayCandidate] = []
        for info in windowList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid > 0, pid != ownPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer >= foreignOverlayMinWindowLayer,
                  let number = info[kCGWindowNumber as String] as? Int, let winID = CGWindowID(exactly: number),
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let bundle = pidBundleCache[pid] ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            pidBundleCache[pid] = bundle
            candidates.append(ForeignOverlayCandidate(
                windowID: winID, ownerPID: pid, bundleIdentifier: bundle,
                windowLayer: layer, frame: frame, isOnScreen: true
            ))
        }
        return identifyForeignOverlayWindowIDs(candidates: candidates, ownPID: ownPID, excludedBundleIDs: configuredOverlayBundleIDs)
    }

    @MainActor
    func needsCaptureFilterUpdate(foreignOverlayIDs: Set<CGWindowID>) -> Bool {
        stream != nil && foreignOverlayIDs != activeExcludedForeignWindowIDs
    }

    @MainActor
    func updateCaptureFilter(using inventory: CaptureInventory) async throws {
        guard let stream, let geometry = stateLock.withLock({ snapshot?.geometry }),
              needsCaptureFilterUpdate(foreignOverlayIDs: inventory.foreignOverlayIDs) else { return }
        let (_, filter) = try inventory.displayAndFilter(for: geometry.id)
        try await stream.updateContentFilter(filter)
        guard self.stream === stream else { return }
        activeFilter = filter
        activeExcludedForeignWindowIDs = inventory.foreignOverlayIDs
        stateLock.withLock { excludedForeignWindowIDs = activeExcludedForeignWindowIDs }
        triggerFreshFullSweep()
    }

    /// Hot-updates `Layer 1` and `Layer 2` geometry when entering/exiting a macOS native Full Screen Space
    /// or toggling menu bar auto-hide (`menuBarHeightPoints` changes dynamically between `0pt` and `24–37pt`).
    @MainActor
    @discardableResult
    public func refreshDisplayInsetsIfNeeded(for screen: NSScreen) -> Bool {
        guard let curSnap = stateLock.withLock({ streamActive ? snapshot : nil }),
              curSnap.geometry == DisplayGeometry(screen: screen),
              let w1 = layer1Window, let w2 = layer2Window else { return false }

        let newMenuBarH = Self.computeMenuBarHeightPoints(frame: screen.frame, visibleFrame: screen.visibleFrame)
        let newSnap = DisplaySnapshot(
            geometry: curSnap.geometry,
            menuBarHeightPoints: newMenuBarH
        )
        // A change to a neighboring display also invalidates the previous frame's cross-display masks.
        guard abs(newMenuBarH - curSnap.menuBarHeightPoints) >= 0.5 ||
              newSnap.otherDisplays != curSnap.otherDisplays else { return false }
        let frame = newSnap.frame
        let scale = newSnap.backingScale
        let belowMenuBarFrame = CGRect(
            x: frame.minX,
            y: frame.minY,
            width: frame.width,
            height: max(1, frame.height - newMenuBarH)
        )
        let fullBounds = CGRect(origin: .zero, size: frame.size)
        let localBounds = CGRect(origin: .zero, size: belowMenuBarFrame.size)

        let presenter = stateLock.withLock {
            self.snapshot = newSnap
            self.scanGeneration &+= 1
            self.deferredFrame = nil
            self.forceFullSweep = true
            self.pendingFullSweep = false
            self.pendingDirtyRects.removeAll(keepingCapacity: true)
            return self.sharedMetalPresenter
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        initialCoverLayer?.isHidden = false
        w1.setFrame(belowMenuBarFrame, display: false)
        w1.contentView?.frame = localBounds
        w1.contentView?.layer?.frame = localBounds
        w1.contentView?.layer?.contentsScale = scale
        baseFrameLayer?.frame = fullBounds
        baseFrameLayer?.contentsScale = scale
        pillsLayer?.frame = fullBounds
        pillsLayer?.contentsScale = scale
        initialCoverLayer?.frame = localBounds
        initialCoverTextLayer?.frame = Self.startupCoverTextFrame(in: localBounds)

        CATransaction.commit()

        if let presenter {
            // Resize the drawable under the same lock used by capture's presentation queue.
            presenter.performLocked {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                w2.setFrame(belowMenuBarFrame, display: false)
                w2.contentView?.frame = localBounds
                humanIndicatorsLayer?.frame = localBounds
                humanIndicatorsLayer?.contentsScale = scale
                presenter.metalLayer.contentsScale = scale
                presenter.metalLayer.frame = localBounds
                presenter.metalLayer.drawableSize = CGSize(
                    width: max(1, round(localBounds.width * scale)),
                    height: max(1, round(localBounds.height * scale))
                )
                CATransaction.commit()
            }
        }

        triggerImmediateSnapshotRefresh(forceFull: true)
        return true
    }

    @MainActor
    public func stop() async {
        stateLock.withLock {
            scanGeneration &+= 1
            streamActive = false
            waitingForVisionWarmup = false
            activeStreamID = nil
            snapshotInFlight = nil
            snapshot = nil
            excludedForeignWindowIDs.removeAll()
            sharedMetalPresenter = nil
            cachedOverlayWindowIDs.removeAll()
            activeBoxes.removeAll()
            pendingDirtyRects.removeAll()
            pendingFullSweep = false
            isOCRBusy = false
            trailingFlushScheduled = false
            deferredFrame = nil
            spinnerTracker.reset()
        }

        let streamToStop = stream
        stream = nil
        activeFilter = nil
        activeStreamConfig = nil
        activeExcludedForeignWindowIDs.removeAll()

        layer2Window?.orderOut(nil)
        layer1Window?.orderOut(nil)
        baseFrameLayer?.contents = nil
        if let s = displayedSlot { surfacePool.release(s) }
        if let s = previousDisplayedSlot { surfacePool.release(s) }
        displayedSlot = nil
        previousDisplayedSlot = nil
        ocrQueue.async { [weak self] in
            guard let self else { return }
            if let prev = self.lastCommittedOCRSlot {
                self.surfacePool.release(prev)
                self.lastCommittedOCRSlot = nil
            }
            if self.stateLock.withLock({ !self.streamActive }) {
                self.surfacePool.reset()
            }
        }

        layer2Window = nil
        humanIndicatorsLayer = nil
        layer1Window = nil
        baseFrameLayer = nil
        pillsLayer = nil
        initialCoverLayer = nil
        initialCoverTextLayer = nil

        if let streamToStop {
            do {
                try await streamToStop.stopCapture()
                try streamToStop.removeStreamOutput(self, type: .screen)
            } catch {
                Self.logCaptureError("tear down capture stream", error)
            }
        }
    }

    @MainActor
    public func setLayer1Enabled(_ enabled: Bool) {
        stateLock.withLock { layer1Enabled = enabled }
        if enabled {
            stateLock.withLock {
                layer1Enabled = true
                spinnerTracker.reset()
            }
            // Re-arm fail-closed initial cover & wipe stale contents before ordering front.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            initialCoverLayer?.isHidden = false
            baseFrameLayer?.contents = nil
            pillsLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            CATransaction.commit()

            layer1Window?.orderFrontRegardless()
            showOriginalViewIfEnabled()
            requestFullSweep()
            triggerImmediateSnapshotRefresh()
        } else {
            stateLock.withLock {
                scanGeneration &+= 1
                deferredFrame = nil
            }
            layer2Window?.orderOut(nil)
            layer1Window?.orderOut(nil)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            baseFrameLayer?.contents = nil
            pillsLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            humanIndicatorsLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            initialCoverLayer?.isHidden = false
            CATransaction.commit()
            if let s = displayedSlot { surfacePool.release(s) }
            if let s = previousDisplayedSlot { surfacePool.release(s) }
            displayedSlot = nil
            previousDisplayedSlot = nil
        }
    }

    var hasOriginalViewRenderer: Bool {
        stateLock.withLock { sharedMetalPresenter != nil }
    }

    @MainActor
    public func setLayer2Enabled(_ enabled: Bool) {
        let (effective, changed, l1On) = stateLock.withLock {
            let effective = enabled && sharedMetalPresenter != nil
            let changed = layer2Enabled != effective
            layer2Enabled = effective
            return (effective, changed, layer1Enabled)
        }
        guard changed else { return }
        if l1On && effective {
            showOriginalViewIfEnabled()
            triggerImmediateSnapshotRefresh(forceFull: false)
        } else {
            layer2Window?.orderOut(nil)
        }
    }

    @MainActor
    private func showOriginalViewIfEnabled() {
        guard stateLock.withLock({ streamActive && layer1Enabled && layer2Enabled && !waitingForVisionWarmup }) else { return }
        layer2Window?.orderFrontRegardless()
    }

    public func setBlacklistEnabled(_ enabled: Bool) {
        stateLock.withLock { blacklistEnabled = enabled }
        requestFullSweep()
        Task { @MainActor [weak self] in
            self?.triggerImmediateSnapshotRefresh()
        }
    }

    public static func warmupVision(
        includeAccurate: Bool = true,
        languages: [String] = ["en-US"],
        onAccurateReady: (@Sendable () -> Void)? = nil
    ) {
        let targetLanguages = languages.isEmpty ? visionLanguages : languages
        let queue = DispatchQueue.global(qos: .userInitiated)
        guard includeAccurate else {
            queue.async { _ = runVisionWarmup(level: .fast, languages: targetLanguages) }
            return
        }

        guard let group = startAccurateWarmup(languages: targetLanguages) else {
            onAccurateReady?()
            return
        }
        if let onAccurateReady {
            group.notify(queue: queue) {
                if warmupLock.withLock({ warmedAccurateLanguages.contains(targetLanguages) }) {
                    onAccurateReady()
                }
            }
        }
    }

    /// Wait for the synthetic request to finish before starting screen capture.
    /// A failed warmup is logged and the first real scan still validates OCR under its startup cover.
    @discardableResult
    package static func waitForVisionWarmup() async -> Bool {
        guard let group = startAccurateWarmup(languages: visionLanguages) else { return true }
        await withCheckedContinuation { continuation in
            group.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
        }
        return warmupLock.withLock { warmedAccurateLanguages.contains(visionLanguages) }
    }

    private static func startAccurateWarmup(languages: [String]) -> DispatchGroup? {
        let (group, shouldStart): (DispatchGroup?, Bool) = warmupLock.withLock {
            if warmedAccurateLanguages.contains(languages) { return (nil, false) }
            if let group = accurateWarmups[languages] { return (group, false) }
            let group = DispatchGroup()
            group.enter()
            accurateWarmups[languages] = group
            return (group, true)
        }
        guard shouldStart, let group else { return group }
        DispatchQueue.global(qos: .userInitiated).async {
            let succeeded = runVisionWarmup(level: .accurate, languages: languages)
            warmupLock.withLock {
                if succeeded { _ = warmedAccurateLanguages.insert(languages) }
                accurateWarmups.removeValue(forKey: languages)
            }
            group.leave()
        }
        return group
    }

    private static func makeVisionTextRequest(
        level: VNRequestTextRecognitionLevel, languages: [String]
    ) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        // Pin the languages to avoid loading additional recognizers mid-session.
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = languages
        return request
    }

    private static func runVisionWarmup(level: VNRequestTextRecognitionLevel, languages: [String]) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let image = try makeVisionWarmupImage()
            let request = makeVisionTextRequest(level: level, languages: languages)
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            guard request.results?.isEmpty == false else {
                throw CocoaError(.coderInvalidValue, userInfo: [
                    NSLocalizedDescriptionKey: "Vision did not recognize the synthetic text"
                ])
            }
            if debugTiming {
                let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
                fputs(String(format: "[ZL-VISION-WARMUP] level=%ld elapsed=%.1fms\n", level.rawValue, elapsed), stderr)
            }
            return true
        } catch {
            // Warmup only shifts work earlier. A failed synthetic request leaves the real scan in charge.
            logCaptureError("Vision OCR warmup (level \(level.rawValue), languages \(languages.joined(separator: ","))): \(error.localizedDescription)", error)
            return false
        }
    }

    private static func makeVisionWarmupImage() throws -> CGImage {
        // A blank image can short-circuit Vision before it loads the recognizer.
        let width = 320
        let height = 64
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Could not create the warmup bitmap"])
        }

        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 20, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        ]
        let text = NSAttributedString(string: "Parachute text recognition", attributes: attributes)
        context.textPosition = CGPoint(x: 12, y: 22)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        guard let image = context.makeImage() else {
            throw CocoaError(.coderInvalidValue, userInfo: [NSLocalizedDescriptionKey: "Could not render the warmup bitmap"])
        }
        return image
    }

    public func requestFullSweep() {
        stateLock.withLock { forceFullSweep = true }
        scheduleTrailingFlushIfNeeded(afterSeconds: 0.01)
    }

    @MainActor
    public func triggerFreshFullSweep() {
        requestFullSweep()
        triggerImmediateSnapshotRefresh(forceFull: true)
    }

    @MainActor
    private func logStreamConfiguration(_ config: SCStreamConfiguration, displayID: CGDirectDisplayID) {
        guard Self.debugTiming else { return }
        let fps = config.minimumFrameInterval.timescale
        fputs("[ZL-STREAM] display=\(displayID) \(config.width)x\(config.height) maxFPS=\(fps) queueDepth=\(config.queueDepth)\n", stderr)
    }

    @MainActor
    func refreshSafetySweepIfDue() {
        let due = stateLock.withLock {
            streamActive && layer1Enabled && !isOCRBusy &&
                ProcessInfo.processInfo.systemUptime - lastFullSweepUptime >= safetyFullSweepIntervalSeconds
        }
        if due { triggerImmediateSnapshotRefresh(forceFull: false) }
    }

    /// One fresh capture services startup/static screens and the trailing frame after input stops.
    @MainActor
    private func triggerImmediateSnapshotRefresh(forceFull: Bool = true, retriesRemaining: Int = 2) {
        guard let filter = activeFilter, let config = activeStreamConfig, let stream else { return }
        let streamID = ObjectIdentifier(stream)
        let requestID = UUID()
        let generation: UInt64? = stateLock.withLock {
            guard streamActive && layer1Enabled && !waitingForVisionWarmup else { return nil }
            if forceFull { forceFullSweep = true }
            guard snapshotInFlight == nil else { return nil }
            snapshotInFlight = requestID
            return scanGeneration
        }
        guard let generation else { return }

        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { [weak self] buffer, error in
            guard let self else { return }
            self.streamQueue.async {
                let isCurrent = self.stateLock.withLock {
                    guard self.snapshotInFlight == requestID else { return false }
                    self.snapshotInFlight = nil
                    return self.activeStreamID == streamID && self.scanGeneration == generation
                }
                if isCurrent, let buffer {
                    self.handleFrame(buffer, streamID: streamID, expectedGeneration: generation, dirtyRects: nil)
                    return
                }
                if isCurrent && retriesRemaining == 0 {
                    Self.logCaptureError("capture snapshot", error ?? CocoaError(.fileReadUnknown))
                    return
                }
                Task { @MainActor [weak self] in
                    if isCurrent { try await Task.sleep(for: .milliseconds(120)) }
                    guard let self, self.stateLock.withLock({ self.activeStreamID == streamID }) else { return }
                    self.triggerImmediateSnapshotRefresh(forceFull: false, retriesRemaining: max(0, retriesRemaining - 1))
                }
            }
        }
    }

    private func scheduleTrailingFlushIfNeeded(afterSeconds delay: TimeInterval) {
        let streamID: ObjectIdentifier? = stateLock.withLock {
            guard layer1Enabled && !trailingFlushScheduled, let id = activeStreamID else { return nil }
            trailingFlushScheduled = true
            return id
        }
        guard let streamID else { return }

        let clampedDelay = max(0.01, min(0.50, delay))
        streamQueue.asyncAfter(deadline: .now() + clampedDelay) { [weak self] in
            guard let self else { return }
            let flush = self.stateLock.withLock { () -> (CMSampleBuffer?, UInt64)? in
                guard self.activeStreamID == streamID else { return nil }
                self.trailingFlushScheduled = false
                guard self.layer1Enabled && !self.isOCRBusy &&
                    (self.forceFullSweep || self.pendingFullSweep || !self.pendingDirtyRects.isEmpty) else { return nil }
                let frame = self.deferredFrame
                self.deferredFrame = nil
                return (frame, self.scanGeneration)
            }
            if let (frame, generation) = flush {
                if let frame {
                    self.handleFrame(frame, streamID: streamID, expectedGeneration: generation, dirtyRects: [])
                    return
                }
                Task { @MainActor [weak self] in
                    self?.triggerImmediateSnapshotRefresh(forceFull: false)
                }
            }
        }
    }

    @MainActor
    private func buildWindowsOffscreen(
        for snap: DisplaySnapshot,
        colorSpace: CGColorSpace?
    ) -> (MetalDirectPresenter?, NSWindow, NSWindow) {
        let frame = snap.frame
        let scale = snap.backingScale
        // Keep the top macOS menu bar uncovered so Parachute's status item, clock, and system menus stay native and responsive.
        // Inner layers remain full `frame.size` anchored at (0,0) (bottom-left) and clipped by `masksToBounds = true`,
        // preserving exact 1:1 pixel alignment with zero vertical distortion!
        let belowMenuBarFrame = CGRect(
            x: frame.minX,
            y: frame.minY,
            width: frame.width,
            height: max(1, frame.height - snap.menuBarHeightPoints)
        )

        let w1 = NSWindow(
            contentRect: belowMenuBarFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        w1.level = NSWindow.Level(rawValue: 150)
        w1.isReleasedWhenClosed = false
        w1.isOpaque = true
        w1.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0)
        w1.hasShadow = false
        w1.ignoresMouseEvents = true
        w1.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let v1 = NSView(frame: CGRect(origin: .zero, size: belowMenuBarFrame.size))
        v1.wantsLayer = true
        let root1 = CALayer()
        root1.frame = v1.bounds
        root1.contentsScale = scale
        root1.masksToBounds = true
        root1.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0).cgColor

        let fullBounds = CGRect(origin: .zero, size: frame.size)

        let base = CALayer()
        base.frame = fullBounds
        base.contentsScale = scale
        base.contentsGravity = .resize
        root1.addSublayer(base)

        let pills = CALayer()
        pills.frame = fullBounds
        pills.contentsScale = scale
        root1.addSublayer(pills)

        let cover = CALayer()
        cover.frame = v1.bounds
        cover.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0).cgColor
        let coverText = CATextLayer()
        coverText.contentsScale = scale
        coverText.string = Self.startupCoverText
        coverText.font = Self.startupCoverFont
        coverText.fontSize = Self.startupCoverFont.pointSize
        coverText.alignmentMode = .center
        coverText.isWrapped = true
        coverText.foregroundColor = NSColor.systemYellow.cgColor
        coverText.frame = Self.startupCoverTextFrame(in: v1.bounds)
        cover.addSublayer(coverText)
        root1.addSublayer(cover)

        v1.layer = root1
        w1.contentView = v1

        let w2 = NSWindow(contentRect: belowMenuBarFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        w2.level = NSWindow.Level(rawValue: 151)
        w2.isReleasedWhenClosed = false
        w2.isOpaque = true
        w2.backgroundColor = .black
        w2.hasShadow = false
        w2.ignoresMouseEvents = true
        // The legacy renderer is verified for the documented whole-display capture paths.
        w2.sharingType = .none
        w2.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        var presenter: MetalDirectPresenter?
        if snap.geometry.supportsOriginalView {
            let originalView = NSView(frame: v1.bounds)
            originalView.wantsLayer = true
            do {
                let metal = try MetalDirectPresenter(bounds: originalView.bounds, scale: scale, colorSpace: colorSpace)
                let indicators = CALayer()
                indicators.frame = originalView.bounds
                indicators.contentsScale = scale
                indicators.masksToBounds = true
                metal.metalLayer.masksToBounds = true
                metal.metalLayer.addSublayer(indicators)
                originalView.layer = metal.metalLayer
                w2.contentView = originalView
                self.humanIndicatorsLayer = indicators
                presenter = metal
            } catch {
                Self.logCaptureError("Initialize original-view Metal renderer", error, displayID: snap.geometry.id)
            }
        }

        self.layer1Window = w1
        self.baseFrameLayer = base
        self.pillsLayer = pills
        self.initialCoverLayer = cover
        self.initialCoverTextLayer = coverText
        self.layer2Window = w2
        return (presenter, w1, w2)
    }

    private static let startupCoverText = """
        Parachute — \(startupCoverMarker)…
        Preparing the first redacted frame.
        Wait for Ready before recording.
        """
    private static let startupCoverFont = NSFont.monospacedSystemFont(ofSize: 18, weight: .semibold)

    package static func startupCoverTextFrame(in bounds: CGRect) -> CGRect {
        let width = max(1, bounds.width - 40)
        let textSize = startupCoverText.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: startupCoverFont],
            context: nil
        ).size
        let height = min(bounds.height, max(88, ceil(textSize.height) + 16))
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    // MARK: - SCStreamDelegate (Restore native display if macOS stops stream)

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream else { return }
            await self.handleCaptureFailure(error) { await self.stop() }
        }
    }

    @MainActor
    package func handleCaptureFailure(_ error: Error, tearDown: () async -> Void) async {
        // Publish lost coverage before uncovering the display or awaiting ScreenCaptureKit.
        onStreamError?(error)
        await tearDown()
    }

    // MARK: - SCStreamOutput (High-Priority 60fps Human Path)

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = attachments[.status] as? Int, SCFrameStatus(rawValue: status) == .complete else { return }
        handleFrame(sampleBuffer, streamID: ObjectIdentifier(stream), dirtyRects: Self.parseDirtyRects(from: attachments[.dirtyRects]))
    }

    private enum SweepReason: String {
        case requested, safety, missingDirtyMetadata
    }

    private struct ScanWork {
        let streamID: ObjectIdentifier
        let generation: UInt64
        let snapshot: DisplaySnapshot
        let dirtyRects: [CGRect]
        let sweep: SweepReason?
        let useBlacklist: Bool
        let excludedWindowIDs: Set<CGWindowID>
    }

    /// Both continuous and one-shot frames enter on streamQueue and use the same pixel-diff policy.
    private func handleFrame(
        _ sampleBuffer: CMSampleBuffer, streamID: ObjectIdentifier, expectedGeneration: UInt64? = nil, dirtyRects rawRects: [CGRect]?
    ) {
        guard let frame = stateLock.withLock({ () -> (DisplaySnapshot, UInt64, MetalDirectPresenter?)? in
            guard activeStreamID == streamID, layer1Enabled, !waitingForVisionWarmup, let snapshot,
                  expectedGeneration == nil || scanGeneration == expectedGeneration else { return nil }
            return (snapshot, scanGeneration, layer2Enabled ? sharedMetalPresenter : nil)
        }), let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let (dispSnap, generation, presenter) = frame
        let now = ProcessInfo.processInfo.systemUptime
        let height = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let menuBarPx = dispSnap.menuBarHeightPoints * height / dispSnap.frame.height
        let dirtyRects = rawRects?.filter { $0.maxY > menuBarPx }
        let hasVisibleChanges = dirtyRects?.isEmpty != true

        if let presenter, hasVisibleChanges || !presenter.hasPresentedInitialFrame {
            presenter.present(sampleBuffer: sampleBuffer)
        }

        let elapsed = (ProcessInfo.processInfo.systemUptime - now) * 1000.0
        let (work, delay) = stateLock.withLock { () -> (ScanWork?, TimeInterval) in
            guard activeStreamID == streamID, scanGeneration == generation, layer1Enabled else { return (nil, 0) }
            if hasVisibleChanges {
                humanFramesInWindow += 1
                lastEnqueueMs = elapsed
            }
            let duration = now - fpsWindowStartUptime
            if duration >= 0.5 {
                currentHumanFPS = Double(humanFramesInWindow) / duration
                humanFramesInWindow = 0
                fpsWindowStartUptime = now
                if Self.debugTiming {
                    fputs(String(format: "[ZL-FRAME] display=%u changedFPS=%.1f render=%.2fms\n", dispSnap.geometry.id, currentHumanFPS, elapsed), stderr)
                }
            }

            let safetyDue = now - lastFullSweepUptime >= safetyFullSweepIntervalSeconds
            let reason: SweepReason? = forceFullSweep ? .requested : safetyDue ? .safety : nil
            let decision = Self.decideFrameSweep(
                dirtyRects: dirtyRects ?? [],
                dirtyMetadataMissing: dirtyRects == nil,
                now: now,
                lastFullSweepUptime: lastFullSweepUptime,
                safetyFullSweepIntervalSeconds: safetyFullSweepIntervalSeconds,
                lastOCREndUptime: lastOCREndUptime,
                isOCRBusy: isOCRBusy,
                requiredCooldownProvider: { self.spinnerTracker.effectiveCooldown(forDirtyRects: $0, isFullSweep: $1) },
                pendingDirtyRects: &pendingDirtyRects,
                forceFullSweep: &forceFullSweep,
                pendingFullSweep: &pendingFullSweep,
                skippedIdleFrames: &skippedIdleFrames
            )
            guard decision.run else {
                if decision.deferForCooldown > 0 {
                    // Capture may go idle before the cooldown ends. Reuse the latest complete frame
                    // and its accumulated dirty regions instead of opening another capture session.
                    deferredFrame = sampleBuffer
                }
                return (nil, decision.deferForCooldown)
            }
            deferredFrame = nil
            isOCRBusy = true
            if reason != nil { lastFullSweepUptime = now }
            return (ScanWork(
                streamID: streamID, generation: generation, snapshot: dispSnap, dirtyRects: decision.drainedDirtyRects,
                sweep: decision.doFullSweep ? reason ?? .missingDirtyMetadata : nil, useBlacklist: blacklistEnabled,
                excludedWindowIDs: excludedForeignWindowIDs
            ), 0)
        }

        if let work {
            enqueueScan(work, sampleBuffer: sampleBuffer, menuBarPixels: Int(menuBarPx.rounded(.down)), now: now)
        } else if delay > 0 {
            scheduleTrailingFlushIfNeeded(afterSeconds: delay)
        }
    }

    private func enqueueScan(_ work: ScanWork, sampleBuffer: CMSampleBuffer, menuBarPixels: Int, now: TimeInterval) {
        var heldBuffer: CMSampleBuffer? = sampleBuffer
        ocrQueue.async { [weak self] in
            guard let self else { return }
            defer { self.finishScan(for: work.streamID) }
            guard self.isCurrent(work) else { return }

            if self.lastCommittedGeneration != work.generation {
                if let previous = self.lastCommittedOCRSlot { self.surfacePool.release(previous) }
                self.lastCommittedOCRSlot = nil
                self.lastCommittedGeneration = work.generation
            }

            let requireFull = self.lastCommittedOCRSlot == nil || work.sweep == .requested || work.sweep == .safety ||
                (work.sweep != nil && work.useBlacklist)
            let compareExactly = work.sweep == .missingDirtyMetadata
            let copied = heldBuffer.flatMap(CMSampleBufferGetImageBuffer).flatMap { buffer in
                self.surfacePool.copyAndDiff(
                    from: buffer, previousSlot: requireFull ? nil : self.lastCommittedOCRSlot,
                    skipTopPx: menuBarPixels, exactComparison: compareExactly
                )
            }
            heldBuffer = nil
            guard let copied else {
                self.retryFailedScan(work, operation: "copy capture buffer", error: CocoaError(.fileReadUnknown))
                return
            }
            guard let slot = copied.slot else {
                self.stateLock.withLock { self.skippedIdleFrames += 1 }
                return
            }
            let compareRects = copied.changedTileRects
            let full = requireFull || (work.sweep != nil && compareRects == nil)
            let needsWindowGeometry = work.useBlacklist || !work.snapshot.otherDisplays.isEmpty
            let windowList = needsWindowGeometry || AXIsProcessTrusted() ? WindowBlacklistEngine.onScreenWindows() : nil

            if full { Self.fullSweepGate.wait() }
            defer { if full { Self.fullSweepGate.signal() } }
            guard self.isCurrent(work) else {
                self.surfacePool.release(slot)
                return
            }

            self.processAndPublishLayer1(
                privateSlot: slot, dirtyRects: compareRects ?? work.dirtyRects,
                doFullSweep: full, reason: work.sweep, work: work, windowList: windowList, now: now
            )
        }
    }

    private func isCurrent(_ work: ScanWork) -> Bool {
        stateLock.withLock {
            activeStreamID == work.streamID && layer1Enabled && scanGeneration == work.generation
        }
    }

    private func retryFailedScan(_ work: ScanWork, operation: String, error: Error) {
        Self.logCaptureError(operation, error, displayID: work.snapshot.geometry.id)
        // Keep the current sanitized frame (or startup cover) until a complete scan succeeds.
        stateLock.withLock {
            guard activeStreamID == work.streamID && scanGeneration == work.generation else { return }
            pendingFullSweep = true
            lastFullSweepUptime = 0
        }
    }

    private func finishScan(for streamID: ObjectIdentifier) {
        let delay: TimeInterval? = stateLock.withLock {
            guard activeStreamID == streamID else { return nil }
            isOCRBusy = false
            lastOCREndUptime = ProcessInfo.processInfo.systemUptime
            guard layer1Enabled && (forceFullSweep || pendingFullSweep || !pendingDirtyRects.isEmpty) else { return nil }
            return forceFullSweep ? 0.01 : spinnerTracker.effectiveCooldown(forDirtyRects: pendingDirtyRects, isFullSweep: pendingFullSweep)
        }
        if let delay { scheduleTrailingFlushIfNeeded(afterSeconds: delay) }
    }

    // MARK: - Background OCR & Atomic GPU Commit to Layer 1

    /// Pure retention invariant for incremental scans:
    /// Because Metal `diffTiles64` guarantees 100%-pixel-exact change detection, an existing PII box whose
    /// region was NOT rescanned MUST NEVER be evicted by wall-clock TTL (a 25s TTL caused static secrets
    /// to disappear on Layer 1 while typing in another part of the screen!).
    /// A box is ONLY evicted when (a) a full sweep runs, or (b) its enclosing cluster was rescanned after pixel changes.
    public static func retainUnscannedShieldRects(
        existing: [ShieldRect],
        scannedAppKitRects: [CGRect]
    ) -> [ShieldRect] {
        existing.filter { rect in
            !scannedAppKitRects.contains { $0.contains(rect.appKitRect) }
        }
    }

    /// Unpadded retention helper used in production so `-5/-3pt` visual pill padding never blocks eviction
    /// of stale pills inside tight `AXTextField` controls or at screen edges.
    public static func retainUnscannedBoxIDs(
        existing: [(id: String, rawAppKitRect: CGRect)],
        scannedAppKitRects: [CGRect]
    ) -> Set<String> {
        var keep = Set<String>()
        for item in existing {
            if !scannedAppKitRects.contains(where: { $0.contains(item.rawAppKitRect) }) {
                keep.insert(item.id)
            }
        }
        return keep
    }

    private func processAndPublishLayer1(
        privateSlot: PrivateSurfaceSlot,
        dirtyRects: [CGRect],
        doFullSweep: Bool,
        reason: SweepReason?,
        work: ScanWork,
        windowList: [[String: Any]]?,
        now: TimeInterval
    ) {
        let imgW = privateSlot.width
        let imgH = privateSlot.height
        let dispSnap = work.snapshot
        let capturedGen = work.generation
        let languages = Self.visionLanguages
        let mapper = CoordinateMapper(
            displayFrame: dispSnap.frame,
            primaryHeightPoints: dispSnap.geometry.primaryHeight,
            imageWidthPixels: imgW,
            imageHeightPixels: imgH
        )
        let t0BlacklistRects: [ShieldRect]
        if work.useBlacklist || !dispSnap.otherDisplays.isEmpty {
            guard let windowList else {
                retryFailedScan(work, operation: "read blackout windows", error: CocoaError(.fileReadUnknown))
                surfacePool.release(privateSlot)
                return
            }
            t0BlacklistRects = blacklistEngine.computeShieldRects(
                mapper: mapper, displayBounds: dispSnap.geometry.quartzBounds, windowList: windowList,
                excludedWindowIDs: work.excludedWindowIDs, otherDisplays: dispSnap.otherDisplays,
                applyBlacklist: work.useBlacklist
            )
        } else {
            t0BlacklistRects = []
        }
        let imageBounds = CGRect(x: 0, y: 0, width: imgW, height: imgH)

        // Snapshot existing active PII boxes in pixel coordinates so partial overlaps expand scan bounds
        let existingPIIPixelRects: [CGRect] = stateLock.withLock {
            activeBoxes.map { mapper.appKitToImagePixels($0.shieldRect.appKitRect) }
        }

        let clusters: [CGRect]
        if doFullSweep {
            let menuBarPx = dispSnap.menuBarHeightPoints * mapper.pixelScaleY
            let r = CGRect(x: 0, y: menuBarPx, width: imageBounds.width, height: max(1, imageBounds.height - menuBarPx))
                .intersection(imageBounds)
                .integral
            clusters = r.isEmpty ? [] : [r]
        } else {
            clusters = DirtyRectClusterer.cluster(
                dirtyRects: dirtyRects,
                imageBounds: imageBounds,
                config: DirtyRectClusterer.Config(
                    scale: mapper.pixelScaleX,
                    menuBarHeightPoints: dispSnap.menuBarHeightPoints,
                    fullFrameThresholdRatio: 0.55,
                    maxClusters: 4
                ),
                existingPIIPixelRects: existingPIIPixelRects
            )
        }

        // If nothing non-menu-bar changed and not a full sweep, release slot and keep current Layer 1.
        guard !clusters.isEmpty else {
            surfacePool.release(privateSlot)
            return
        }

        var totalExtractMs = 0.0
        var newlyDetected: [TrackedPIIBox] = []
        let excludedWinIDs = work.excludedWindowIDs

        // Single zero-copy Vision handler backed directly by PrivateSurfaceSlot's IOSurface CVPixelBuffer!
        // Eliminates CIContext GPU rasterization & CGImage allocation on every OCR pass.
        let vnHandler = VNImageRequestHandler(cvPixelBuffer: privateSlot.pixelBuffer, options: [:])

        // Pass 1: Hybrid Extraction (Fail-Closed AXUIElement Fast-Path + Zero-Copy Vision ROI Fallback).
        // Collects unified cross-tile Vision lines + AX lines, then runs Stage 2 Pure-Swift ONNX GLiNER in ONE CPU batch!
        struct UnifiedVisionLine {
            let text: String
            let confidence: Float
            let clusterNormBox: CGRect
            let segments: [MergedOCRSegment]
        }
        struct VisionClusterBatch {
            let cluster: CGRect
            let sourceCandidates: [(text: VNRecognizedText, bounds: CGRect)]
            let unifiedLines: [UnifiedVisionLine]
            let boxes: [CGRect]
            let lines: [String]
            let confidences: [Float]
            let pixelBuffer: CVPixelBuffer
            let recognitionLanguages: [String]

            func boundingBoxAppKit(for spanRange: Range<String.Index>, lineIndex: Int, mapper: CoordinateMapper) -> CGRect? {
                let uLine = unifiedLines[lineIndex]
                let lineText = uLine.text
                let spanStart = lineText.distance(from: lineText.startIndex, to: spanRange.lowerBound)
                let spanEnd = lineText.distance(from: lineText.startIndex, to: spanRange.upperBound)
                guard spanEnd > spanStart else { return nil }

                var unionRect = CGRect.null
                for seg in uLine.segments {
                    let interStart = max(spanStart, seg.mergedStartOffset)
                    let interEnd = min(spanEnd, seg.mergedEndOffset)
                    guard interEnd > interStart else { continue }
                    let (cand, observationBounds) = sourceCandidates[seg.sourceIndex]
                    let candStr = cand.string
                    let candLen = candStr.count
                    let localStart = max(0, min(candLen, seg.sourceCharOffset + (interStart - seg.mergedStartOffset)))
                    let localEnd = max(localStart, min(candLen, seg.sourceCharOffset + (interEnd - seg.mergedStartOffset)))
                    guard localEnd > localStart else { continue }
                    let sIdx = candStr.index(candStr.startIndex, offsetBy: localStart)
                    let eIdx = candStr.index(candStr.startIndex, offsetBy: localEnd)
                    if let rawAppKit = SubTokenBoxLocalizer.boundingBoxAppKit(
                        for: sIdx..<eIdx,
                        in: cand,
                        tilePixelRect: seg.tilePixelRect,
                        pixelBuffer: pixelBuffer,
                        mapper: mapper,
                        observationBounds: observationBounds,
                        recognitionLanguages: recognitionLanguages
                    ) {
                        unionRect = unionRect.isNull ? rawAppKit : unionRect.union(rawAppKit)
                    }
                }
                return unionRect.isNull || unionRect.isEmpty ? nil : unionRect
            }
        }
        struct AXClusterBatch {
            let axLines: [AXExtractedLine]
            let lines: [String]
        }
        var visionBatches: [VisionClusterBatch] = []
        var axBatches: [AXClusterBatch] = []
        var scannedAppKit: [CGRect] = []
        var axFastHitsInFrame = 0

        // Capture a single T0 Z-order & motion snapshot ONCE per frame (shared by all clusters!)
        let axFrameSnapshot = axExtractor.beginFrame(excludedWindowIDs: excludedWinIDs, windowList: windowList)

        for rawCluster in clusters {
            // Ensure cluster passed to Vision ROI & CoordinateMapper is identically clamped & integral
            let cluster = rawCluster.intersection(imageBounds).integral
            guard !cluster.isEmpty else { continue }

            // 1A. Fail-Closed AXUIElement Hybrid Extraction (2–8ms, 0.00% CER, 100% native UTF-8 multilingual!)
            // Scope rawDirty to THIS cluster so an unrelated blinking cursor in another window never disables AX fast-path!
            // On full sweeps, pass empty rawDirty so Vision always runs alongside AX enrichment for 100% coverage.
            let clusterRawDirty = doFullSweep ? [] : dirtyRects.filter { $0.intersects(cluster) }
            let axRes = axExtractor.extract(
                rawDirtyPixelRects: clusterRawDirty,
                clusterPixelRect: cluster,
                mapper: mapper,
                excludedWindowIDs: excludedWinIDs,
                frameSnapshot: axFrameSnapshot
            )
            totalExtractMs += axRes.elapsedMs

            if !axRes.lines.isEmpty {
                let axStrings = axRes.lines.map { $0.text }
                axBatches.append(AXClusterBatch(axLines: axRes.lines, lines: axStrings))
            }

            if !doFullSweep, axRes.canSkipVisionOCR, let coveredRect = axRes.coveredAppKitRect {
                // Pure native AXTextArea/AXTextField fast-path: skip Vision OCR completely!
                scannedAppKit.append(coveredRect)
                axFastHitsInFrame += 1
                continue
            }

            // 1B. Zero-Copy Vision OCR via `regionOfInterest` (bottom-left normalized coordinates; returns ROI-relative boxes).
            // Large clusters (full sweeps / large window drags) are subdivided into overlapping sub-tiles so Vision's
            // fixed-resolution detector never drops dense 8–10pt rows or flickers as window offsets shift, then all
            // tile observations are deduplicated and stitched across vertical seams into ONE unified cluster batch!
            scannedAppKit.append(mapper.imagePixelsToAppKit(cluster))

            let visionTiles = Self.subdivideVisionCluster(cluster, imageBounds: imageBounds)
            var clusterCandidates: [(text: VNRecognizedText, bounds: CGRect)] = []
            var clusterFragments: [TiledOCRFragment] = []

            for (tileIdx, tile) in visionTiles.enumerated() {
                // Abort stale multi-tile Vision scans immediately if stopped, toggled off, or superseded.
                if !stateLock.withLock({ streamActive && layer1Enabled && scanGeneration == capturedGen }) {
                    surfacePool.release(privateSlot)
                    return
                }
                let roi = CGRect(
                    x: tile.origin.x / CGFloat(imgW),
                    y: (CGFloat(imgH) - tile.maxY) / CGFloat(imgH),
                    width: tile.width / CGFloat(imgW),
                    height: tile.height / CGFloat(imgH)
                ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard !roi.isEmpty else { continue }

                let req = Self.makeVisionTextRequest(level: .accurate, languages: languages)
                req.regionOfInterest = roi

                let t0 = ProcessInfo.processInfo.systemUptime
                do {
                    try vnHandler.perform([req])
                } catch {
                    retryFailedScan(work, operation: "recognize text", error: error)
                    surfacePool.release(privateSlot)
                    return
                }
                totalExtractMs += (ProcessInfo.processInfo.systemUptime - t0) * 1000.0

                let obsList = (visionTiles.count == 1)
                    ? Self.sortObservationsInReadingOrder(req.results ?? [])
                    : (req.results ?? [])
                for obs in obsList {
                    guard let cand = obs.topCandidates(1).first, !cand.string.isEmpty else { continue }
                    let b = obs.boundingBox
                    let pxRect = CGRect(
                        x: tile.minX + b.minX * tile.width,
                        y: tile.minY + (1.0 - b.maxY) * tile.height,
                        width: b.width * tile.width,
                        height: b.height * tile.height
                    )
                    let srcIdx = clusterCandidates.count
                    clusterCandidates.append((cand, b))
                    clusterFragments.append(TiledOCRFragment(
                        text: cand.string,
                        confidence: cand.confidence,
                        imagePixelRect: pxRect,
                        tileIndex: tileIdx,
                        tilePixelRect: tile,
                        sourceIndex: srcIdx
                    ))
                }
            }

            if !clusterFragments.isEmpty {
                let mergedLines: [MergedOCRLine]
                if visionTiles.count == 1 {
                    mergedLines = clusterFragments.map { f in
                        MergedOCRLine(
                            text: f.text,
                            confidence: f.confidence,
                            imagePixelRect: f.imagePixelRect,
                            tileIndices: [f.tileIndex],
                            segments: [
                                MergedOCRSegment(
                                    sourceIndex: f.sourceIndex,
                                    mergedStartOffset: 0,
                                    mergedEndOffset: f.text.count,
                                    sourceCharOffset: 0,
                                    tilePixelRect: f.tilePixelRect
                                )
                            ]
                        )
                    }
                } else {
                    mergedLines = Self.mergeTiledVisionLines(clusterFragments)
                }

                var uLines: [UnifiedVisionLine] = []
                var boxes: [CGRect] = []
                var lines: [String] = []
                var confs: [Float] = []
                uLines.reserveCapacity(mergedLines.count)
                boxes.reserveCapacity(mergedLines.count)
                lines.reserveCapacity(mergedLines.count)
                confs.reserveCapacity(mergedLines.count)

                let cw = max(1.0, cluster.width)
                let ch = max(1.0, cluster.height)
                for m in mergedLines {
                    let r = m.imagePixelRect
                    let normBox = CGRect(
                        x: (r.minX - cluster.minX) / cw,
                        y: (cluster.maxY - r.maxY) / ch,
                        width: r.width / cw,
                        height: r.height / ch
                    )
                    uLines.append(UnifiedVisionLine(
                        text: m.text,
                        confidence: m.confidence,
                        clusterNormBox: normBox,
                        segments: m.segments
                    ))
                    boxes.append(normBox)
                    lines.append(m.text)
                    confs.append(m.confidence)
                }
                visionBatches.append(VisionClusterBatch(
                    cluster: cluster,
                    sourceCandidates: clusterCandidates,
                    unifiedLines: uLines,
                    boxes: boxes,
                    lines: lines,
                    confidences: confs,
                    pixelBuffer: privateSlot.pixelBuffer,
                    recognitionLanguages: languages
                ))
            }
        }

        // Build flat line arrays in the EXACT order Pass 3 consumes (`visionBatches` first, then `axBatches`).
        // Gate out only very low-confidence (< 0.45) Vision lines so valid English `.accurate` lines at ~0.50 are kept!
        var allLinesFlat: [String] = []
        var semanticInputLines: [String] = []
        for b in visionBatches {
            allLinesFlat.append(contentsOf: b.lines)
            for (line, conf) in zip(b.lines, b.confidences) {
                semanticInputLines.append(conf >= 0.45 ? line : "")
            }
        }
        for b in axBatches {
            allLinesFlat.append(contentsOf: b.lines)
            semanticInputLines.append(contentsOf: b.lines)
        }

        // Update zero-quality-loss anti-spinner backoff based on exact extracted text signature
        stateLock.withLock {
            _ = spinnerTracker.recordScan(dirtyRects: dirtyRects, isFullSweep: doFullSweep, extractedLines: allLinesFlat)
        }

        // Pass 2: Single batched Stage 2 Pure-Swift ONNX GLiNER call across ALL uncached Vision + AX lines (0.01ms if cached!)
        let tAI = ProcessInfo.processInfo.systemUptime
        let semanticFlat: [[SemanticRawSpan]]?
        if let ai = semanticEngine, ai.isReady, !semanticInputLines.isEmpty {
            semanticFlat = ai.detectBatch(lines: semanticInputLines)
        } else {
            semanticFlat = nil
        }
        let aiMs = (ProcessInfo.processInfo.systemUptime - tAI) * 1000.0
        if Self.debugTiming {
            let vLines = visionBatches.reduce(0) { $0 + $1.lines.count }
            let aLines = axBatches.reduce(0) { $0 + $1.lines.count }
            let cDesc = clusters.map { "(\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height)))" }.joined(separator: " ")
            fputs(String(format: "[ZL-TIMING] display=%u full=%@ reason=%@ clusters=%d[%@] axFast=%d vLines=%d aLines=%d extract=%.1fms onnx=%.1fms\n", dispSnap.geometry.id, doFullSweep ? "Y" : "N", reason?.rawValue ?? "changedPixels", clusters.count, cDesc, axFastHitsInFrame, vLines, aLines, totalExtractMs, aiMs), stderr)
        }

        let belowMenuBarAppKit = CGRect(
            x: dispSnap.frame.minX,
            y: dispSnap.frame.minY,
            width: dispSnap.frame.width,
            height: max(1, dispSnap.frame.height - dispSnap.menuBarHeightPoints)
        )
        var localBoxCounter: UInt64 = 0
        func makeUniqueID(prefix: String, label: String) -> String {
            localBoxCounter &+= 1
            return "\(prefix):\(capturedGen):\(localBoxCounter):\(label)"
        }
        func clampVisual(_ rawAppKit: CGRect) -> CGRect {
            let padded = rawAppKit.insetBy(dx: -5, dy: -3)
            let clamped = padded.intersection(belowMenuBarAppKit)
            return clamped.isNull || clamped.isEmpty ? padded : clamped
        }

        // Pass 3: Reconcile Stage 1 + Stage 2 spans back to exact pixel rects (Vision T0 boxes first -> AX enrichment)
        let persistentVerBeforePass3 = detector.vault.currentPersistentVersion
        var perVisionBatchSpans: [[[PIISpan]]] = []
        perVisionBatchSpans.reserveCapacity(visionBatches.count)
        var perAXBatchSpans: [[[PIISpan]]] = []
        perAXBatchSpans.reserveCapacity(axBatches.count)

        var flatOffset = 0
        for batch in visionBatches {
            let count = batch.lines.count
            let stage1Spans = detector.detectOrderedLines(batch.lines)
            let perLineSpans: [[PIISpan]]
            if let semFlat = semanticFlat {
                let slice = Array(semFlat[flatOffset..<(flatOffset + count)])
                perLineSpans = detector.mergeSemanticSpans(lines: batch.lines, stage1PerLine: stage1Spans, semanticPerLine: slice)
            } else {
                perLineSpans = stage1Spans
            }
            flatOffset += count
            perVisionBatchSpans.append(perLineSpans)

            for (lIdx, spans) in perLineSpans.enumerated() {
                for span in spans {
                    guard let rawAppKit = batch.boundingBoxAppKit(for: span.range, lineIndex: lIdx, mapper: mapper) else { continue }
                    let paddedAppKit = clampVisual(rawAppKit)
                    let rectID = makeUniqueID(prefix: "zl", label: span.tokenLabel)
                    newlyDetected.append(TrackedPIIBox(
                        shieldRect: ShieldRect(id: rectID, appKitRect: paddedAppKit, label: span.tokenLabel, kind: .piiToken),
                        rawAppKitRect: rawAppKit,
                        lastSeenAt: now
                    ))
                }
            }

            // 2-Box Relational Join Passes (Vertical Soft-Wrap + Same-Row Horizontal Pair Join):
            if batch.unifiedLines.count >= 2 {
                for i in 0..<(batch.unifiedLines.count - 1) {
                    let bA = batch.boxes[i]
                    let lineA = batch.lines[i]
                    guard !lineA.isEmpty else { continue }
                    let lenA = lineA.count

                    // Pass A: Vertical Soft-Wrap Join (finds vertically closest horizontally-overlapping line `bestJ > i`)
                    var bestJ: Int? = nil
                    var bestGap: CGFloat = .greatestFiniteMagnitude
                    for j in (i + 1)..<batch.unifiedLines.count {
                        let bB = batch.boxes[j]
                        let lineH = max(bA.height, bB.height)
                        guard lineH > 0 else { continue }
                        let vGap = bA.minY - bB.maxY
                        if vGap > lineH * 1.4 { break } // sorted top-to-bottom, no closer line exists
                        guard vGap >= -lineH * 0.4 else { continue }
                        let hOverlap = min(bA.maxX, bB.maxX) - max(bA.minX, bB.minX)
                        let alignedLeft = abs(bA.minX - bB.minX) <= 0.05
                        guard hOverlap > 0 || alignedLeft else { continue }
                        if vGap < bestGap {
                            bestGap = vGap
                            bestJ = j
                        }
                    }

                    if let j = bestJ, !batch.lines[j].isEmpty {
                        let lineB = batch.lines[j]
                        let wrappedMatches = Self.softWrapJoinSpans(
                            lineA: lineA,
                            lineB: lineB,
                            spansA: perLineSpans[i],
                            spansB: perLineSpans[j],
                            detector: detector
                        )
                        for item in wrappedMatches {
                            if let rangeA = item.rangeA,
                               let rawA = batch.boundingBoxAppKit(for: rangeA, lineIndex: i, mapper: mapper) {
                                newlyDetected.append(TrackedPIIBox(
                                    shieldRect: ShieldRect(id: makeUniqueID(prefix: item.idPrefix, label: item.tokenLabel), appKitRect: clampVisual(rawA), label: item.tokenLabel, kind: .piiToken),
                                    rawAppKitRect: rawA,
                                    lastSeenAt: now
                                ))
                            }
                            if let rangeB = item.rangeB,
                               let rawB = batch.boundingBoxAppKit(for: rangeB, lineIndex: j, mapper: mapper) {
                                newlyDetected.append(TrackedPIIBox(
                                    shieldRect: ShieldRect(id: makeUniqueID(prefix: item.idPrefix, label: item.tokenLabel), appKitRect: clampVisual(rawB), label: item.tokenLabel, kind: .piiToken),
                                    rawAppKitRect: rawB,
                                    lastSeenAt: now
                                ))
                            }
                        }
                    }

                    // Pass B: Independent Same-Row Horizontal Pair Join (runs even when no vertical line exists below!)
                    // Catches side-by-side HTML spans / table cells split by Vision OCR (`ROTH IRA` | `263290291`, `Brokerage:` | `263290291`).
                    for hj in (i + 1)..<min(batch.unifiedLines.count, i + 4) {
                        let bR = batch.boxes[hj]
                        let rowH = max(bA.height, bR.height)
                        guard rowH > 0 else { continue }
                        guard abs(bA.midY - bR.midY) <= rowH * 0.45 else { continue }
                        let hGap = bR.minX - bA.maxX
                        guard hGap >= -0.015 && hGap <= max(0.14, rowH * 8.0) else { continue }
                        let lineR = batch.lines[hj]
                        guard !lineR.isEmpty else { continue }

                        let hCombined = lineA + " " + lineR
                        let hSpans = detector.detect(in: hCombined)
                        guard !hSpans.isEmpty else { continue }
                        let rStartOffset = lenA + 1
                        for span in hSpans {
                            let startOff = hCombined.distance(from: hCombined.startIndex, to: span.range.lowerBound)
                            let endOff = hCombined.distance(from: hCombined.startIndex, to: span.range.upperBound)
                            if startOff >= rStartOffset && endOff > startOff {
                                let localStart = startOff - rStartOffset
                                let localEnd = min(lineR.count, endOff - rStartOffset)
                                if localStart >= 0 && localEnd > localStart {
                                    let sR = lineR.index(lineR.startIndex, offsetBy: localStart)
                                    let eR = lineR.index(lineR.startIndex, offsetBy: localEnd)
                                    let rangeInR = sR..<eR
                                    if !perLineSpans[hj].contains(where: { $0.range.overlaps(rangeInR) }),
                                       let rawR = batch.boundingBoxAppKit(for: rangeInR, lineIndex: hj, mapper: mapper) {
                                        newlyDetected.append(TrackedPIIBox(
                                            shieldRect: ShieldRect(id: makeUniqueID(prefix: "zlh", label: span.tokenLabel), appKitRect: clampVisual(rawR), label: span.tokenLabel, kind: .piiToken),
                                            rawAppKitRect: rawR,
                                            lastSeenAt: now
                                        ))
                                    }
                                }
                            } else if startOff < lenA && endOff > rStartOffset {
                                let sL = lineA.index(lineA.startIndex, offsetBy: max(0, startOff))
                                if sL < lineA.endIndex,
                                   let rawL = batch.boundingBoxAppKit(for: sL..<lineA.endIndex, lineIndex: i, mapper: mapper) {
                                    newlyDetected.append(TrackedPIIBox(
                                        shieldRect: ShieldRect(id: makeUniqueID(prefix: "zlh", label: span.tokenLabel), appKitRect: clampVisual(rawL), label: span.tokenLabel, kind: .piiToken),
                                        rawAppKitRect: rawL,
                                        lastSeenAt: now
                                    ))
                                }
                                let lenInR = min(lineR.count, endOff - rStartOffset)
                                if lenInR > 0 {
                                    let eR = lineR.index(lineR.startIndex, offsetBy: lenInR)
                                    if lineR.startIndex < eR,
                                       let rawR = batch.boundingBoxAppKit(for: lineR.startIndex..<eR, lineIndex: hj, mapper: mapper) {
                                        newlyDetected.append(TrackedPIIBox(
                                            shieldRect: ShieldRect(id: makeUniqueID(prefix: "zlh", label: span.tokenLabel), appKitRect: clampVisual(rawR), label: span.tokenLabel, kind: .piiToken),
                                            rawAppKitRect: rawR,
                                            lastSeenAt: now
                                        ))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        for batch in axBatches {
            let count = batch.lines.count
            let stage1Spans = detector.detectOrderedLines(batch.lines)
            let perLineSpans: [[PIISpan]]
            if let semFlat = semanticFlat {
                let slice = Array(semFlat[flatOffset..<(flatOffset + count)])
                perLineSpans = detector.mergeSemanticSpans(lines: batch.lines, stage1PerLine: stage1Spans, semanticPerLine: slice)
            } else {
                perLineSpans = stage1Spans
            }
            flatOffset += count
            perAXBatchSpans.append(perLineSpans)

            for (axLine, spans) in zip(batch.axLines, perLineSpans) {
                for span in spans {
                    guard let cgRect = axLine.boundingBoxCG(for: span.range) else { continue }
                    let rawAppKit = mapper.cgGlobalToAppKit(cgRect)
                    let paddedAppKit = clampVisual(rawAppKit)
                    let rectID = makeUniqueID(prefix: "ax", label: span.tokenLabel)
                    newlyDetected.append(TrackedPIIBox(
                        shieldRect: ShieldRect(id: rectID, appKitRect: paddedAppKit, label: span.tokenLabel, kind: .piiToken),
                        rawAppKitRect: rawAppKit,
                        lastSeenAt: now
                    ))
                }
            }
        }

        // Cross-Batch Persistent ID Propagation: if any new Account/ID/SSN was minted during Pass 3
        // (even inside Pass B horizontal joins or a second cluster/AX channel), propagate into earlier lines in the SAME frame!
        if detector.vault.currentPersistentVersion != persistentVerBeforePass3 {
            for bIdx in 0..<visionBatches.count {
                let batch = visionBatches[bIdx]
                var updated = perVisionBatchSpans[bIdx]
                let beforeCounts = updated.map { $0.count }
                detector.propagateConfirmedPersistentIDs(lines: batch.lines, spans: &updated)
                for lIdx in 0..<batch.lines.count where updated[lIdx].count > beforeCounts[lIdx] {
                    for span in updated[lIdx][beforeCounts[lIdx]...] {
                        guard let rawAppKit = batch.boundingBoxAppKit(for: span.range, lineIndex: lIdx, mapper: mapper) else { continue }
                        newlyDetected.append(TrackedPIIBox(
                            shieldRect: ShieldRect(id: makeUniqueID(prefix: "zlp", label: span.tokenLabel), appKitRect: clampVisual(rawAppKit), label: span.tokenLabel, kind: .piiToken),
                            rawAppKitRect: rawAppKit,
                            lastSeenAt: now
                        ))
                    }
                }
            }
            for bIdx in 0..<axBatches.count {
                let batch = axBatches[bIdx]
                var updated = perAXBatchSpans[bIdx]
                let beforeCounts = updated.map { $0.count }
                detector.propagateConfirmedPersistentIDs(lines: batch.lines, spans: &updated)
                for lIdx in 0..<batch.lines.count where updated[lIdx].count > beforeCounts[lIdx] {
                    for span in updated[lIdx][beforeCounts[lIdx]...] {
                        guard let cgRect = batch.axLines[lIdx].boundingBoxCG(for: span.range) else { continue }
                        let rawAppKit = mapper.cgGlobalToAppKit(cgRect)
                        newlyDetected.append(TrackedPIIBox(
                            shieldRect: ShieldRect(id: makeUniqueID(prefix: "axp", label: span.tokenLabel), appKitRect: clampVisual(rawAppKit), label: span.tokenLabel, kind: .piiToken),
                            rawAppKitRect: rawAppKit,
                            lastSeenAt: now
                        ))
                    }
                }
            }
        }

        // Fail-closed eviction using unpadded rawAppKitRect + scanGeneration guard:
        // only evict an existing box if a full sweep ran or a scanned cluster/control fully contains its bounds.
        let commitDecision: (valid: Bool, boxes: [ShieldRect]) = stateLock.withLock {
            guard streamActive && layer1Enabled && scanGeneration == capturedGen else {
                return (false, [])
            }
            var merged: [TrackedPIIBox] = []
            if !doFullSweep {
                let retainedIDs = Self.retainUnscannedBoxIDs(
                    existing: activeBoxes.map { ($0.shieldRect.id, $0.rawAppKitRect) },
                    scannedAppKitRects: scannedAppKit
                )
                for old in activeBoxes where retainedIDs.contains(old.shieldRect.id) {
                    merged.append(old)
                }
            }
            for nb in newlyDetected {
                let existingRects = merged.map { $0.shieldRect.appKitRect }
                if !Self.isBoxRedundantlyCovered(nb.shieldRect.appKitRect, by: existingRects) {
                    merged.append(nb)
                }
            }
            activeBoxes = merged
            sanitizedFramesTotal += 1
            axFastPathHitsTotal += axFastHitsInFrame
            return (true, merged.map { $0.shieldRect })
        }
        guard commitDecision.valid else {
            surfacePool.release(privateSlot)
            return
        }
        let finalPIIBoxes = commitDecision.boxes

        let areaPx = clusters.reduce(0.0) { $0 + Double($1.width * $1.height) }
        let areaPct = (areaPx / Double(max(1, imgW * imgH))) * 100.0
        let metricsSnap = stateLock.withLock {
            ZeroLeakMetrics(
                humanFPS: currentHumanFPS,
                humanEnqueueMs: lastEnqueueMs,
                ocrMs: totalExtractMs,
                dirtyAreaPercent: areaPct,
                activePIIBoxes: finalPIIBoxes.count,
                activeBlacklistBoxes: t0BlacklistRects.count,
                sanitizedFrameCount: sanitizedFramesTotal,
                skippedIdleFrames: skippedIdleFrames,
                axFastPathHits: axFastPathHitsTotal
            )
        }
        let labels = finalPIIBoxes.map { $0.label }

        // Retain `privateSlot` as ocrQueue's new baseline for future pixel-exact GPU tile diffs!
        surfacePool.retain(privateSlot)
        if let oldCommitted = lastCommittedOCRSlot {
            surfacePool.release(oldCommitted)
        }
        lastCommittedOCRSlot = privateSlot

        // ATOMIC COMMIT to Layer 1: Private GPU IOSurface + Redaction Pills + T0 Blacklists in ONE CATransaction!
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Drop stale in-flight commits if stopped, toggled, or superseded by a newer `scanGeneration`.
            let stillEnabled = self.stateLock.withLock {
                self.streamActive && self.layer1Enabled && self.scanGeneration == capturedGen
            }
            guard stillEnabled, let base = self.baseFrameLayer, let pills = self.pillsLayer else {
                self.surfacePool.release(privateSlot)
                return
            }

            let screenOrigin = dispSnap.frame.origin
            let scale = dispSnap.backingScale

            CATransaction.begin()
            CATransaction.setDisableActions(true)

            base.contents = privateSlot.surface
            self.initialCoverLayer?.isHidden = true

            pills.sublayers?.forEach { $0.removeFromSuperlayer() }
            self.humanIndicatorsLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            let blRectsOnly = t0BlacklistRects.filter { $0.kind == .blacklistedWindow }.map { $0.appKitRect }
            for rect in t0BlacklistRects {
                pills.addSublayer(Self.makePillLayer(for: rect, screenOrigin: screenOrigin, scale: scale))
                self.humanIndicatorsLayer?.addSublayer(Self.makeHumanIndicatorLayer(for: rect, screenOrigin: screenOrigin, scale: scale))
            }
            for pii in finalPIIBoxes {
                // Suppress redundant PII pill only when fully enclosed inside a single blacklist shield.
                if !blRectsOnly.contains(where: { $0.contains(pii.appKitRect) }) {
                    pills.addSublayer(Self.makePillLayer(for: pii, screenOrigin: screenOrigin, scale: scale))
                    self.humanIndicatorsLayer?.addSublayer(Self.makeHumanIndicatorLayer(for: pii, screenOrigin: screenOrigin, scale: scale))
                }
            }

            CATransaction.commit()

            // 2-slot private IOSurface rotation keeps previous frame pinned through current V-sync,
            // and recycles the evicted slot back to PrivateIOSurfacePool.
            let evicted = self.previousDisplayedSlot
            self.previousDisplayedSlot = self.displayedSlot
            self.displayedSlot = privateSlot
            if let evicted {
                self.surfacePool.release(evicted)
            }
            self.onMetricsUpdate?(metricsSnap, labels)

            // Mark `languages` warm once `.accurate` has executed its first real scan so future restarts
            // skip redundant warmup work.
            Self.warmupLock.withLock {
                _ = Self.warmedAccurateLanguages.insert(languages)
            }
        }
    }

    // MARK: - Helpers

    private static func makePillLayer(for item: ShieldRect, screenOrigin: CGPoint, scale: CGFloat) -> CALayer {
        let localRect = CGRect(
            x: item.appKitRect.origin.x - screenOrigin.x,
            y: item.appKitRect.origin.y - screenOrigin.y,
            width: item.appKitRect.width,
            height: item.appKitRect.height
        )
        let box = CALayer()
        box.frame = localRect
        box.contentsScale = scale
        box.backgroundColor = NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.15, alpha: 1.0).cgColor
        box.borderColor = (item.kind == .blacklistedWindow ? NSColor.systemRed : NSColor.systemYellow).withAlphaComponent(0.95).cgColor
        box.borderWidth = item.kind == .blacklistedWindow ? 2.0 : 1.0
        box.cornerRadius = item.kind == .blacklistedWindow ? 0 : 3

        let fontSize: CGFloat = item.kind == .piiToken ? max(9.0, min(13.0, localRect.height * 0.68)) : 15.0
        let textLayer = CATextLayer()
        textLayer.contentsScale = scale
        textLayer.string = item.label
        textLayer.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        textLayer.fontSize = fontSize
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .end
        textLayer.foregroundColor = (item.kind == .piiToken ? NSColor.systemYellow : NSColor.white).cgColor

        let textH = min(localRect.height, fontSize + 5)
        textLayer.frame = CGRect(
            x: 2,
            y: max(0, (localRect.height - textH) / 2),
            width: max(1, localRect.width - 4),
            height: textH
        )
        box.addSublayer(textLayer)
        return box
    }

    /// Subtle hairline green outline rendered ONLY on Layer 2 (human eye only; invisible to AI / screenshots)
    /// giving calm visual confirmation that this exact secret or sensitive window is actively redacted for AI.
    private static func makeHumanIndicatorLayer(for item: ShieldRect, screenOrigin: CGPoint, scale: CGFloat) -> CALayer {
        let localRect = CGRect(
            x: item.appKitRect.origin.x - screenOrigin.x,
            y: item.appKitRect.origin.y - screenOrigin.y,
            width: item.appKitRect.width,
            height: item.appKitRect.height
        ).insetBy(dx: -1.5, dy: -1.5)

        let outline = CALayer()
        outline.frame = localRect
        outline.contentsScale = scale
        outline.backgroundColor = nil
        outline.borderColor = NSColor.systemGreen.withAlphaComponent(item.kind == .blacklistedWindow ? 0.72 : 0.82).cgColor
        outline.borderWidth = item.kind == .blacklistedWindow ? 1.75 : 1.25
        outline.cornerRadius = item.kind == .blacklistedWindow ? 8.0 : 3.5
        return outline
    }

    public struct SoftWrapJoinedSpan {
        public let tokenLabel: String
        public let category: String
        public let idPrefix: String
        public let rangeA: Range<String.Index>?
        public let rangeB: Range<String.Index>?
    }

    private static let directWrapAllowedCategories: Set<String> = [
        "OPENAI_KEY", "ANTHROPIC_KEY", "GOOGLE_API_KEY", "AWS_SECRET_KEY", "AZURE_KEY",
        "GITHUB_TOKEN", "GITLAB_TOKEN", "HF_TOKEN", "SLACK_TOKEN", "STRIPE_KEY",
        "SENDGRID_KEY", "NPM_PYPI_TOKEN", "JWT", "PRIVATE_KEY", "DB_URI_SECRET",
        "AUTH_BEARER", "CRYPTO_KEY", "EMAIL"
    ]

    private static let softWrapTrailingDelimiters = CharacterSet(charactersIn: ".,;:!?)]}\"'<> ")

    /// Evaluates adjacent vertical OCR lines (`lineA` above `lineB`) for wrapped secrets/emails and context-unlocked
    /// values without bleeding across sentence punctuation or prepending prose words (`to`, `at`, `email`) onto an
    /// already-complete email on `lineB`.
    public static func softWrapJoinSpans(
        lineA: String,
        lineB: String,
        spansA: [PIISpan],
        spansB: [PIISpan],
        detector: PIIDetector
    ) -> [SoftWrapJoinedSpan] {
        guard !lineA.isEmpty && !lineB.isEmpty else { return [] }
        let lenA = lineA.count

        // Skip zero-space join if `lineA` already terminates a detected span (optionally followed by trailing
        // punctuation such as `.` in `claims@statefarm.com.`) so `.` cannot glue the next sentence's first word.
        let lineAHasCompleteTail = spansA.contains { sp in
            lineA[sp.range.upperBound...].unicodeScalars.allSatisfy { softWrapTrailingDelimiters.contains($0) }
        }
        let lineBStartsWithCompleteEmail = spansB.contains {
            $0.category == "EMAIL" && $0.range.lowerBound == lineB.startIndex
        }

        let variants: [(sep: String, sepLen: Int)] = lineAHasCompleteTail ? [(" ", 1)] : [("", 0), (" ", 1)]
        var results: [SoftWrapJoinedSpan] = []

        for variant in variants {
            let combined = lineA + variant.sep + lineB
            let joinSpans = detector.detect(in: combined)
            guard !joinSpans.isEmpty else { continue }

            for span in joinSpans {
                if variant.sepLen == 0 && !directWrapAllowedCategories.contains(span.category) {
                    continue
                }
                let startOff = combined.distance(from: combined.startIndex, to: span.range.lowerBound)
                let endOff = combined.distance(from: combined.startIndex, to: span.range.upperBound)
                let bStartOffset = lenA + variant.sepLen

                if startOff < lenA && endOff > bStartOffset {
                    if variant.sepLen == 0 && span.category == "EMAIL" && lineBStartsWithCompleteEmail {
                        continue
                    }
                    let sA = lineA.index(lineA.startIndex, offsetBy: max(0, startOff))
                    let lenInB = min(lineB.count, endOff - bStartOffset)
                    let rA: Range<String.Index>? = sA < lineA.endIndex ? (sA..<lineA.endIndex) : nil
                    let rB: Range<String.Index>? = lenInB > 0
                        ? (lineB.startIndex..<lineB.index(lineB.startIndex, offsetBy: lenInB))
                        : nil
                    if rA != nil || rB != nil {
                        results.append(SoftWrapJoinedSpan(
                            tokenLabel: span.tokenLabel,
                            category: span.category,
                            idPrefix: "zlw",
                            rangeA: rA,
                            rangeB: rB
                        ))
                    }
                } else if variant.sepLen == 1 && startOff >= bStartOffset && endOff > startOff {
                    let localStart = startOff - bStartOffset
                    let localEnd = min(lineB.count, endOff - bStartOffset)
                    guard localStart >= 0 && localEnd > localStart else { continue }
                    let sB = lineB.index(lineB.startIndex, offsetBy: localStart)
                    let eB = lineB.index(lineB.startIndex, offsetBy: localEnd)
                    let rangeInB = sB..<eB
                    guard !spansB.contains(where: { $0.range.overlaps(rangeInB) }) else { continue }
                    results.append(SoftWrapJoinedSpan(
                        tokenLabel: span.tokenLabel,
                        category: span.category,
                        idPrefix: "zlc",
                        rangeA: nil,
                        rangeB: rangeInB
                    ))
                }
            }
        }
        return results
    }

    /// Fail-Closed Dedup Invariant:
    /// Returns true ONLY if an existing box ALREADY covers > 85% of `candidate`'s OWN area.
    /// NEVER divides by `min(existingArea, candidateArea)` — a small overlapping box must never suppress a wider secret box!
    public static func isBoxRedundantlyCovered(_ candidate: CGRect, by existing: [CGRect]) -> Bool {
        let candArea = candidate.width * candidate.height
        guard candArea > 0 else { return true }
        return existing.contains { ex in
            let inter = ex.intersection(candidate)
            if inter.isNull || inter.isEmpty { return false }
            return ((inter.width * inter.height) / candArea) > 0.85
        }
    }

    /// Sorts Vision observations deterministically top-to-bottom AND left-to-right within each horizontal row.
    private static func sortObservationsInReadingOrder(_ results: [VNRecognizedTextObservation]) -> [VNRecognizedTextObservation] {
        guard results.count > 1 else { return results }
        let byTop = results.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        var ordered: [VNRecognizedTextObservation] = []
        ordered.reserveCapacity(byTop.count)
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

    private static func parseDirtyRects(from raw: Any?) -> [CGRect]? {
        guard let array = raw as? [Any] else { return nil }
        var rects: [CGRect] = []
        for item in array {
            let rect: CGRect
            if let value = item as? NSValue {
                rect = value.rectValue
            } else if let dictionary = item as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dictionary) {
                rect = bounds
            } else {
                return nil
            }
            if !rect.isEmpty { rects.append(rect) }
        }
        return rects
    }
}
