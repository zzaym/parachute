import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Resolves exact sub-token bounding boxes when Apple Vision's `VNRecognizedText.boundingBox(for:)`
/// expands a strict sub-range inside a whitespace-delimited token (e.g. `https://...#Z09190190`,
/// `user:P@ss99@host`, `?card=4111111111111111&ok=1`, `alice@example.com;bob@test.org`) to the
/// entire token's bounding box.
///
/// Pipeline (fail-closed — falls back to Vision's enclosing token box on any uncertainty):
/// 1. Split `spanRange` into leading partial token, interior full tokens, and trailing partial token.
/// 2. Only refine segments where Vision actually expanded the sub-range to match the enclosing token.
/// 3. Crop the token directly from the frozen T0 `CVPixelBuffer` (BGRA), upscale 2x if short (< 64px),
///    and detect glyph boxes with `VNDetectTextRectanglesRequest(reportCharacterBoxes: true)`.
/// 4. Filter to the token's band, merge horizontally overlapping glyph columns (e.g. `;`, `:`, `=`, `i`, `j`),
///    and align characters to columns via an exact 1-to-1 check or monotonic 2D glyph-shape DP
///    (tabular-digit proportional width priors vs. uniform monospace pitch + vertical typographic class).
/// 5. Closed-loop zero-leak verification: crop the localized span (with padding strictly smaller than
///    `clampVisual`'s outer pill margin) and confirm `VNRecognizeTextRequest` still reads the full
///    target substring intact; otherwise fail closed to the enclosing token box.
public enum SubTokenBoxLocalizer {
    public struct TokenSegment: Equatable, Sendable {
        public let segmentRange: Range<String.Index>
        public let enclosingTokenRange: Range<String.Index>
    }

    private static let fontWidthLock = NSLock()
    private static let referenceFont = NSFont.monospacedDigitSystemFont(ofSize: 100, weight: .regular)
    private static let referenceAttrs: [NSAttributedString.Key: Any] = [.font: referenceFont]
    private static var referenceWidthCache: [Character: Double] = [:]

    private static func referenceAdvanceWidth(for ch: Character) -> Double {
        fontWidthLock.withLock {
            if let cached = referenceWidthCache[ch] { return cached }
            let w = max(14.0, Double((String(ch) as NSString).size(withAttributes: referenceAttrs).width))
            if referenceWidthCache.count < 2048 {
                referenceWidthCache[ch] = w
            }
            return w
        }
    }

