import Foundation

/// Pure-Swift Hugging Face SentencePiece Unigram Tokenizer (zero external dependencies).
///
/// Parses `tokenizer.json` (`model.type == "Unigram"`) directly and runs exact Viterbi DP
/// matching Hugging Face `tokenizers` / DeBERTa-v3 (`Metaspace` `▁` + `kUnkPenalty = minScore - 10.0`),
/// plus fast lookup of special tokens (`[CLS]`, `[SEP]`, `[PAD]`, `<<ENT>>`, `<<SEP>>`).
public final class UnigramTokenizer: @unchecked Sendable {
    public let padID: Int64
    public let clsID: Int64
    public let sepID: Int64
    public let unkID: Int64
    public let entID: Int64
    public let glinerSepID: Int64

    private let pieceMap: [String: (id: Int64, score: Double)]
    private let byteFallbackIDs: [UInt8: Int64]
    private let maxPieceScalars: Int
    private let unkScore: Double

    public enum TokenizerError: Error, LocalizedError {
        case invalidJSON(String)
        case unsupportedModelType(String)

        public var errorDescription: String? {
            switch self {
            case .invalidJSON(let msg): return "Invalid tokenizer.json: \(msg)"
            case .unsupportedModelType(let t): return "Unsupported tokenizer model type: \(t)"
            }
        }
    }

