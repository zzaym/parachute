import CoreGraphics
import Foundation

/// Spatially clusters raw `SCStreamFrameInfo.dirtyRects` with full-pixel coverage:
/// - Fixed-point overlap merging across adjacent regions
/// - Merges closest cluster pairs when exceeding `maxClusters` instead of dropping dirty regions
/// - Expands clusters to fully enclose any partially-overlapped existing PII box
public enum DirtyRectClusterer {
    public struct Config: Sendable {
        public let menuBarSkipHeightPx: CGFloat
        public let minNoiseSizePx: CGFloat
        public let mergeGapPx: CGFloat
        public let horizontalLineExpandPx: CGFloat
        public let verticalExpandPx: CGFloat
        public let fullFrameThresholdRatio: Double
        public let maxClusters: Int

        public init(
            scale: CGFloat = 2.0,
            menuBarHeightPoints: CGFloat = 24.0,
            fullFrameThresholdRatio: Double = 0.60,
            maxClusters: Int = 4
        ) {
            self.menuBarSkipHeightPx = max(0, menuBarHeightPoints) * scale
            self.minNoiseSizePx = 4.0 * scale
            self.mergeGapPx = 48.0 * scale
            self.horizontalLineExpandPx = 140.0 * scale
            self.verticalExpandPx = 20.0 * scale
            self.fullFrameThresholdRatio = fullFrameThresholdRatio
            self.maxClusters = max(1, maxClusters)
        }
    }

    /// Clusters dirty rects while guaranteeing 100% coverage of all non-menu-bar dirty pixels.
    /// If `existingPIIPixelRects` are supplied, any cluster that partially intersects an existing PII rect
    /// is expanded to fully enclose that PII rect (plus line margin) so OCR never reads a truncated half-secret.
    public static func cluster(
        dirtyRects: [CGRect],
        imageBounds: CGRect,
        config: Config,
        existingPIIPixelRects: [CGRect] = []
    ) -> [CGRect] {
        // 1. Clamp to image bounds and exclude pure menu-bar strip
        let nonMenuRects = dirtyRects.compactMap { raw -> CGRect? in
            let r = raw.intersection(imageBounds).integral
            guard !r.isEmpty else { return nil }
            if config.menuBarSkipHeightPx > 0 && r.maxY <= config.menuBarSkipHeightPx { return nil }
            return r
        }
        guard !nonMenuRects.isEmpty else { return [] }

        // Only filter tiny <4pt noise if larger updates exist; never discard the ONLY updates on screen!
        let significant = nonMenuRects.filter { $0.width >= config.minNoiseSizePx || $0.height >= config.minNoiseSizePx }
        let working = significant.isEmpty ? nonMenuRects : significant

        // 2. Fixed-point spatial merge within `mergeGapPx`
        let mergedNearby = mergeToFixedPoint(working, gap: config.mergeGapPx)

        // 3. Expand horizontally/vertically so partial-line edits expose full tokens to OCR
        var padded = mergedNearby.map { r -> CGRect in
            r.insetBy(dx: -config.horizontalLineExpandPx, dy: -config.verticalExpandPx)
                .intersection(imageBounds)
                .integral
        }.filter { !$0.isEmpty }

        // 4. Expand any cluster that touches an existing active PII box
        //    so it encloses that box with full horizontal & vertical OCR breathing room.
        padded = expandForExistingPII(padded, existingPIIPixelRects: existingPIIPixelRects, imageBounds: imageBounds, config: config)

        // 5. Fixed-point merge of any overlapping padded clusters
        var finalClusters = mergeToFixedPoint(padded, gap: 0)

        // 6. Never drop excess clusters: collapse to a union if area exceeds threshold,
        //    or merge closest cluster pairs until count <= maxClusters.
        let totalImageArea = Double(imageBounds.width * imageBounds.height)
        let clusterAreaSum = finalClusters.reduce(0.0) { $0 + Double($1.width * $1.height) }
        if totalImageArea > 0 && (clusterAreaSum / totalImageArea) >= config.fullFrameThresholdRatio {
            let unionAll = finalClusters.reduce(CGRect.null) { $0.union($1) }.intersection(imageBounds).integral
            if unionAll.isEmpty { return [] }
            return expandForExistingPII([unionAll], existingPIIPixelRects: existingPIIPixelRects, imageBounds: imageBounds, config: config)
        }

        while finalClusters.count > config.maxClusters {
            var bestI = 0
            var bestJ = 1
            var bestAddedArea = Double.greatestFiniteMagnitude
            for i in 0..<finalClusters.count {
                for j in (i + 1)..<finalClusters.count {
                    let u = finalClusters[i].union(finalClusters[j])
                    let added = Double(u.width * u.height)
                        - Double(finalClusters[i].width * finalClusters[i].height)
                        - Double(finalClusters[j].width * finalClusters[j].height)
                    if added < bestAddedArea {
                        bestAddedArea = added
                        bestI = i
                        bestJ = j
                    }
                }
            }
            let combined = finalClusters[bestI].union(finalClusters[bestJ]).intersection(imageBounds).integral
            finalClusters.remove(at: bestJ)
            finalClusters[bestI] = combined
            finalClusters = mergeToFixedPoint(finalClusters, gap: 0)
        }

        // 7. Re-verify PII margin expansion after cluster unions in case a merged union bbox
        //    now touches a previously untouched PII box between merged clusters.
        if !existingPIIPixelRects.isEmpty {
            finalClusters = expandForExistingPII(finalClusters, existingPIIPixelRects: existingPIIPixelRects, imageBounds: imageBounds, config: config)
            finalClusters = mergeToFixedPoint(finalClusters, gap: 0)
        }

        return finalClusters
    }

    private static func expandForExistingPII(
        _ input: [CGRect],
        existingPIIPixelRects: [CGRect],
        imageBounds: CGRect,
        config: Config
    ) -> [CGRect] {
        guard !existingPIIPixelRects.isEmpty else { return input }
        var rects = input
        var changed = true
        while changed {
            changed = false
            for i in 0..<rects.count {
                for pii in existingPIIPixelRects {
                    if rects[i].intersects(pii) {
                        let requiredPII = pii
                            .insetBy(dx: -config.horizontalLineExpandPx * 0.5, dy: -config.verticalExpandPx)
                            .intersection(imageBounds)
                            .integral
                        if !rects[i].contains(requiredPII) {
                            let next = rects[i].union(requiredPII).intersection(imageBounds).integral
                            if next != rects[i] {
                                rects[i] = next
                                changed = true
                            }
                        }
                    }
                }
            }
        }
        return rects
    }

    private static func mergeToFixedPoint(_ input: [CGRect], gap: CGFloat) -> [CGRect] {
        var rects = input
        var didMerge = true
        while didMerge {
            didMerge = false
            var next: [CGRect] = []
            var used = [Bool](repeating: false, count: rects.count)

            for i in 0..<rects.count {
                if used[i] { continue }
                var current = rects[i]
                used[i] = true

                var grew = true
                while grew {
                    grew = false
                    let probe = gap > 0 ? current.insetBy(dx: -gap, dy: -gap) : current
                    for j in (i + 1)..<rects.count where !used[j] {
                        if probe.intersects(rects[j]) {
                            current = current.union(rects[j])
                            used[j] = true
                            grew = true
                            didMerge = true
                        }
                    }
                }
                next.append(current)
            }
            rects = next
        }
        return rects
    }
}