    /// Computes AppKit screen-point bounds for `spanRange` inside `candidate`, refining any
    /// strict sub-token segment that Vision expanded to its enclosing whitespace-delimited token.
    public static func boundingBoxAppKit(
        for spanRange: Range<String.Index>,
        in candidate: VNRecognizedText,
        tilePixelRect: CGRect,
        pixelBuffer: CVPixelBuffer,
        mapper: CoordinateMapper,
        observationBounds: CGRect? = nil,
        recognitionLanguages: [String] = ["en-US"]
    ) -> CGRect? {
        let text = candidate.string
        guard !text.isEmpty, spanRange.lowerBound < spanRange.upperBound else { return nil }

        let segments = splitIntoTokenSegments(in: text, spanRange: spanRange)
        guard !segments.isEmpty else { return nil }

        func wholeSpanOrObservation() -> CGRect {
            do {
                if let box = try candidate.boundingBox(for: spanRange), !box.boundingBox.isEmpty {
                    return mapper.visionNormalizedToAppKit(box.boundingBox, insideCrop: tilePixelRect)
                }
            } catch {
                // The parent observation below conservatively covers every character in the span.
            }
            if let observationBounds, !observationBounds.isEmpty {
                return mapper.visionNormalizedToAppKit(observationBounds, insideCrop: tilePixelRect)
            }
            return mapper.imagePixelsToAppKit(tilePixelRect)
        }

        // Fast path: span already starts and ends on whitespace/string boundaries.
        if segments.count == 1 && segments[0].segmentRange == segments[0].enclosingTokenRange {
            return wholeSpanOrObservation()
        }

        let imageBounds = CGRect(x: 0, y: 0, width: mapper.imageWidthPixels, height: mapper.imageHeightPixels)
        var unionRect = CGRect.null

        for seg in segments {
            guard let segBoxObj = try? candidate.boundingBox(for: seg.segmentRange),
                  !segBoxObj.boundingBox.isEmpty else { return wholeSpanOrObservation() }
            let segBoxNorm = segBoxObj.boundingBox
            var resolvedAppKit: CGRect? = nil

            if seg.segmentRange != seg.enclosingTokenRange {
                let segStr = String(text[seg.segmentRange])
                let tokStr = String(text[seg.enclosingTokenRange])
                let extraChars = tokStr.count - segStr.count

                if extraChars >= 2,
                   let tokBoxObj = try? candidate.boundingBox(for: seg.enclosingTokenRange) {
                    let tokBoxNorm = tokBoxObj.boundingBox
                    let visionExpanded = tokBoxNorm.width > 0 && segBoxNorm.width >= tokBoxNorm.width * 0.92
                    if visionExpanded {
                        let tokPxRect = visionNormalizedToImagePixels(tokBoxNorm, insideCrop: tilePixelRect)
                        let localStart = text.distance(from: seg.enclosingTokenRange.lowerBound, to: seg.segmentRange.lowerBound)
                        let localEnd = text.distance(from: seg.enclosingTokenRange.lowerBound, to: seg.segmentRange.upperBound)
                        if let tightPx = localizeSubTokenPixelRect(
                            token: tokStr,
                            spanStart: localStart,
                            spanEnd: localEnd,
                            tokenPixelRect: tokPxRect,
                            pixelBuffer: pixelBuffer,
                            imageBounds: imageBounds,
                            recognitionLanguages: recognitionLanguages
                        ) {
                            resolvedAppKit = mapper.imagePixelsToAppKit(tightPx)
                        }
                    }
                }
            }

            let partRect = resolvedAppKit ?? mapper.visionNormalizedToAppKit(segBoxNorm, insideCrop: tilePixelRect)
            unionRect = unionRect.isNull ? partRect : unionRect.union(partRect)
        }

        return unionRect.isEmpty ? wholeSpanOrObservation() : unionRect
    }

    /// Splits `spanRange` into at most three segments so leading/trailing partial tokens are refined
    /// independently while interior whitespace-bounded tokens keep Vision's exact word bounds.
    public static func splitIntoTokenSegments(
        in text: String,
        spanRange: Range<String.Index>
    ) -> [TokenSegment] {
        guard spanRange.lowerBound < spanRange.upperBound else { return [] }

        let trimmedStart = text[spanRange].firstIndex(where: { !$0.isWhitespace })
        guard let effStart = trimmedStart else { return [] }
        let effEndIdx = text[effStart..<spanRange.upperBound].lastIndex(where: { !$0.isWhitespace })!
        let effEnd = text.index(after: effEndIdx)
        let effRange = effStart..<effEnd

        let firstWS = text[effRange].firstIndex(where: { $0.isWhitespace })
        guard let wsAfterFirst = firstWS else {
            return [TokenSegment(
                segmentRange: effRange,
                enclosingTokenRange: expandToWhitespace(in: text, around: effRange)
            )]
        }

        var result: [TokenSegment] = []
        let firstSeg = effStart..<wsAfterFirst
        result.append(TokenSegment(
            segmentRange: firstSeg,
            enclosingTokenRange: expandToWhitespace(in: text, around: firstSeg)
        ))

        let lastWS = text[wsAfterFirst..<effEnd].lastIndex(where: { $0.isWhitespace })!
        let lastSegStart = text.index(after: lastWS)

        if wsAfterFirst < lastWS,
           let midStart = text[wsAfterFirst..<lastWS].firstIndex(where: { !$0.isWhitespace }),
           let midLast = text[midStart..<lastWS].lastIndex(where: { !$0.isWhitespace }) {
            let midRange = midStart..<text.index(after: midLast)
            result.append(TokenSegment(segmentRange: midRange, enclosingTokenRange: midRange))
        }

        if lastSegStart < effEnd {
            let lastSeg = lastSegStart..<effEnd
            result.append(TokenSegment(
                segmentRange: lastSeg,
                enclosingTokenRange: expandToWhitespace(in: text, around: lastSeg)
            ))
        }
        return result
    }