    public init(tokenizerJSONURL: URL) throws {
        let data = try Data(contentsOf: tokenizerJSONURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let modelType = model["type"] as? String else {
            throw TokenizerError.invalidJSON("missing model section")
        }
        guard modelType == "Unigram" else {
            throw TokenizerError.unsupportedModelType(modelType)
        }
        guard let rawVocab = model["vocab"] as? [[Any]] else {
            throw TokenizerError.invalidJSON("missing model.vocab")
        }

        var specialByContent: [String: Int64] = [:]
        var specialIDSet: Set<Int64> = []
        if let added = root["added_tokens"] as? [[String: Any]] {
            for item in added {
                if let idNum = item["id"] as? Int, let content = item["content"] as? String {
                    let id64 = Int64(idNum)
                    specialByContent[content] = id64
                    if (item["special"] as? Bool) == true || content.hasPrefix("<<") {
                        specialIDSet.insert(id64)
                    }
                }
            }
        }

        let unkRaw = (model["unk_id"] as? Int) ?? 3
        self.unkID = Int64(unkRaw)
        self.padID = specialByContent["[PAD]"] ?? 0
        self.clsID = specialByContent["[CLS]"] ?? 1
        self.sepID = specialByContent["[SEP]"] ?? 2
        self.entID = specialByContent["<<ENT>>"] ?? 128001
        self.glinerSepID = specialByContent["<<SEP>>"] ?? 128002
        specialIDSet.insert(self.unkID)
        specialIDSet.insert(self.padID)
        specialIDSet.insert(self.clsID)
        specialIDSet.insert(self.sepID)

        var map: [String: (id: Int64, score: Double)] = [:]
        map.reserveCapacity(rawVocab.count)
        var bytes: [UInt8: Int64] = [:]
        var maxLen = 1
        var minScore = 0.0

        for (idx, entry) in rawVocab.enumerated() where entry.count >= 2 {
            guard let piece = entry[0] as? String else { continue }
            let score: Double
            if let d = entry[1] as? Double {
                score = d
            } else if let n = entry[1] as? NSNumber {
                score = n.doubleValue
            } else {
                continue
            }
            let id64 = Int64(idx)

            // Capture SentencePiece byte fallback tokens `<0x00>` .. `<0xFF>`
            if piece.count == 6 && piece.hasPrefix("<0x") && piece.hasSuffix(">") {
                let hexStr = piece.dropFirst(3).dropLast(1)
                if let b = UInt8(hexStr, radix: 16) {
                    bytes[b] = id64
                }
                continue
            }

            if specialIDSet.contains(id64) { continue }
            if score < minScore { minScore = score }
            let scalarLen = piece.unicodeScalars.count
            if scalarLen > maxLen { maxLen = scalarLen }
            map[piece] = (id64, score)
        }

        self.pieceMap = map
        self.byteFallbackIDs = bytes
        self.maxPieceScalars = min(maxLen, 64)
        self.unkScore = minScore - 10.0
    }

    /// Encodes a single word or multi-word entity label (without `[CLS]` / `[SEP]`),
    /// matching Hugging Face `Metaspace(replacement="▁", prepend_scheme="always", split=True)`.
    public func encodePiece(_ rawText: String) -> [Int64] {
        let normalized = normalize(rawText)
        guard !normalized.isEmpty else { return [] }

        // Metaspace split=True splits on ASCII space and prepends `▁` to each non-empty segment
        let segments = normalized.split(separator: " ", omittingEmptySubsequences: true)
        var out: [Int64] = []
        out.reserveCapacity(segments.count * 2)
        for seg in segments {
            let withMeta = "\u{2581}" + String(seg)
            encodeViterbi(withMeta, into: &out)
        }
        return out
    }

    private func normalize(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let trimmed = nfkc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Collapse consecutive spaces to a single ASCII space (matches tokenizer.json Replace ` {2,}` -> ` `)
        var out = String()
        out.reserveCapacity(trimmed.count)
        var lastWasSpace = false
        for ch in trimmed {
            // Strip invisible zero-width formatting characters (BOM / ZWSP / ZWNJ / ZWJ)
            if ch.unicodeScalars.count == 1 {
                let v = ch.unicodeScalars.first!.value
                if v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF {
                    continue
                }
            }
            if ch.isWhitespace {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        return out
    }

    private func encodeViterbi(_ text: String, into out: inout [Int64]) {
        let scalars = Array(text.unicodeScalars)
        let n = scalars.count
        guard n > 0 else { return }

        var bestScore = [Double](repeating: -Double.infinity, count: n + 1)
        var backPtr = [Int](repeating: 0, count: n + 1)
        var backID = [Int64](repeating: unkID, count: n + 1)
        var isUnkStep = [Bool](repeating: false, count: n + 1)
        bestScore[0] = 0.0

        for i in 0..<n {
            let base = bestScore[i]
            if base == -Double.infinity { continue }

            var matchedSingleChar = false
            let maxEnd = min(n, i + maxPieceScalars)
            var sub = String()
            sub.reserveCapacity(maxEnd - i)

            for j in i..<maxEnd {
                sub.unicodeScalars.append(scalars[j])
                if let hit = pieceMap[sub] {
                    if j == i { matchedSingleChar = true }
                    let cand = base + hit.score
                    if cand > bestScore[j + 1] {
                        bestScore[j + 1] = cand
                        backPtr[j + 1] = i
                        backID[j + 1] = hit.id
                        isUnkStep[j + 1] = false
                    }
                }
            }

            if !matchedSingleChar {
                let cand = base + unkScore
                if cand > bestScore[i + 1] {
                    bestScore[i + 1] = cand
                    backPtr[i + 1] = i
                    backID[i + 1] = unkID
                    isUnkStep[i + 1] = true
                }
            }
        }

        // Backtrack tokens
        var revTokens: [(id: Int64, start: Int, isUnk: Bool)] = []
        var cur = n
        while cur > 0 {
            let prev = backPtr[cur]
            revTokens.append((backID[cur], prev, isUnkStep[cur]))
            cur = prev
        }

        var prevWasUnk = false
        for item in revTokens.reversed() {
            if item.isUnk {
                // Use `<0xXX>` byte fallback if available, otherwise merge consecutive UNK into one [UNK]
                let scalarStr = String(scalars[item.start])
                let utf8Bytes = Array(scalarStr.utf8)
                if !byteFallbackIDs.isEmpty && utf8Bytes.allSatisfy({ byteFallbackIDs[$0] != nil }) {
                    for b in utf8Bytes {
                        out.append(byteFallbackIDs[b]!)
                    }
                    prevWasUnk = false
                } else if !prevWasUnk {
                    out.append(unkID)
                    prevWasUnk = true
                }
            } else {
                out.append(item.id)
                prevWasUnk = false
            }
        }
    }
}