    private static func expandToWhitespace(in text: String, around range: Range<String.Index>) -> Range<String.Index> {
        var lo = range.lowerBound
        while lo > text.startIndex {
            let prev = text.index(before: lo)
            if text[prev].isWhitespace { break }
            lo = prev
        }
        var hi = range.upperBound
        while hi < text.endIndex && !text[hi].isWhitespace {
            hi = text.index(after: hi)
        }
        return lo..<hi
    }

    private static func visionNormalizedToImagePixels(_ visionRect: CGRect, insideCrop cropPixelRect: CGRect) -> CGRect {
        CGRect(
            x: cropPixelRect.origin.x + visionRect.origin.x * cropPixelRect.size.width,
            y: cropPixelRect.origin.y + (1.0 - visionRect.origin.y - visionRect.size.height) * cropPixelRect.size.height,
            width: visionRect.size.width * cropPixelRect.size.width,
            height: visionRect.size.height * cropPixelRect.size.height
        )
    }

    /// Localizes `token[spanStart..<spanEnd]` inside `tokenPixelRect` using Vision character boxes,
    /// 2D glyph-shape DP alignment, and closed-loop OCR verification. Returns top-left image pixels
    /// or `nil` when failing closed back to the full token box.
    public static func localizeSubTokenPixelRect(
        token: String,
        spanStart: Int,
        spanEnd: Int,
        tokenPixelRect: CGRect,
        pixelBuffer: CVPixelBuffer,
        imageBounds: CGRect? = nil,
        recognitionLanguages: [String] = ["en-US"]
    ) -> CGRect? {
        let chars = Array(token)
        let m = chars.count
        guard m >= 2, spanStart >= 0, spanEnd <= m, spanStart < spanEnd else { return nil }
        guard m <= 256 else { return nil }
        guard !tokenPixelRect.isNull, !tokenPixelRect.isEmpty, tokenPixelRect.height >= 6, tokenPixelRect.width >= 12 else {
            return nil
        }

        let bufBounds = imageBounds ?? CGRect(
            x: 0,
            y: 0,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
        let padX = max(4.0, round(tokenPixelRect.height * 0.25))
        let padY = max(4.0, round(tokenPixelRect.height * 0.30))
        let paddedCropRect = tokenPixelRect
            .insetBy(dx: -padX, dy: -padY)
            .integral
            .intersection(bufBounds)
        guard !paddedCropRect.isNull, !paddedCropRect.isEmpty,
              let rawCrop = cropBGRA(pixelBuffer: pixelBuffer, pixelRect: paddedCropRect) else {
            return nil
        }

        let workCrop = rawCrop.height < 64 ? (upscale2x(rawCrop) ?? rawCrop) : rawCrop
        let detectReq = VNDetectTextRectanglesRequest()
        detectReq.reportCharacterBoxes = true
        do {
            try VNImageRequestHandler(cgImage: workCrop, options: [:]).perform([detectReq])
        } catch {
            return nil
        }

        // Convert the unpadded token band into Vision bottom-left normalized coordinates within `paddedCropRect`.
        let cw = max(1.0, paddedCropRect.width)
        let ch = max(1.0, paddedCropRect.height)
        let tokMinXNorm = (tokenPixelRect.minX - paddedCropRect.minX) / cw
        let tokMaxXNorm = (tokenPixelRect.maxX - paddedCropRect.minX) / cw
        let tokMinYNorm = (paddedCropRect.maxY - tokenPixelRect.maxY) / ch
        let tokMaxYNorm = (paddedCropRect.maxY - tokenPixelRect.minY) / ch
        let tokHNorm = max(0.05, tokMaxYNorm - tokMinYNorm)
        let xMarginNorm = max(0.005, (tokenPixelRect.height * 0.15) / cw)

        let yMinBound = tokMinYNorm - tokHNorm * 0.18
        let yMaxBound = tokMaxYNorm + tokHNorm * 0.18
        let maxBoxH = tokHNorm * 1.65
        let xMinBound = tokMinXNorm - xMarginNorm
        let xMaxBound = tokMaxXNorm + xMarginNorm

        var filteredBoxes: [CGRect] = []
        for obs in detectReq.results ?? [] {
            guard let charBoxes = obs.characterBoxes else { continue }
            for cb in charBoxes {
                let b = cb.boundingBox
                if b.midY >= yMinBound
                    && b.midY <= yMaxBound
                    && b.height <= maxBoxH
                    && b.midX >= xMinBound
                    && b.midX <= xMaxBound {
                    filteredBoxes.append(b)
                }
            }
        }

        let columns = mergeXColumns(filteredBoxes)
        guard columns.count >= 2, columns.count <= 320 else { return nil }
        guard let aligned = alignBest(chars: chars, boxes: columns, spanStart: spanStart, spanEnd: spanEnd) else {
            return nil
        }

        // Convert localized normalized X bounds back to top-left full-image pixel coords.
        let candMinX: CGFloat
        if aligned.expandLeftToTokenEdge {
            candMinX = tokenPixelRect.minX
        } else {
            candMinX = max(tokenPixelRect.minX, paddedCropRect.minX + aligned.x0 * cw)
        }
        let candMaxX: CGFloat
        if aligned.expandRightToTokenEdge {
            candMaxX = tokenPixelRect.maxX
        } else {
            candMaxX = min(tokenPixelRect.maxX, paddedCropRect.minX + aligned.x1 * cw)
        }
        guard candMaxX > candMinX + 2 else { return nil }

        // Only accept if we actually narrowed the token box meaningfully.
        guard (candMaxX - candMinX) < tokenPixelRect.width * 0.90 else { return nil }

        // Closed-loop zero-leak verification: verify Vision still reads the entire target span intact
        // inside a slice padded strictly less than `clampVisual`'s 5pt outer pill margin.
        let targetSub = String(chars[spanStart..<spanEnd])
        guard verifySpanContained(
            target: targetSub,
            candMinX: candMinX,
            candMaxX: candMaxX,
            tokenPixelRect: tokenPixelRect,
            pixelBuffer: pixelBuffer,
            imageBounds: bufBounds,
            recognitionLanguages: recognitionLanguages
        ) else {
            return nil
        }

        return CGRect(
            x: candMinX,
            y: tokenPixelRect.minY,
            width: candMaxX - candMinX,
            height: tokenPixelRect.height
        )
    }

    private static func verifySpanContained(
        target: String,
        candMinX: CGFloat,
        candMaxX: CGFloat,
        tokenPixelRect: CGRect,
        pixelBuffer: CVPixelBuffer,
        imageBounds: CGRect,
        recognitionLanguages: [String]
    ) -> Bool {
        let verifyPadX = min(4.0, max(2.0, round(tokenPixelRect.height * 0.12)))
        let verifyPadY = max(6.0, round(tokenPixelRect.height * 0.45))
        let verifyRect = CGRect(
            x: candMinX - verifyPadX,
            y: tokenPixelRect.minY - verifyPadY,
            width: (candMaxX - candMinX) + verifyPadX * 2.0,
            height: tokenPixelRect.height + verifyPadY * 2.0
        ).integral.intersection(imageBounds)

        guard !verifyRect.isNull, !verifyRect.isEmpty,
              let rawVerify = cropBGRA(pixelBuffer: pixelBuffer, pixelRect: verifyRect) else {
            return false
        }
        let workVerify = rawVerify.height < 64 ? (upscale2x(rawVerify) ?? rawVerify) : rawVerify
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.automaticallyDetectsLanguage = false
        req.recognitionLanguages = recognitionLanguages
        do {
            try VNImageRequestHandler(cgImage: workVerify, options: [:]).perform([req])
        } catch {
            return false
        }

        let joined = (req.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined()
        let normRecognized = PIIDetector.normalizeOCRHomoglyphsPreservingUTF16(joined)
        let normTarget = PIIDetector.normalizeOCRHomoglyphsPreservingUTF16(target)
        return normRecognized.contains(normTarget)
    }

    // MARK: - X-Column Merging & Monotonic 2D Glyph-Shape Alignment

    /// Merges vertically stacked sub-boxes belonging to the same character column (e.g. `;`, `:`, `=`, `i`, `j`, `%`).
    public static func mergeXColumns(_ raw: [CGRect]) -> [CGRect] {
        let sorted = raw.sorted { $0.minX < $1.minX }
        var merged: [CGRect] = []
        merged.reserveCapacity(sorted.count)
        for b in sorted {
            if let last = merged.last {
                let overlap = min(last.maxX, b.maxX) - max(last.minX, b.minX)
                let minW = min(last.width, b.width)
                if minW > 0 && overlap / minW > 0.35 {
                    merged[merged.count - 1] = last.union(b)
                    continue
                }
            }
            merged.append(b)
        }
        return merged
    }

    private struct AlignmentResult {
        let cost: Double
        let x0: CGFloat
        let x1: CGFloat
        let expandLeftToTokenEdge: Bool
        let expandRightToTokenEdge: Bool
    }

    private static func verticalClass(of ch: Character) -> (low: Double, high: Double) {
        if ch == "." || ch == "," || ch == "_" { return (0.0, 0.25) }
        if ch == "-" || ch == "~" || ch == "–" || ch == "—" { return (0.28, 0.52) }
        if ch == "=" { return (0.22, 0.62) }
        if ch == ":" || ch == ";" { return (0.0, 0.72) }
        if ch == "^" || ch == "'" || ch == "\"" || ch == "`" || ch == "*" { return (0.55, 1.0) }
        if ch == "g" || ch == "p" || ch == "q" || ch == "y" { return (-0.28, 0.72) }
        if ch == "j" { return (-0.28, 1.0) }
        if ch.isLowercase && !"bdfhklt".contains(ch) { return (0.0, 0.72) }
        if ch.isUppercase || ch.isNumber || "bdfhklt/#?!&@%+()[]{}|$\\".contains(ch) {
            return (0.0, 1.0)
        }
        return (0.0, 0.85)
    }

    private static func shapeError(expected: (low: Double, high: Double), observedLow: Double, observedHigh: Double) -> Double {
        max(0, abs(observedLow - expected.low) - 0.16) * 3.0
            + max(0, abs(observedHigh - expected.high) - 0.16) * 3.0
    }

    private static func alignBest(chars: [Character], boxes: [CGRect], spanStart: Int, spanEnd: Int) -> AlignmentResult? {
        let prop = alignDP(chars: chars, boxes: boxes, spanStart: spanStart, spanEnd: spanEnd, useUniform: false)
        let mono = alignDP(chars: chars, boxes: boxes, spanStart: spanStart, spanEnd: spanEnd, useUniform: true)
        let best: AlignmentResult?
        switch (prop, mono) {
        case let (a?, b?):
            best = (b.cost + 0.08 < a.cost) ? b : a
        case let (a?, nil):
            best = a
        case let (nil, b?):
            best = b
        default:
            best = nil
        }
        guard let chosen = best, chosen.cost <= 1.25 else { return nil }
        return chosen
    }

    private static func alignDP(
        chars: [Character],
        boxes: [CGRect],
        spanStart: Int,
        spanEnd: Int,
        useUniform: Bool
    ) -> AlignmentResult? {
        let m = chars.count
        let k = boxes.count
        guard m >= 2, k >= 2, spanStart >= 0, spanEnd <= m, spanStart < spanEnd else { return nil }
        if k < max(2, m / 2) || k > m * 2 { return nil }

        let totalMinX = boxes[0].minX
        let totalMaxX = boxes[k - 1].maxX
        let totalW = totalMaxX - totalMinX
        guard totalW > 0 else { return nil }

        let minYs = boxes.map { Double($0.minY) }.sorted()
        let maxYs = boxes.map { Double($0.maxY) }.sorted()
        let baseline = minYs[minYs.count / 5]
        let capTop = maxYs[(maxYs.count * 4) / 5]
        let capH = max(1e-4, capTop - baseline)

        let bLow = boxes.map { (Double($0.minY) - baseline) / capH }
        let bHigh = boxes.map { (Double($0.maxY) - baseline) / capH }
        let vClasses = chars.map { verticalClass(of: $0) }

        // Exact 1-to-1 fast path when column count equals char count and vertical shapes agree cleanly.
        if m == k {
            var totalSE = 0.0
            var badCount = 0
            for i in 0..<m {
                let se = shapeError(expected: vClasses[i], observedLow: bLow[i], observedHigh: bHigh[i])
                totalSE += se
                if se > 0.6 { badCount += 1 }
            }
            if totalSE / Double(m) < 0.25 && badCount <= max(1, m / 20) {
                return AlignmentResult(
                    cost: totalSE / Double(m),
                    x0: boxes[spanStart].minX,
                    x1: boxes[spanEnd - 1].maxX,
                    expandLeftToTokenEdge: false,
                    expandRightToTokenEdge: false
                )
            }
        }

        let rawW: [Double] = useUniform ? Array(repeating: 1.0, count: m) : chars.map { referenceAdvanceWidth(for: $0) }
        let sumRawW = max(1e-6, rawW.reduce(0, +))
        var cumW = [Double](repeating: 0, count: m + 1)
        for i in 0..<m { cumW[i + 1] = cumW[i] + rawW[i] / sumRawW }

        let bx0 = boxes.map { Double(($0.minX - totalMinX) / totalW) }
        let bx1 = boxes.map { Double(($0.maxX - totalMinX) / totalW) }
        let bw = zip(bx0, bx1).map { max(1e-4, $1 - $0) }

        let avgW = 1.0 / Double(m)
        let INF = 1e18
        let stride = k + 1
        var dp = [Double](repeating: INF, count: (m + 1) * stride)
        var back = [UInt8](repeating: 0, count: (m + 1) * stride)
        dp[0] = 0
        @inline(__always) func idx(_ i: Int, _ j: Int) -> Int { i * stride + j }

        func sErr(ci0: Int, ci1: Int, bj0: Int, bj1: Int) -> Double {
            var eLow = vClasses[ci0].low
            var eHigh = vClasses[ci0].high
            if ci1 > ci0 + 1 {
                for t in (ci0 + 1)..<ci1 {
                    eLow = min(eLow, vClasses[t].low)
                    eHigh = max(eHigh, vClasses[t].high)
                }
            }
            var oLow = bLow[bj0]
            var oHigh = bHigh[bj0]
            if bj1 > bj0 + 1 {
                for t in (bj0 + 1)..<bj1 {
                    oLow = min(oLow, bLow[t])
                    oHigh = max(oHigh, bHigh[t])
                }
            }
            return shapeError(expected: (eLow, eHigh), observedLow: oLow, observedHigh: oHigh)
        }

        func matchCost(ci0: Int, ci1: Int, bj0: Int, bj1: Int, penalty: Double) -> Double {
            let expW = cumW[ci1] - cumW[ci0]
            let obsW = bx1[bj1 - 1] - bx0[bj0]
            let expMid = (cumW[ci0] + cumW[ci1]) * 0.5
            let obsMid = (bx0[bj0] + bx1[bj1 - 1]) * 0.5
            let wErr = useUniform ? max(0, (obsW - expW) / avgW) * 1.4 : abs(obsW - expW) / avgW * 1.2
            let pErr = abs(obsMid - expMid) / avgW * (useUniform ? 1.8 : 0.45)
            return penalty + wErr + pErr + sErr(ci0: ci0, ci1: ci1, bj0: bj0, bj1: bj1)
        }

        let pMerge2 = 1.6
        let pMerge3 = 3.4
        let pMerge4 = 5.4
        let pSplit2 = 2.2
        let pSkipChar = 4.2
        let pSkipBox = 4.2

        for i in 0...m {
            for j in 0...k {
                let cur = dp[idx(i, j)]
                if cur >= INF * 0.5 { continue }
                if i + 1 <= m && j + 1 <= k {
                    let c = cur + matchCost(ci0: i, ci1: i + 1, bj0: j, bj1: j + 1, penalty: 0.0)
                    if c < dp[idx(i + 1, j + 1)] { dp[idx(i + 1, j + 1)] = c; back[idx(i + 1, j + 1)] = 1 }
                }
                if i + 2 <= m && j + 1 <= k {
                    let c = cur + matchCost(ci0: i, ci1: i + 2, bj0: j, bj1: j + 1, penalty: pMerge2)
                    if c < dp[idx(i + 2, j + 1)] { dp[idx(i + 2, j + 1)] = c; back[idx(i + 2, j + 1)] = 2 }
                }
                if i + 3 <= m && j + 1 <= k {
                    let c = cur + matchCost(ci0: i, ci1: i + 3, bj0: j, bj1: j + 1, penalty: pMerge3)
                    if c < dp[idx(i + 3, j + 1)] { dp[idx(i + 3, j + 1)] = c; back[idx(i + 3, j + 1)] = 3 }
                }
                if i + 4 <= m && j + 1 <= k {
                    let c = cur + matchCost(ci0: i, ci1: i + 4, bj0: j, bj1: j + 1, penalty: pMerge4)
                    if c < dp[idx(i + 4, j + 1)] { dp[idx(i + 4, j + 1)] = c; back[idx(i + 4, j + 1)] = 4 }
                }
                if i + 1 <= m && j + 2 <= k {
                    let c = cur + matchCost(ci0: i, ci1: i + 1, bj0: j, bj1: j + 2, penalty: pSplit2)
                    if c < dp[idx(i + 1, j + 2)] { dp[idx(i + 1, j + 2)] = c; back[idx(i + 1, j + 2)] = 5 }
                }
                if i + 1 <= m {
                    let c = cur + pSkipChar
                    if c < dp[idx(i + 1, j)] { dp[idx(i + 1, j)] = c; back[idx(i + 1, j)] = 6 }
                }
                if j + 1 <= k {
                    let c = cur + pSkipBox + bw[j] / avgW * 2.0
                    if c < dp[idx(i, j + 1)] { dp[idx(i, j + 1)] = c; back[idx(i, j + 1)] = 7 }
                }
            }
        }

        let finalCost = dp[idx(m, k)]
        guard finalCost < INF * 0.5 else { return nil }

        var charBoxRange = [(Int, Int)?](repeating: nil, count: m)
        var ci = m, cj = k
        while ci > 0 || cj > 0 {
            switch back[idx(ci, cj)] {
            case 1:
                charBoxRange[ci - 1] = (cj - 1, cj); ci -= 1; cj -= 1
            case 2:
                charBoxRange[ci - 1] = (cj - 1, cj); charBoxRange[ci - 2] = (cj - 1, cj); ci -= 2; cj -= 1
            case 3:
                for t in 1...3 { charBoxRange[ci - t] = (cj - 1, cj) }
                ci -= 3; cj -= 1
            case 4:
                for t in 1...4 { charBoxRange[ci - t] = (cj - 1, cj) }
                ci -= 4; cj -= 1
            case 5:
                charBoxRange[ci - 1] = (cj - 2, cj); ci -= 1; cj -= 2
            case 6:
                ci -= 1
            case 7:
                cj -= 1
            default:
                return nil
            }
        }

        var loBox: Int? = nil
        var hiBox: Int? = nil
        for i in spanStart..<spanEnd {
            if let (a, b) = charBoxRange[i] {
                loBox = loBox.map { min($0, a) } ?? a
                hiBox = hiBox.map { max($0, b) } ?? b
            }
        }
        guard var lo = loBox, var hi = hiBox else { return nil }

        var expandLeft = false
        var expandRight = false
        if charBoxRange[spanStart] == nil {
            if lo > 0 { lo -= 1 } else { expandLeft = true }
        }
        if charBoxRange[spanEnd - 1] == nil {
            if hi < k { hi += 1 } else { expandRight = true }
        }

        return AlignmentResult(
            cost: finalCost / Double(m),
            x0: boxes[lo].minX,
            x1: boxes[hi - 1].maxX,
            expandLeftToTokenEdge: expandLeft,
            expandRightToTokenEdge: expandRight
        )
    }

    // MARK: - Zero-Copy-Friendly BGRA Cropping

    private static func cropBGRA(pixelBuffer: CVPixelBuffer, pixelRect: CGRect) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              !CVPixelBufferIsPlanar(pixelBuffer) else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bufW = CVPixelBufferGetWidth(pixelBuffer)
        let bufH = CVPixelBufferGetHeight(pixelBuffer)
        let srcBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let clamped = pixelRect.integral.intersection(CGRect(x: 0, y: 0, width: bufW, height: bufH))
        guard !clamped.isNull, !clamped.isEmpty else { return nil }

        let x0 = Int(clamped.minX)
        let y0 = Int(clamped.minY)
        let cw = Int(clamped.width)
        let ch = Int(clamped.height)
        guard cw >= 2, ch >= 2 else { return nil }

        let dstBPR = cw * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: cw,
            height: ch,
            bitsPerComponent: 8,
            bytesPerRow: dstBPR,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let dstBase = ctx.data else {
            return nil
        }

        for row in 0..<ch {
            memcpy(
                dstBase.advanced(by: row * dstBPR),
                srcBase.advanced(by: (y0 + row) * srcBPR + x0 * 4),
                dstBPR
            )
        }
        return ctx.makeImage()
    }

    private static func upscale2x(_ src: CGImage) -> CGImage? {
        let nw = src.width * 2
        let nh = src.height * 2
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: nw,
            height: nh,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: src.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }
}
