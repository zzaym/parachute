import CryptoKit
import Foundation

public struct PIISpan: Sendable {
    public let category: String
    public let tokenLabel: String
    public let range: Range<String.Index>

    public init(category: String, tokenLabel: String, range: Range<String.Index>) {
        self.category = category
        self.tokenLabel = tokenLabel
        self.range = range
    }
}

/// Maps identical detected secrets to stable semantic tokens (e.g. `[OPENAI_KEY_1]`)
/// during a session using SHA-256 hashes — raw secrets are never persisted.
public final class SessionTokenVault: @unchecked Sendable {
    private let lock = NSLock()
    private var hashToToken: [String: String] = [:]
    private var insertionOrder: [String] = []
    private var categoryCounters: [String: Int] = [:]
    /// SHA-256-only index (zero plaintext stored!) of confirmed persistent identifiers
    /// (Account #, Routing #, Passport #, DL, Health ID, SSN, EIN, ITIN, IBAN, Card)
    /// so duplicate occurrences elsewhere on screen — even standalone or after scrolling — keep identical redaction!
    private var persistentHashToInfo: [String: (category: String, tokenLabel: String)] = [:]
    private var persistentOrder: [String] = []
    private var persistentVersion: UInt64 = 1
    private let maxEntries: Int

    private static let persistentCategories: Set<String> = [
        "ACCOUNT", "BANK_ROUTING", "PASSPORT_NO", "DRIVER_LICENSE",
        "HEALTH_ID", "SSN", "US_EIN", "US_ITIN", "IBAN", "CARD"
    ]

    public init(maxEntries: Int = 16_384) {
        self.maxEntries = max(256, maxEntries)
    }

    public var currentPersistentVersion: UInt64 {
        lock.withLock { persistentVersion }
    }

    public var hasConfirmedPersistentIDs: Bool {
        lock.withLock { !persistentHashToInfo.isEmpty }
    }

    public func token(for rawValue: String, category: String) -> String {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hashHex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        let key = "\(category):\(hashHex)"

        let persistentDigestHex: String? = Self.persistentCompactKey(for: normalized, category: category)
            .map { compact in
                let pd = SHA256.hash(data: Data(compact.utf8))
                return pd.prefix(16).map { String(format: "%02x", $0) }.joined()
            }

        return lock.withLock {
            if let existing = hashToToken[key] {
                if let pHex = persistentDigestHex, persistentHashToInfo[pHex] == nil {
                    persistentHashToInfo[pHex] = (category, existing)
                    persistentOrder.append(pHex)
                    persistentVersion &+= 1
                }
                return existing
            }
            // Evict oldest mappings if session runs for days, keeping categoryCounters monotonic
            if hashToToken.count >= maxEntries {
                let dropCount = max(1, maxEntries / 4)
                let toDrop = insertionOrder.prefix(dropCount)
                for oldKey in toDrop {
                    hashToToken.removeValue(forKey: oldKey)
                }
                insertionOrder.removeFirst(min(dropCount, insertionOrder.count))
            }
            let next = (categoryCounters[category] ?? 0) + 1
            categoryCounters[category] = next
            let tok = "[\(category)_\(next)]"
            hashToToken[key] = tok
            insertionOrder.append(key)

            if let pHex = persistentDigestHex {
                if persistentHashToInfo.count >= maxEntries {
                    let dropCount = max(1, maxEntries / 4)
                    for oldPHex in persistentOrder.prefix(dropCount) {
                        persistentHashToInfo.removeValue(forKey: oldPHex)
                    }
                    persistentOrder.removeFirst(min(dropCount, persistentOrder.count))
                }
                persistentHashToInfo[pHex] = (category, tok)
                persistentOrder.append(pHex)
                persistentVersion &+= 1
            }
            return tok
        }
    }

    public func lookupConfirmedPersistentID(_ candidate: String) -> (category: String, tokenLabel: String)? {
        guard !candidate.isEmpty else { return nil }
        guard let compact = Self.compactAlnum(candidate), Self.isEligiblePersistentCompact(compact) else {
            return nil
        }
        let pd = SHA256.hash(data: Data(compact.utf8))
        let pHex = pd.prefix(16).map { String(format: "%02x", $0) }.joined()
        return lock.withLock { persistentHashToInfo[pHex] }
    }

    public func uniqueTokenCount() -> Int {
        lock.withLock { hashToToken.count }
    }

    public func reset() {
        lock.withLock {
            hashToToken.removeAll()
            insertionOrder.removeAll()
            categoryCounters.removeAll()
            persistentHashToInfo.removeAll()
            persistentOrder.removeAll()
            persistentVersion &+= 1
        }
    }

    private static func persistentCompactKey(for raw: String, category: String) -> String? {
        guard persistentCategories.contains(category) else { return nil }
        guard let compact = compactAlnum(raw), isEligiblePersistentCompact(compact) else { return nil }
        return compact
    }

    private static func compactAlnum(_ raw: String) -> String? {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw.uppercased() {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
            } else if ch == "-" || ch == "–" || ch == "—" || ch == " " {
                continue
            } else {
                return nil
            }
        }
        return out
    }

    private static func isEligiblePersistentCompact(_ compact: String) -> Bool {
        let len = compact.count
        guard len >= 6 && len <= 34 else { return false }
        let digits = compact.filter { $0.isNumber }.count
        let letters = compact.filter { $0.isLetter }.count
        if letters == 0 {
            return digits >= 7
        }
        return digits >= 4 && len >= 6
    }
}

/// Production-grade English-First Deterministic PII & Secret Detector (< 1ms per frame).
///
/// Designed for Computer-Use Agent (e.g. Skydive) high-risk screen protection:
/// 1. Cloud / AI / Developer secrets (OpenAI, Anthropic, AWS, Azure, Google, Twilio, GitHub, GitLab, Stripe, Slack, JWT, PEM, DB/HTTP Auth URIs)
/// 2. Financial & Payment PII (BIN/IIN + Luhn Cards, IBAN Mod 97-10, US ABA Routing, Bank Account numbers, CVV/PIN)
/// 3. Government, Tax & Healthcare IDs:
///    - US SSN (formatted, spaced, & context-gated 9-digit), US EIN (valid IRS prefixes), US ITIN
///    - International Passports, Visas & National IDs via **ICAO 9303 MRZ** (TD3 / TD2 / TD1 with 7-3-1 Mod-10 check digits) + document-level field propagation
///    - General 1-line & 2-line stacked Form/Card lookahead (Passports, Driver's Licenses, Health/Insurance Member IDs, Bank Statements, DOB fields)
/// 4. High-precision Contact & Auth PII (Email, US/NANP & International E.164 Phone, word-bounded OTP/2FA, context-gated Passwords)
/// 5. Zero bare context-free password-shape heuristics (eliminates browser URL / query-string false positives)
public final class PIIDetector: @unchecked Sendable {
    public let vault: SessionTokenVault

    private struct Rule {
        let category: String
        let regex: NSRegularExpression
        let captureGroup: Int
        let requiredLineContextRegex: NSRegularExpression?
        let validator: ((_ match: String, _ fullLine: String, _ matchRange: Range<String.Index>) -> Bool)?
    }

    private let rules: [Rule]
    private let cacheLock = NSLock()
    private var customRules: [Rule] = []
    private var cleanLineCache: Set<String> = []
    private var cleanLineCachePersistentVersion: UInt64 = 1
    private let maxCleanCacheSize = 4096
    private var configVersion: UInt64 = 1

    private static let persistentCandidateRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9.$\-<])(?:[A-Z]\d{7,11}|[A-Z0-9]{2,6}(?:-[A-Z0-9]{2,8}){1,3}|[A-Z0-9]{6,14}|\d{3}[-\s]?\d{2}[-\s]?\d{4}|\d[\d\s-]{5,18}\d)(?![A-Za-z0-9.%<])"#
    )
    private static let routingKeywordRegex = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9])(?:routing(?:\s*(?:no\.?|number|#))?|aba|wire|ach|swift|rtn)(?![A-Za-z0-9])"#
    )

    private static let pemBeginRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----"#
    )
    private static let pemEndRegex = try! NSRegularExpression(
        pattern: #"-----END (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----"#
    )
    /// Matches single-line JSON-escaped PEM keys (e.g. GCP service account `"private_key": "-----BEGIN PRIVATE KEY-----\nMIIE...\n-----END PRIVATE KEY-----\n"`).
    private static let pemSingleLineRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----(?:\\n|\s)+[A-Za-z0-9+/=\\n\s]{20,}(?:-----END (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----)?"#
    )
    private static let pemHeaderLineRegex = try! NSRegularExpression(
        pattern: #"(?i)^(?:Proc-Type|DEK-Info|Version|Comment)\s*:"#
    )
    private static let pemBase64LineRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9+/=]{16,}$"#
    )

    /// Universal placeholder literals adjacent to `password = ...` in sample configs — never actual secrets.
    private static let placeholderLiterals: Set<String> = [
        "true", "false", "null", "nil", "none", "required", "optional",
        "placeholder", "example", "sample", "changeme", "redacted", "undefined",
        "your_password", "your_api_key", "password"
    ]

    // Country calling codes, including global services, from libphonenumber's
    // CountryCodeToRegionCodeMap. The phone regex already separates the code from the local number.
    private static let countryCallingCodes: Set<Int> = [
        1, 7, 20, 27, 30, 31, 32, 33, 34, 36, 39, 40, 41, 43, 44, 45,
        46, 47, 48, 49, 51, 52, 53, 54, 55, 56, 57, 58, 60, 61, 62, 63,
        64, 65, 66, 81, 82, 84, 86, 90, 91, 92, 93, 94, 95, 98, 211, 212,
        213, 216, 218, 220, 221, 222, 223, 224, 225, 226, 227, 228, 229, 230, 231, 232,
        233, 234, 235, 236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 247, 248,
        249, 250, 251, 252, 253, 254, 255, 256, 257, 258, 260, 261, 262, 263, 264, 265,
        266, 267, 268, 269, 290, 291, 297, 298, 299, 350, 351, 352, 353, 354, 355, 356,
        357, 358, 359, 370, 371, 372, 373, 374, 375, 376, 377, 378, 380, 381, 382, 383,
        385, 386, 387, 389, 420, 421, 423, 500, 501, 502, 503, 504, 505, 506, 507, 508,
        509, 590, 591, 592, 593, 594, 595, 596, 597, 598, 599, 670, 672, 673, 674, 675,
        676, 677, 678, 679, 680, 681, 682, 683, 685, 686, 687, 688, 689, 690, 691, 692,
        800, 808, 850, 852, 853, 855, 856, 870, 878, 880, 881, 882, 883, 886, 888, 960,
        961, 962, 963, 964, 965, 966, 967, 968, 970, 971, 972, 973, 974, 975, 976, 977,
        979, 992, 993, 994, 995, 996, 998,
    ]

    /// Valid IRS EIN two-digit campus prefixes (excludes invalid prefixes like 00, 07, 08, 09, 17, 18, 19, 28, 29, 49, 69, 70, 78, 79, 89).
    private static let validEINPrefixes: Set<Int> = {
        var s = Set<Int>()
        for p in [1, 2, 3, 4, 5, 6, 10, 11, 12, 13, 14, 15, 16, 20, 21, 22, 23, 24, 25, 26, 27,
                  30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48,
                  50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68,
                  71, 72, 73, 74, 75, 76, 77, 80, 81, 82, 83, 84, 85, 86, 87, 88,
                  90, 91, 92, 93, 94, 95, 98, 99] {
            s.insert(p)
        }
        return s
    }()

    // MARK: - General 2-Line Stacked Form / ID Card Header Matchers

    private struct StackedFieldSpec {
        let category: String
        let headerRegex: NSRegularExpression
        let valueRegex: NSRegularExpression
        let validator: ((String) -> Bool)?
    }

    private static let negatedCardLabelRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:fake|invalid|bad|dummy|mock|example|sample)\s+(?:(?:credit|debit|payment)\s+)?(?:card(?:\s*(?:no\.?|number|#))?|cc(?:\s*(?:no\.?|number|#|:))?|(?:visa|mastercard|amex)(?:\s+card)?)\s*[:=#\-–—]?\s*$"#
    )

    private static let stackedFieldSpecs: [StackedFieldSpec] = [
        // Passports (cropped/non-MRZ views, US/CA/UK/EU/AU): "Passport No./N° de passeport" -> "ZE000509"
        StackedFieldSpec(
            category: "PASSPORT_NO",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:passport\s*(?:no\.?|number|#)|document\s*(?:no\.?|number|#))(?![A-Za-z0-9])"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Z0-9]{6,12}(?![A-Za-z0-9])"#),
            validator: { raw in
                let digits = raw.filter { $0.isNumber }.count
                return digits >= 4 && raw.allSatisfy { $0.isUppercase || $0.isNumber }
            }
        ),
        // Driver's Licenses / State IDs: "Driver's License", "DL#", "DLN", "License No." -> "D1234567" / "S530-421-88-123-0"
        StackedFieldSpec(
            category: "DRIVER_LICENSE",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:driver'?s?\s*licen[cs]e(?:\s*(?:no\.?|number|#))?|dl\s*(?:no\.?|#)|dln|lic(?:ense)?\s*(?:no\.?|number|#))(?![A-Za-z0-9])"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Z0-9][A-Z0-9-]{4,18}[A-Z0-9](?![A-Za-z0-9])"#),
            validator: { raw in
                let compact = raw.filter { $0 != "-" }
                guard compact.count >= 5 && compact.count <= 16 else { return false }
                let digits = compact.filter { $0.isNumber }.count
                return digits >= 4 && !PIIDetector.looksLikeYearOrDate(raw)
            }
        ),
        // Health Insurance / Medical Cards / Patient Portals: "Member ID", "Policy #", "MRN", "Subscriber ID"
        StackedFieldSpec(
            category: "HEALTH_ID",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:member\s*id|subscriber\s*id|policy\s*(?:no\.?|number|#)|medical\s*record(?:\s*(?:no\.?|number|#))?|mrn|health\s*card(?:\s*(?:no\.?|number|#))?|medicare\s*(?:no\.?|number|id|#))(?![A-Za-z0-9])"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Z0-9][A-Z0-9-]{5,18}[A-Z0-9](?![A-Za-z0-9])"#),
            validator: { raw in
                let compact = raw.filter { $0 != "-" }
                guard compact.count >= 6 && compact.count <= 18 else { return false }
                let digits = compact.filter { $0.isNumber }.count
                return digits >= 4 && !PIIDetector.looksLikeYearOrDate(raw)
            }
        ),
        // Bank Statements, Brokerage, Retirement & Checks:
        // "Account Number", "Brokerage", "ROTH IRA", "Traditional IRA", "401(k)", "HSA", "Checking" -> "263290291" / "Z49201837"
        StackedFieldSpec(
            category: "ACCOUNT",
            headerRegex: try! NSRegularExpression(
                pattern: #"(?i)\b(?:bank\s*account(?:\s*(?:no\.?|number|id|#))?|brokerage(?:\s*(?:link|account|acct))?|roth\s*ira|traditional\s*ira|rollover\s*ira|inherited\s*ira|sep\s*ira|simple\s*ira|401\s*\(?k\)?|403\s*\(?b\)?|457\s*\(?b\)?|529\s*(?:plan|account)?|hsa(?:\s*account)?|individual\s*(?:brokerage|account)|joint\s*wros|margin\s*account|cash\s*management(?:\s*account)?|account(?:\s*(?:no\.?|number|id|#))?|acct\.?(?:\s*(?:no\.?|number|id|#))?|checking(?:\s*(?:account|acct))?|savings(?:\s*(?:account|acct))?)(?![A-Za-z0-9])"#
            ),
            valueRegex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9.$\-])([A-Z]\d{7,11}|\d[\d\s-]{5,18}\d)(?![A-Za-z0-9.%])"#),
            validator: { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.contains(".") || trimmed.contains(",") || trimmed.contains("$") || trimmed.contains("%") {
                    return false
                }
                let digits = trimmed.filter { $0.isNumber }
                let hasLetter = trimmed.contains(where: { $0.isLetter })
                if hasLetter {
                    return digits.count >= 7 && digits.count <= 11
                }
                return digits.count >= 6 && digits.count <= 17 && !PIIDetector.looksLikeYearOrDate(trimmed)
            }
        ),
        // Stacked SSN / Tax ID headers: "Social Security Number\n123 45 6789"
        StackedFieldSpec(
            category: "SSN",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:social\s*security(?:\s*(?:no\.?|number|#))?|ssn|ss#)(?![A-Za-z0-9])"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?<!\d)(?!000|666|9\d{2})\d{3}[-\s]?(?!00)\d{2}[-\s]?(?!0000)\d{4}(?!\d)"#),
            validator: nil
        ),
        // Stacked CVV / Security Code on payment forms
        StackedFieldSpec(
            category: "CVV_PIN",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:cvv2?|cvc2?|security\s*code|card\s*pin|atm\s*pin)\b"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?<!\d)\d{3,4}(?!\d)"#),
            validator: { raw in !PIIDetector.looksLikeCalendarYear(raw) }
        ),
        // Stacked Credit / Debit Card headers (tolerates 1-digit OCR misread breaking Luhn under explicit card header)
        StackedFieldSpec(
            category: "CARD",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:cc\s*(?:no\.?|number|#)|credit\s*card(?:\s*(?:no\.?|number|#))?|debit\s*card(?:\s*(?:no\.?|number|#))?|card\s*(?:no\.?|number|#))(?![A-Za-z0-9])"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])(?:(?:[0-9OoIl]{4}[-\s]){3}[0-9OoIl]{4}|3[47][0-9OoIl]{2}[-\s]?[0-9OoIl]{6}[-\s]?[0-9OoIl]{5}|[2-6][0-9OoIl]{15,18})(?![A-Za-z0-9])"#),
            validator: { raw in raw.filter({ $0.isLetter }).count <= 2 && PIIDetector.passesCardBIN(raw) }
        ),
        // Stacked Date of Birth on IDs / Passports / Medical Intake (supports bilingual "01 JAN /JAN 85" & "01 JAN TJAN" + "85")
        StackedFieldSpec(
            category: "DOB_DATE",
            headerRegex: try! NSRegularExpression(pattern: #"(?i)\b(?:date\s+of\s+birth|d\.?o\.?b\.?|birth\s*date)(?![A-Za-z0-9])"#),
            valueRegex: try! NSRegularExpression(pattern: #"(?i)(?:\b(?:0?[1-9]|1[0-2])[/\-.](?:0?[1-9]|[12]\d|3[01])[/\-.](?:19|20)?\d{2}\b|\b(?:19|20)\d{2}[/\-.](?:0?[1-9]|1[0-2])[/\-.](?:0?[1-9]|[12]\d|3[01])\b|\b(?:0?[1-9]|[12]\d|3[01])\s+(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*(?:\s*[/|\\T]?\s*[a-z]{2,4})?(?:\s+(?:19|20)?\d{2})?\b|\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+(?:19|20)?\d{2}\b)"#),
            validator: nil
        )
    ]

    public var ruleCount: Int {
        rules.count + cacheLock.withLock { customRules.count }
    }

    /// Updates Stage 1 custom keywords and regex rules from the rules file (hot-reload safe).
    public func updateCustomRules(keywords: [String], regexRules: [CustomRegexRule]) {
        var compiled: [Rule] = []
        compiled.reserveCapacity(keywords.count + regexRules.count)

        for kw in keywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: trimmed)
            let startsWord = trimmed.first.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } ?? false
            let endsWord = trimmed.last.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } ?? false
            let leftBound = startsWord ? #"(?<![A-Za-z0-9_])"# : ""
            let rightBound = endsWord ? #"(?![A-Za-z0-9_])"# : ""
            if let rx = try? NSRegularExpression(pattern: "(?i)\(leftBound)\(escaped)\(rightBound)") {
                compiled.append(Rule(
                    category: "CUSTOM",
                    regex: rx,
                    captureGroup: 0,
                    requiredLineContextRegex: nil,
                    validator: nil
                ))
            }
        }

        for (index, rr) in regexRules.enumerated() {
            let rx: NSRegularExpression
            do { rx = try rr.compilePattern() }
            catch {
                // File-backed rules are validated before reaching the detector. Preserve the valid rules for direct callers.
                CustomRulesConfig.logFailure("Skip invalid programmatic regexRules[\(index)].pattern", error: error)
                continue
            }
            let rawCat = rr.category.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let safeCat = rawCat.isEmpty ? "CUSTOM" : String(rawCat.map { ($0.isLetter || $0.isNumber) ? $0 : "_" }.prefix(18))
            compiled.append(Rule(
                category: safeCat,
                regex: rx,
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ))
        }

        cacheLock.withLock {
            customRules = compiled
            configVersion &+= 1
            cleanLineCache.removeAll(keepingCapacity: true)
        }
    }

    public init(vault: SessionTokenVault = SessionTokenVault()) {
        self.vault = vault
        self.rules = [
            // =================================================================
            // 1. CLOUD / AI / DEVELOPER SECRETS (Gitleaks / TruffleHog patterns)
            // =================================================================
            Rule(
                category: "ANTHROPIC_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])[sS][kK][-–—][aA][nN][tT][-–—](?:[aA][pP][iI]\d{2}[-–—])?[A-Za-z0-9_-]{10,}"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 2.8 }
            ),
            Rule(
                category: "OPENAI_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])(?:[sS][kK][-–—](?:[pP][rR][oO][jJiI1]|[sS][vV][cC][aA][cC][cC][tT]|[lL][iI][vV][eE]|[tT][eE][sS][tT])[-–—][A-Za-z0-9_-]{10,}|[sS][kK][-–—][A-Za-z0-9_-]{20,})"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 2.8 }
            ),
            Rule(
                category: "GOOGLE_API_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "AWS_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{16}(?![A-Za-z0-9])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "AWS_SECRET_KEY",
                regex: try! NSRegularExpression(pattern: #"(?i)(?:aws_?secret_?(?:access_?)?key|secret_?access_?key)\s*[:=]\s*["']?([A-Za-z0-9/+=]{40})["']?(?![A-Za-z0-9/+=])"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 3.5 }
            ),
            Rule(
                category: "AZURE_KEY",
                regex: try! NSRegularExpression(pattern: #"(?i)(?:AccountKey|SharedAccessKey)\s*=\s*([A-Za-z0-9+/=%]{30,100})"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 3.3 }
            ),
            Rule(
                category: "TWILIO_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])(SK[0-9a-fA-F]{32})(?![A-Za-z0-9])"#),
                captureGroup: 1,
                requiredLineContextRegex: try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:twilio|api[_\s-]?key|auth[_\s-]?token|sid)(?![A-Za-z0-9])"#),
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 3.2 }
            ),
            Rule(
                category: "GITHUB_TOKEN",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{40,})(?![A-Za-z0-9_])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "GITLAB_TOKEN",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])glpat-[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "HF_TOKEN",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])hf_[A-Za-z0-9]{24,}(?![A-Za-z0-9_])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "SLACK_TOKEN",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])xox[baprs]-[0-9A-Za-z-]{15,}(?![A-Za-z0-9_-])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "STRIPE_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])(?:[sr]k_(?:live|test)_[0-9A-Za-z]{20,}|whsec_[0-9A-Za-z]{24,})(?![A-Za-z0-9_])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "SENDGRID_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])SG\.[A-Za-z0-9_-]{18,}\.[A-Za-z0-9_-]{24,}(?![A-Za-z0-9_-])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "NPM_PYPI_TOKEN",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])(?:npm_[A-Za-z0-9]{30,}|pypi-[A-Za-z0-9_-]{40,})(?![A-Za-z0-9_-])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "JWT",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            // Single-line JSON-escaped PEM key (e.g. GCP service account JSON) checked BEFORE header-only PEM rule
            Rule(
                category: "PRIVATE_KEY",
                regex: PIIDetector.pemSingleLineRegex,
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            Rule(
                category: "PRIVATE_KEY",
                regex: PIIDetector.pemBeginRegex,
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            // Supports postgres/postgresql/mysql/mongodb/mongodb+srv/redis/rediss/amqp/amqps + HTTP(S) basic auth,
            // including user-less `redis://:pass@host` and passwords containing `@` (`user:P@ss99@host`).
            Rule(
                category: "DB_URI_SECRET",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])(?:(?:postgres(?:ql)?|mysql|mongodb(?:\+srv)?|rediss?|amqps?)://[^:\s/@]*|(?:https?)://[^:\s/@]+):([^\s/]+)@[^\s/@]+"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in raw.count >= 4 }
            ),
            Rule(
                category: "AUTH_BEARER",
                regex: try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:Bearer|Basic)\s+([A-Za-z0-9._~+/=-]{18,})(?![A-Za-z0-9._~+/=-])"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 3.2 }
            ),

            // =================================================================
            // 2. GOVERNMENT, TAX & IDENTITY IDs (SSN, EIN, ITIN, Passport, DL, Health ID)
            // =================================================================
            Rule(
                category: "SSN",
                regex: try! NSRegularExpression(pattern: #"(?<!\d)(?!000|666|9\d{2})\d{3}[-–—](?!00)\d{2}[-–—](?!0000)\d{4}(?!\d)"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            // Spaced or unformatted 9-digit SSN when explicitly labeled (e.g. "SSN: 123 45 6789", "Social Security 123456789")
            Rule(
                category: "SSN",
                regex: try! NSRegularExpression(pattern: #"(?<!\d)((?!000|666|9\d{2})\d{3}\s?(?!00)\d{2}\s?(?!0000)\d{4})(?!\d)"#),
                captureGroup: 1,
                requiredLineContextRegex: try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:ssn|social[\s_]*security|ss#)(?![A-Za-z0-9])"#),
                validator: nil
            ),
            // US Employer Identification Number (XX-XXXXXXX, valid IRS prefix + tax context)
            Rule(
                category: "US_EIN",
                regex: try! NSRegularExpression(pattern: #"(?<!\d)(\d{2}-\d{7})(?!\d)"#),
                captureGroup: 1,
                requiredLineContextRegex: try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:ein|fein|employer[\s_]*id|federal[\s_]*tax|tax[\s_]*id|w-?2|w-?9|1099)(?![A-Za-z0-9])"#),
                validator: { raw, _, _ in
                    guard let prefix = Int(raw.prefix(2)) else { return false }
                    return PIIDetector.validEINPrefixes.contains(prefix)
                }
            ),
            // US Individual Taxpayer Identification Number (9XX-[56789]X-XXXX + tax context)
            Rule(
                category: "US_ITIN",
                regex: try! NSRegularExpression(pattern: #"(?<!\d)(9\d{2}[-\s]?(?:[56]\d|7[0-9]|8[0-8]|9[0-24-9])[-\s]?\d{4})(?!\d)"#),
                captureGroup: 1,
                requiredLineContextRegex: try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:itin|taxpayer|irs|tax[\s_]*id)(?![A-Za-z0-9])"#),
                validator: nil
            ),
            // Same-line Passport Number ("Passport No: ZE000509", "Passport # A12345678") — strictly uppercase alphanumeric
            Rule(
                category: "PASSPORT_NO",
                regex: try! NSRegularExpression(pattern: #"(?i)\bpassport\s*(?:no\.?|number|#)\s*[=:#]?\s*((?-i:[A-Z0-9]{6,12}))(?![A-Za-z0-9])"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    raw.filter({ $0.isNumber }).count >= 4 && raw.allSatisfy({ $0.isUppercase || $0.isNumber })
                }
            ),
            // Same-line Driver's License ("DL#: D1234567", "Driver's License: S530-421-88-123-0")
            Rule(
                category: "DRIVER_LICENSE",
                regex: try! NSRegularExpression(pattern: #"(?i)\b(?:driver'?s?\s*licen[cs]e(?:\s*(?:no\.?|number|#))?|dl\s*(?:no\.?|#)|dln)\s*[:=#]?\s*([A-Z0-9][A-Z0-9-]{4,18}[A-Z0-9])(?![A-Za-z0-9])"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    let compact = raw.filter { $0 != "-" }
                    return compact.count >= 5 && compact.count <= 16 && compact.filter({ $0.isNumber }).count >= 4
                }
            ),
            // Same-line Health / Insurance Member ID ("Member ID: W123456789", "Policy #: POL-9982716", "MRN: 8827162")
            Rule(
                category: "HEALTH_ID",
                regex: try! NSRegularExpression(pattern: #"(?i)\b(?:member\s*id|subscriber\s*id|policy\s*(?:no\.?|number|#)|medical\s*record(?:\s*(?:no\.?|number|#))?|mrn|medicare\s*(?:no\.?|number|id|#))\s*[:=#]?\s*([A-Z0-9][A-Z0-9-]{5,18}[A-Z0-9])(?![A-Za-z0-9])"#),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    let compact = raw.filter { $0 != "-" }
                    return compact.count >= 6 && compact.count <= 18 && compact.filter({ $0.isNumber }).count >= 4
                }
            ),

            // Same-line explicit Date of Birth (`DOB 04/12/1988`, `DOB: 1994-08-22`, `born March 15, 1991`, `birthday is April 12, 1988`)
            Rule(
                category: "DOB_DATE",
                regex: try! NSRegularExpression(
                    pattern: #"(?i)\b(?:dob|d\.?o\.?b\.?|date\s+of\s+birth|birth\s*date|birthday|born)(?:\s+(?:is|on))?\s*[=:]?\s*(\d{1,2}[/\-.]\d{1,2}[/\-.](?:19|20)?\d{2}|(?:19|20)\d{2}[/\-.]\d{1,2}[/\-.]\d{1,2}|(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+\d{1,2}(?:st|nd|rd|th)?,?\s+(?:19|20)\d{2}|\d{1,2}\s+(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(?:19|20)\d{2})\b"#
                ),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: nil
            ),

            // =================================================================
            // 3. FINANCIAL & PAYMENT PII (BIN/IIN + Luhn, IBAN Mod-97, ABA Routing, Bank Account)
            // =================================================================
            Rule(
                category: "CARD",
                regex: try! NSRegularExpression(
                    pattern: #"(?<!\d)(?:(?:[0-9OoIl]{4}[-\s]){3}[0-9OoIl]{4}|3[47][0-9]{2}[-\s]?[0-9]{6}[-\s]?[0-9]{5}|[2-6][0-9]{15,18})(?!\d)"#
                ),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.passesCardBINAndLuhn(raw) }
            ),
            // Explicitly labeled card number (`CC# 4494600010910385`, `CCNumber: ...`, `Credit Card: ...`, `Card Number: ...`):
            // validates major issuer BIN + exact length even if a 1-digit tiny-font OCR typo breaks Luhn.
            Rule(
                category: "CARD",
                regex: try! NSRegularExpression(
                    pattern: #"(?i)(?<![A-Za-z0-9])(?:cc\s*(?:no\.?|number|#)|cc\s*:|credit\s*card(?:\s*(?:no\.?|number|#))?|debit\s*card(?:\s*(?:no\.?|number|#))?|payment\s*card(?:\s*(?:no\.?|number|#))?|card\s*(?:no\.?|number|#)|visa|mastercard|amex)\s*[:=#\-–—]?\s*((?:[0-9OoIl]{4}[-\s]){3}[0-9OoIl]{4}|3[47][0-9OoIl]{2}[-\s]?[0-9OoIl]{6}[-\s]?[0-9OoIl]{5}|[2-6][0-9OoIl]{15,18})(?![A-Za-z0-9])"#
                ),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, fullLine, range in
                    guard raw.filter({ $0.isLetter }).count <= 2 else { return false }
                    guard PIIDetector.passesCardBIN(raw) else { return false }
                    let prefix = fullLine[..<range.lowerBound]
                    let windowStart = prefix.index(prefix.endIndex, offsetBy: -min(prefix.count, 48))
                    let tail = String(prefix[windowStart...])
                    let tailNS = NSRange(tail.startIndex..<tail.endIndex, in: tail)
                    if PIIDetector.negatedCardLabelRegex.firstMatch(in: tail, range: tailNS) != nil {
                        return false
                    }
                    return true
                }
            ),
            // IBAN (ISO 13616 + ISO 7064 Mod 97-10)
            Rule(
                category: "IBAN",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Z]{2}\d{2}(?:[\s-]?[A-Z0-9]{4}){2,7}(?:[\s-]?[A-Z0-9]{1,4})?(?![A-Za-z0-9])"#),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in PIIDetector.passesIBANChecksum(raw) }
            ),
            // Same-line Bank / Brokerage / Retirement Account Number (checked BEFORE BANK_ROUTING so
            // `"Brokerage: 263290291 · Routing number"` is accurately classified as `ACCOUNT`, never mislabeled `BANK_ROUTING`!)
            Rule(
                category: "ACCOUNT",
                regex: try! NSRegularExpression(
                    pattern: #"(?i)\b(?:bank\s*account(?:\s*(?:no\.?|number|id|#))?|brokerage(?:\s*(?:link|account|acct))?|roth\s*ira|traditional\s*ira|rollover\s*ira|inherited\s*ira|sep\s*ira|simple\s*ira|401\s*\(?k\)?|403\s*\(?b\)?|457\s*\(?b\)?|529\s*(?:plan|account)?|hsa(?:\s*account)?|individual\s*(?:brokerage|account)|joint\s*wros|margin\s*account|cash\s*management(?:\s*account)?|account(?:\s*(?:no\.?|number|id|#))?|acct\.?(?:\s*(?:no\.?|number|id|#))?|checking(?:\s*(?:account|acct))?|savings(?:\s*(?:account|acct))?)\s*(?:no\.?|number|id|#|ending(?:\s+(?:in|with))?)?\s*[:=#\-–—]?\s*((?-i:[A-Z]\d{7,11})|\d[\d\s-]{5,16}\d)(?![A-Za-z0-9%]|\.\d)"#
                ),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, fullLine, range in
                    if range.lowerBound > fullLine.startIndex {
                        let prev = fullLine[fullLine.index(before: range.lowerBound)]
                        if prev == "$" || prev == "." { return false }
                    }
                    let lower = fullLine.lowercased()
                    let badCtx = ["order", "invoice", "tracking", "ticket", "meeting", "zoom", "shipment", "build", "version", "settings"]
                    if badCtx.contains(where: { lower.contains($0) }) { return false }
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    if trimmed.contains(".") || trimmed.contains(",") || trimmed.contains("$") || trimmed.contains("%") {
                        return false
                    }
                    let digits = trimmed.filter { $0.isNumber }
                    let hasLetter = trimmed.contains(where: { $0.isLetter })
                    if hasLetter {
                        return digits.count >= 7 && digits.count <= 11
                    }
                    return digits.count >= 6 && digits.count <= 17 && !PIIDetector.looksLikeYearOrDate(trimmed)
                }
            ),
            // US ABA 9-digit Bank Routing Number (weighted mod-10 + preceding or parenthesized routing keyword;
            // refuses to match across `·` / `|` separators or trailing button labels like `"263290291 Routing number"`)
            Rule(
                category: "BANK_ROUTING",
                regex: try! NSRegularExpression(pattern: #"(?<!\d)([0-3]\d{8})(?!\d)"#),
                captureGroup: 1,
                requiredLineContextRegex: PIIDetector.routingKeywordRegex,
                validator: { raw, fullLine, range in
                    guard PIIDetector.passesABARoutingChecksum(raw) else { return false }
                    return PIIDetector.isNearRoutingKeyword(in: fullLine, matchRange: range)
                }
            ),
            // Crypto 64-hex private key (context-gated)
            Rule(
                category: "CRYPTO_KEY",
                regex: try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])(?:0x)?([a-fA-F0-9]{64})(?![A-Za-z0-9])"#),
                captureGroup: 0,
                requiredLineContextRegex: try! NSRegularExpression(pattern: #"(?i)(?<![A-Za-z0-9])(?:private|privkey|wallet|seed|mnemonic|eth|ethereum|solana|btc)(?![A-Za-z0-9])"#),
                validator: { raw, _, _ in PIIDetector.shannonEntropy(raw) >= 3.4 }
            ),

            // =================================================================
            // 4. CONTACT PII (Email, US/CA NANP & International E.164 Phone)
            // =================================================================
            // Strict RFC-aligned email — stops cleanly before sentence-end `. Please`, never matches `@slack. thanks`.
            Rule(
                category: "EMAIL",
                regex: try! NSRegularExpression(
                    pattern: #"(?<![A-Za-z0-9._%+-])[A-Za-z0-9_%+-]+(?:\.[A-Za-z0-9_%+-]+)*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"#
                ),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    guard let atIdx = raw.firstIndex(of: "@") else { return false }
                    let local = raw[..<atIdx]
                    guard !local.isEmpty else { return false }
                    let domain = raw[raw.index(after: atIdx)...]
                    guard let dotIdx = domain.lastIndex(of: ".") else { return false }
                    let tld = domain[domain.index(after: dotIdx)...]
                    return tld.count >= 2 && tld.count <= 12 && tld.allSatisfy({ $0.isASCII && $0.isLetter })
                }
            ),
            // North American Phone (NANP strict bounds)
            Rule(
                category: "US_PHONE",
                regex: try! NSRegularExpression(
                    pattern: #"(?<!\d)(?:\+1[-\s.]?)?(?:\([2-9]\d{2}\)[-\s.]?|[2-9]\d{2}[-\s.])[2-9]\d{2}[-\s.]\d{4}(?!\d)"#
                ),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: nil
            ),
            // International E.164 Formatted Phone (e.g. "+44 20 7946 0958", "+49 30 1234567", "+61 412 345 678")
            Rule(
                category: "PHONE",
                regex: try! NSRegularExpression(
                    pattern: #"(?<![A-Za-z0-9+])\+(?:[2-9]\d{0,2}|1[2-9]\d)[-\s](?:\(?\d{1,4}\)?[-\s]?){2,4}\d{2,4}(?!\d)"#
                ),
                captureGroup: 0,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    guard let code = Int(raw.dropFirst().prefix(while: { $0.isASCII && $0.isNumber })),
                          PIIDetector.countryCallingCodes.contains(code) else { return false }
                    return (9...15).contains(raw.filter(\.isNumber).count)
                }
            ),

            // =================================================================
            // 5. CONTEXT-GATED SENSITIVE CODES & PASSWORDS (Zero URL FPs!)
            // =================================================================
            // Word-bounded OTP/2FA proximity rule (never matches "otp" inside "footprint"; never redacts year "2026"!)
            Rule(
                category: "OTP_CODE",
                regex: try! NSRegularExpression(pattern: #"(?<!\d)(\d{4,8})(?!\d)"#),
                captureGroup: 1,
                requiredLineContextRegex: try! NSRegularExpression(
                    pattern: #"(?i)\b(?:otp|2fa|mfa|verification\s+code|security\s+code|one[-\s]time(?:\s+(?:code|passcode|password|pin))?|auth(?:entication)?\s+code|login\s+code|confirm(?:ation)?\s+code|passcode)\b"#
                ),
                validator: { raw, fullLine, range in
                    // Reject standalone calendar years (`expires in 2026`, `© 2025`, `2026-04-01`)
                    if PIIDetector.looksLikeCalendarYearInContext(raw, fullLine: fullLine, range: range) {
                        return false
                    }
                    // Require the numeric code to appear within 48 chars of an OTP keyword on the line
                    return PIIDetector.isNearOTPKeyword(in: fullLine, matchRange: range, maxDistance: 48)
                }
            ),
            Rule(
                category: "CVV_PIN",
                regex: try! NSRegularExpression(
                    pattern: #"(?i)(?<![A-Za-z0-9])(?:(?:cvv2?|cvc2?|security\s*code|(?:atm|card|debit|credit|bank|unlock)\s+pin|pin\s*code)\s*[:=#]?\s*|\bpin\s*[:=#]\s*)(\d{3,6})(?!\d)"#
                ),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, fullLine, range in
                    !PIIDetector.looksLikeCalendarYearInContext(raw, fullLine: fullLine, range: range)
                }
            ),
            // Structured Secret Key-Value (`api_key = ...`, `client_secret: ...`, `db_password = ...`)
            Rule(
                category: "SECRET",
                regex: try! NSRegularExpression(
                    pattern: #"(?i)(?<![A-Za-z0-9_])(?:api_?key|secret_?key|access_?token|refresh_?token|auth_?token|private_?key|client_?secret|signing_?secret|webhook_?secret|aws_secret_access_key|password|passwd|db_?password)\s*[=:]\s*["']?([^\s"'<>]*[^\s"'<>:.,;?])["']?"#
                ),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    guard raw.count >= 10 else { return false }
                    if PIIDetector.isInvalidPasswordCandidate(raw) { return false }
                    return PIIDetector.shannonEntropy(raw) >= 3.0
                }
            ),
            // Conversational English Passwords & Secret Codes (`password: mapleleaf88`, `wifi pwd is mapleleaf88`,
            // `My password is Pass!2026.`, `WiFi (5GHz) password is Tr0ub4dor&3xK!`, `secret WiFi code bluehorsebattery99`)
            // Requires explicit `is`/`:`/`=` after short `pwd`/`pw`/`secret code`/`recovery code` so shell `pwd /Users/dev` NEVER FPs!
            Rule(
                category: "SECRET",
                regex: try! NSRegularExpression(
                    pattern: #"(?i)(?<![A-Za-z0-9_])(?:(?:password|passcode|passphrase|passwd|wi-?fi\s+(?:password|passcode|key|code))\s*(?:is\s+|[=:]\s*|\s+)|(?:pwd|pw|(?:secret|backup|recovery|access)\s+(?:code|passphrase))\s*(?:is\s+|[=:]\s*))["']?([^\s"'<>]*[^\s"'<>:.,;?])["']?"#
                ),
                captureGroup: 1,
                requiredLineContextRegex: nil,
                validator: { raw, _, _ in
                    guard raw.count >= 6 && raw.count <= 64 else { return false }
                    if PIIDetector.isInvalidPasswordCandidate(raw) { return false }
                    let hasLetter = raw.contains(where: { $0.isLetter })
                    let hasDigit = raw.contains(where: { $0.isNumber })
                    let hasNonHyphenSymbol = raw.contains(where: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" })
                    let hasUpperAndLower = raw.contains(where: { $0.isUppercase }) && raw.contains(where: { $0.isLowercase })
                    // Blocks lowercase hyphenated English modifiers (`case-sensitive`, `read-only`) while catching
                    // alphanumeric (`mapleleaf88`), mixed-symbol (`Pass!2026`, `Tr0ub4dor&3xK!`, `P@ss.2026!`), and mixed-case hyphenated passphrases.
                    guard hasLetter && (hasDigit || hasNonHyphenSymbol || (hasUpperAndLower && raw.contains("-"))) else {
                        return false
                    }
                    return PIIDetector.shannonEntropy(raw) >= 2.6
                }
            )
        ]
    }

    // MARK: - Multi-Line Stateful & Document-Aware Scanning

    /// Scans ordered top-to-bottom OCR/AX lines with three stateful/document-level engines:
    /// 1. **Multi-line PEM Private Keys** (standard + encrypted PKCS#1 with `Proc-Type:` / `DEK-Info:` + blank line).
    /// 2. **ICAO 9303 MRZ** (TD3 Passports, TD2 Visas, TD1 National IDs) with 7-3-1 Mod-10 verification + document-level
    ///    propagation of passport number, holder surname/given names, and DOB across the entire document frame!
    /// 3. **General 2-Line Stacked Form/Card Lookahead** (catches values printed directly beneath field headers on
    ///    Passports without MRZ, Driver's Licenses, Insurance Cards, Bank Statements, and Tax Forms).
    public func detectOrderedLines(_ lines: [String]) -> [[PIISpan]] {
        var inPEMBlock = false
        var pemSawHeaderMeta = false
        var out: [[PIISpan]] = Array(repeating: [], count: lines.count)

        // Pass 1: Line-by-line detection + Multi-line PEM state machine
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let fullNS = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)

            // Single-line JSON-escaped PEM key: detect normally without entering multi-line PEM state
            if Self.pemSingleLineRegex.firstMatch(in: trimmed, range: fullNS) != nil {
                out[idx] = detect(in: line)
                continue
            }

            if Self.pemBeginRegex.firstMatch(in: trimmed, range: fullNS) != nil {
                inPEMBlock = true
                pemSawHeaderMeta = false
                out[idx] = detect(in: line)
                continue
            }
            if Self.pemEndRegex.firstMatch(in: trimmed, range: fullNS) != nil {
                inPEMBlock = false
                pemSawHeaderMeta = false
                if !trimmed.isEmpty, let range = line.range(of: trimmed) {
                    let tok = vault.token(for: trimmed, category: "PRIVATE_KEY")
                    out[idx] = [PIISpan(category: "PRIVATE_KEY", tokenLabel: tok, range: range)]
                }
                continue
            }
            if inPEMBlock {
                if Self.pemHeaderLineRegex.firstMatch(in: trimmed, range: fullNS) != nil {
                    // Encrypted PKCS#1 header (`Proc-Type: 4,ENCRYPTED`, `DEK-Info: AES-128-CBC,...`)
                    pemSawHeaderMeta = true
                    if let range = line.range(of: trimmed) {
                        let tok = vault.token(for: trimmed, category: "PRIVATE_KEY")
                        out[idx] = [PIISpan(category: "PRIVATE_KEY", tokenLabel: tok, range: range)]
                    }
                    continue
                }
                if trimmed.isEmpty && pemSawHeaderMeta {
                    // Encrypted PEM allows a blank separator line between `DEK-Info:` and the base64 body
                    pemSawHeaderMeta = false
                    continue
                }
                if !trimmed.isEmpty,
                   Self.pemBase64LineRegex.firstMatch(in: trimmed, range: fullNS) != nil,
                   let range = line.range(of: trimmed) {
                    pemSawHeaderMeta = false
                    let tok = vault.token(for: trimmed, category: "PRIVATE_KEY")
                    out[idx] = [PIISpan(category: "PRIVATE_KEY", tokenLabel: tok, range: range)]
                    continue
                } else {
                    inPEMBlock = false
                    pemSawHeaderMeta = false
                }
            }

            out[idx] = detect(in: line)
        }

        // Pass 2: ICAO 9303 MRZ Detection (TD3 / TD2 / TD1) + Document-Level Propagation
        applyMRZDetectionAndPropagation(lines: lines, spans: &out)

        // Pass 3: General 2-Line Stacked Form / Card Field Lookahead (handles multi-column ID cards & forms)
        applyStackedFormLookahead(lines: lines, spans: &out)

        // Pass 4: Bidirectional Persistent-ID Propagation (if an Account #, Routing #, SSN, Passport #, etc. was
        // confirmed ANYWHERE in the document or earlier in the session — even below a bare duplicate line! — redact every match!)
        propagateConfirmedPersistentIDs(lines: lines, spans: &out)

        return out
    }

    /// Detects a single line with Stage 1 deterministic built-in + custom rules.
    public func detect(in text: String) -> [PIISpan] {
        guard text.count >= 2 else { return [] }

        let curPersistentVer = vault.currentPersistentVersion
        let (knownClean, extraRules, version): (Bool, [Rule], UInt64) = cacheLock.withLock {
            if cleanLineCachePersistentVersion != curPersistentVer {
                cleanLineCache.removeAll(keepingCapacity: true)
                cleanLineCachePersistentVersion = curPersistentVer
            }
            return (cleanLineCache.contains(text), customRules, configVersion)
        }
        if knownClean { return [] }

        let normalizedText = Self.normalizeOCRHomoglyphsPreservingUTF16(text)
        let fullNSRange = NSRange(normalizedText.startIndex..<normalizedText.endIndex, in: normalizedText)
        var rawMatches: [(category: String, range: Range<String.Index>, value: String)] = []

        func runRule(_ rule: Rule) {
            if let ctxRx = rule.requiredLineContextRegex {
                if ctxRx.firstMatch(in: normalizedText, range: fullNSRange) == nil {
                    return
                }
            }

            for match in rule.regex.matches(in: normalizedText, range: fullNSRange) {
                guard rule.captureGroup < match.numberOfRanges else { continue }
                let nsRange = match.range(at: rule.captureGroup)
                guard nsRange.location != NSNotFound,
                      let normRange = Range(nsRange, in: normalizedText),
                      let origRange = Range(nsRange, in: text) else {
                    continue
                }
                let substring = String(normalizedText[normRange])
                if let validator = rule.validator, !validator(substring, normalizedText, normRange) {
                    continue
                }
                rawMatches.append((rule.category, origRange, substring))
            }
        }

        for rule in rules { runRule(rule) }
        for rule in extraRules { runRule(rule) }

        var accepted: [(category: String, range: Range<String.Index>, value: String)] = []
        for candidate in rawMatches {
            let overlaps = accepted.contains { $0.range.overlaps(candidate.range) }
            if !overlaps {
                accepted.append(candidate)
            }
        }

        var result = accepted.map { item in
            let canonical = Self.canonicalVaultKey(for: item.value, category: item.category)
            let token = vault.token(for: canonical, category: item.category)
            return PIISpan(category: item.category, tokenLabel: token, range: item.range)
        }

        if vault.hasConfirmedPersistentIDs {
            appendConfirmedPersistentIDMatches(in: text, fullNSRange: fullNSRange, into: &result)
        }

        if result.isEmpty {
            let latestPersistentVer = vault.currentPersistentVersion
            cacheLock.withLock {
                guard configVersion == version, latestPersistentVer == cleanLineCachePersistentVersion else { return }
                if cleanLineCache.count >= maxCleanCacheSize {
                    cleanLineCache.removeAll(keepingCapacity: true)
                }
                cleanLineCache.insert(text)
            }
            return []
        }

        return result
    }

    private func appendConfirmedPersistentIDMatches(
        in line: String,
        fullNSRange: NSRange,
        into lineSpans: inout [PIISpan]
    ) {
        guard vault.hasConfirmedPersistentIDs else { return }
        var digitCount = 0
        for u in line.unicodeScalars {
            if u.value >= 48 && u.value <= 57 {
                digitCount += 1
                if digitCount >= 4 { break }
            }
        }
        guard digitCount >= 4 else { return }

        for match in Self.persistentCandidateRegex.matches(in: line, range: fullNSRange) {
            guard let range = Range(match.range, in: line) else { continue }
            if lineSpans.contains(where: { $0.range.overlaps(range) }) { continue }
            let val = String(line[range])
            if let hit = vault.lookupConfirmedPersistentID(val) {
                lineSpans.append(PIISpan(category: hit.category, tokenLabel: hit.tokenLabel, range: range))
            }
        }
    }

    public func propagateConfirmedPersistentIDs(lines: [String], spans: inout [[PIISpan]]) {
        guard vault.hasConfirmedPersistentIDs, lines.count == spans.count else { return }
        for idx in 0..<lines.count {
            let line = lines[idx]
            guard line.count >= 6 else { continue }
            let fullNS = NSRange(line.startIndex..<line.endIndex, in: line)
            appendConfirmedPersistentIDMatches(in: line, fullNSRange: fullNS, into: &spans[idx])
        }
    }

    /// Replaces any Stage 1 secrets inside an arbitrary string (e.g. ActionFirewall AX labels before audit logging).
    public func redactString(_ text: String) -> String {
        let spans = detect(in: text)
        guard !spans.isEmpty else { return text }
        var result = text
        for span in spans.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            result.replaceSubrange(span.range, with: span.tokenLabel)
        }
        return result
    }

    // MARK: - ICAO 9303 MRZ Verification & Document Propagation

    private struct ParsedMRZInfo {
        var docNumber: String?
        var surname: String?
        var givenNames: [String] = []
        var dobYYMMDD: String?
    }

    private func appendNonOverlappingSpan(
        category: String,
        range: Range<String.Index>,
        in line: String,
        into lineSpans: inout [PIISpan]
    ) {
        if lineSpans.contains(where: { $0.range.overlaps(range) }) { return }
        let rawVal = String(line[range])
        let canonical = Self.canonicalVaultKey(for: rawVal, category: category)
        let tok = vault.token(for: canonical, category: category)
        lineSpans.append(PIISpan(category: category, tokenLabel: tok, range: range))
    }

    private func appendMRZFullLineSpan(
        category: String,
        range: Range<String.Index>,
        in line: String,
        into lineSpans: inout [PIISpan]
    ) {
        // An ICAO 9303 MRZ line is an atomic whole-line secret; supersede any narrower sub-match on the line.
        lineSpans.removeAll { $0.range.overlaps(range) }
        let rawVal = String(line[range])
        let canonical = Self.canonicalVaultKey(for: rawVal, category: category)
        let tok = vault.token(for: canonical, category: category)
        lineSpans.append(PIISpan(category: category, tokenLabel: tok, range: range))
    }

    private func applyMRZDetectionAndPropagation(lines: [String], spans: inout [[PIISpan]]) {
        guard !lines.isEmpty else { return }

        var mrzInfo = ParsedMRZInfo()
        var foundAnyMRZ = false
        var mrzLineIndices: Set<Int> = []

        for (idx, line) in lines.enumerated() {
            // Skip ordinary English lowercase prose lines immediately so sentences like
            // "Checking acct 884120931422 balance" can NEVER be misparsed as ICAO 9303 MRZ!
            let words = line.split(whereSeparator: { $0.isWhitespace })
            let lowercaseWords = words.filter { w in w.contains(where: { $0.isLowercase }) && !w.contains("<") }
            guard lowercaseWords.count <= 1 else { continue }

            let norm = Self.normalizeMRZLine(line)
            guard norm.count >= 24 else { continue }

            // 1. TD3 / TD2 MRZ Line 2 (28-char prefix holds Doc# + chk1 + Nationality + DOB + chk2 + Sex + Expiry + chk3)
            if let td3Line2 = Self.parseTD3OrTD2Line2(norm) {
                foundAnyMRZ = true
                mrzLineIndices.insert(idx)
                if let r = Self.trimmedRange(of: line) {
                    appendMRZFullLineSpan(category: "PASSPORT_MRZ", range: r, in: line, into: &spans[idx])
                }
                if !td3Line2.docNumber.isEmpty { mrzInfo.docNumber = td3Line2.docNumber }
                if !td3Line2.dobYYMMDD.isEmpty { mrzInfo.dobYYMMDD = td3Line2.dobYYMMDD }
                continue
            }

            // 2. TD3 / TD2 MRZ Line 1 (`P<CANMARTIN<<SARAH<<<<...` or `V<...`)
            if let td3Line1 = Self.parseTD3OrTD2Line1(norm) {
                foundAnyMRZ = true
                mrzLineIndices.insert(idx)
                if let r = Self.trimmedRange(of: line) {
                    appendMRZFullLineSpan(category: "PASSPORT_MRZ", range: r, in: line, into: &spans[idx])
                }
                if let sn = td3Line1.surname { mrzInfo.surname = sn }
                if !td3Line1.givenNames.isEmpty { mrzInfo.givenNames = td3Line1.givenNames }
                continue
            }

            // 3. TD1 National ID / US Passport Card Line 1 (30 chars: `I<USA...` with doc# check digit at index 14)
            if let td1DocNum = Self.parseTD1Line1(norm) {
                foundAnyMRZ = true
                mrzLineIndices.insert(idx)
                if let r = Self.trimmedRange(of: line) {
                    appendMRZFullLineSpan(category: "ID_MRZ", range: r, in: line, into: &spans[idx])
                }
                if !td1DocNum.isEmpty { mrzInfo.docNumber = td1DocNum }
                continue
            }

            // 4. TD1 National ID Line 2 (`YYMMDD` + chk + Sex + Expiry + chk + Nationality)
            if let td1DOB = Self.parseTD1Line2(norm) {
                foundAnyMRZ = true
                mrzLineIndices.insert(idx)
                if let r = Self.trimmedRange(of: line) {
                    appendMRZFullLineSpan(category: "ID_MRZ", range: r, in: line, into: &spans[idx])
                }
                if !td1DOB.isEmpty { mrzInfo.dobYYMMDD = td1DOB }
                continue
            }
        }

        // TD1 Line 3 (`SURNAME<<GIVEN<<<`) when directly adjacent to a verified TD1 Line 1/2
        if foundAnyMRZ {
            for (idx, line) in lines.enumerated() where !mrzLineIndices.contains(idx) {
                let adjacentToMRZ = mrzLineIndices.contains(idx - 1) || mrzLineIndices.contains(idx + 1)
                guard adjacentToMRZ else { continue }
                let norm = Self.normalizeMRZLine(line)
                if norm.count >= 16, norm.contains("<<"), norm.allSatisfy({ $0.isUppercase || $0 == "<" }) {
                    mrzLineIndices.insert(idx)
                    if let r = Self.trimmedRange(of: line) {
                        appendMRZFullLineSpan(category: "ID_MRZ", range: r, in: line, into: &spans[idx])
                    }
                    let parsed = Self.splitMRZNameField(norm)
                    if mrzInfo.surname == nil, let sn = parsed.surname { mrzInfo.surname = sn }
                    if mrzInfo.givenNames.isEmpty { mrzInfo.givenNames = parsed.givenNames }
                }
            }
        }

        guard foundAnyMRZ else { return }

        // Document-level propagation: redact matching Doc Number, Holder Name, and DOB printed elsewhere on the same ID!
        let docNum = mrzInfo.docNumber?.trimmingCharacters(in: .whitespaces)
        var nameTokens: [String] = []
        if let sn = mrzInfo.surname, sn.count >= 3 { nameTokens.append(sn) }
        for gn in mrzInfo.givenNames where gn.count >= 3 { nameTokens.append(gn) }

        let dobInfo: (yy: String, mm: Int, dd: Int, monthAbbr: String)? = mrzInfo.dobYYMMDD.flatMap { yymmdd in
            let chars = Array(yymmdd)
            guard chars.count == 6,
                  let mm = Int(String(chars[2...3])), mm >= 1, mm <= 12,
                  let dd = Int(String(chars[4...5])), dd >= 1, dd <= 31 else {
                return nil
            }
            let months = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"]
            return (String(chars[0...1]), mm, dd, months[mm - 1])
        }

        for (idx, line) in lines.enumerated() where !mrzLineIndices.contains(idx) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let fullNS = NSRange(line.startIndex..<line.endIndex, in: line)

            // Propagate verified Document / Passport Number anywhere on the same document
            if let doc = docNum, doc.count >= 5 {
                let escaped = NSRegularExpression.escapedPattern(for: doc)
                if let rx = try? NSRegularExpression(pattern: "(?i)(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])") {
                    for m in rx.matches(in: line, range: fullNS) {
                        if let r = Range(m.range, in: line) {
                            appendNonOverlappingSpan(category: "PASSPORT_NO", range: r, in: line, into: &spans[idx])
                        }
                    }
                }
            }

            // Propagate verified Holder Surname / Given Name (even if default PERSON AI label is disabled!)
            for nameTok in nameTokens {
                let escaped = NSRegularExpression.escapedPattern(for: nameTok)
                if let rx = try? NSRegularExpression(pattern: "(?i)(?<![A-Za-z])\(escaped)(?![A-Za-z])") {
                    for m in rx.matches(in: line, range: fullNS) {
                        if let r = Range(m.range, in: line) {
                            appendNonOverlappingSpan(category: "ID_HOLDER", range: r, in: line, into: &spans[idx])
                        }
                    }
                }
            }

            // Propagate verified DOB (e.g. `01 JAN /JAN 85`, `01 JAN TJAN`, `85` adjacent to Date of birth)
            if let dob = dobInfo {
                let upper = trimmed.uppercased()
                let ddStr = String(format: "%02d", dob.dd)
                let dStr = "\(dob.dd)"
                let hasDay = upper.contains(ddStr) || (dob.dd < 10 && upper.range(of: "(?<!\\d)\(dStr)(?!\\d)", options: .regularExpression) != nil)
                let hasMonth = upper.contains(dob.monthAbbr) || upper.contains(String(format: "%02d", dob.mm))
                if hasDay && hasMonth && trimmed.count <= 32 {
                    if let r = Self.trimmedRange(of: line) {
                        appendNonOverlappingSpan(category: "DOB_DATE", range: r, in: line, into: &spans[idx])
                    }
                } else if trimmed == dob.yy || trimmed == "19\(dob.yy)" || trimmed == "20\(dob.yy)" {
                    // Handle Vision splitting the 2-digit birth year (`85`) into a separate box right next to `Date of birth`
                    let nearDOBHeader = (max(0, idx - 2)...min(lines.count - 1, idx + 2)).contains { j in
                        let jl = lines[j].lowercased()
                        return jl.contains("date of birth") || jl.contains("dob") || jl.contains("naissance")
                    }
                    if nearDOBHeader, let r = Self.trimmedRange(of: line) {
                        appendNonOverlappingSpan(category: "DOB_DATE", range: r, in: line, into: &spans[idx])
                    }
                }
            }
        }
    }

    /// General multi-column stacked form/card field lookahead (up to 4 lines for structured IDs, 2 lines for CVV).
    /// Catches values printed directly under field labels on Passports (without MRZ), Driver's Licenses,
    /// Health Insurance Cards, Bank Statements, Check Scans, and 2–4 column HR/Tax Forms without crossing prose.
    private func applyStackedFormLookahead(lines: [String], spans: inout [[PIISpan]]) {
        guard lines.count >= 2 else { return }

        // Track cells already claimed by an earlier column header during this stacked pass so adjacent
        // same-category columns (e.g. `Checking Account | Savings Account` -> `4920183742 | 8841209314`)
        // skip the prior column's cell and claim their own column's value instead of breaking early!
        var claimedByStacked = Set<Int>()
        let accountNavBarriers = ["settings", "preferences", "profile", "notifications", "sign out", "log out", "logout", "appearance", "privacy"]
        let accountBadValueCtx = ["order", "invoice", "tracking", "ticket", "meeting", "zoom", "shipment", "build", "version", "release", "commit", "issue", "settings", "user #", "pr #", "pid"]

        for i in 0..<(lines.count - 1) {
            let headerTrimmed = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            // Only treat compact field labels (<= 64 chars) without existing same-line matches as stacked headers
            guard headerTrimmed.count >= 3 && headerTrimmed.count <= 64 else { continue }
            guard spans[i].isEmpty else { continue }
            let headerLower = headerTrimmed.lowercased()
            let headerNS = NSRange(headerTrimmed.startIndex..<headerTrimmed.endIndex, in: headerTrimmed)

            for spec in Self.stackedFieldSpecs {
                if spec.category == "ACCOUNT" {
                    if headerLower.contains("% of account") || accountNavBarriers.contains(where: { headerLower.contains($0) }) {
                        continue
                    }
                }
                if spec.category == "CARD" {
                    let cardNegWords = ["fake ", "invalid ", "bad ", "dummy ", "mock ", "example ", "sample "]
                    if cardNegWords.contains(where: { headerLower.contains($0) }) {
                        continue
                    }
                }
                guard spec.headerRegex.firstMatch(in: headerTrimmed, range: headerNS) != nil else { continue }
                // If this header line ALREADY contains a value-shaped token on the same line that Pass 1 rejected
                // (e.g. a negated example or bad-checksum test line), it is not a standalone stacked column header.
                if spec.valueRegex.firstMatch(in: headerTrimmed, range: headerNS) != nil { continue }

                // Check line i+1 through i+4 (i+2 cap for bare 3-4 digit CVV) while every intervening line
                // remains a compact form cell/header; stop immediately upon hitting a long prose sentence or
                // crossing from a value row into a new stacked header block.
                let maxOffset = (spec.category == "CVV_PIN") ? 2 : 4
                var matchedValue = false
                var seenClaimedValueRow = false
                for offset in 1...min(maxOffset, lines.count - 1 - i) {
                    let candIdx = i + offset
                    let candLine = lines[candIdx]
                    let candTrimmed = candLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if candTrimmed.isEmpty {
                        if offset >= 2 { break }
                        continue
                    }
                    let words = candTrimmed.split(whereSeparator: { $0.isWhitespace })
                    // Never grab prose sentences or leapfrog across prose paragraphs into unrelated numbers
                    if candTrimmed.count > 48 || words.count > 6 { break }
                    if offset >= 2, words.count >= 4,
                       candTrimmed.hasSuffix(".") || candTrimmed.hasSuffix("?") || candTrimmed.hasSuffix("!") {
                        break
                    }

                    // Skip cells already claimed by an earlier column header in this stacked pass so the
                    // second same-category column (`Savings Account`) continues to its own column's value!
                    if claimedByStacked.contains(candIdx) {
                        seenClaimedValueRow = true
                        continue
                    }

                    // If this cell already holds a span of THIS same category from Pass 1 (not claimed by a
                    // previous stacked header), claim it as satisfying THIS header and stop scanning.
                    if spans[candIdx].contains(where: { $0.category == spec.category }) {
                        claimedByStacked.insert(candIdx)
                        matchedValue = true
                        break
                    }

                    // Once we have passed into a value row (cells already claimed by earlier column headers),
                    // encountering another stacked field header means we crossed into a new form row/section.
                    if seenClaimedValueRow && spans[candIdx].isEmpty {
                        let candHeaderNS = NSRange(candTrimmed.startIndex..<candTrimmed.endIndex, in: candTrimmed)
                        if Self.stackedFieldSpecs.contains(where: { $0.headerRegex.firstMatch(in: candTrimmed, range: candHeaderNS) != nil }) {
                            break
                        }
                    }

                    if !spans[candIdx].isEmpty {
                        seenClaimedValueRow = true
                    }

                    if spec.category == "ACCOUNT" {
                        let candLower = candTrimmed.lowercased()
                        if accountNavBarriers.contains(where: { candLower.contains($0) }) {
                            break
                        }
                        if accountBadValueCtx.contains(where: { candLower.contains($0) }) {
                            continue
                        }
                        if candTrimmed.contains("$") || candTrimmed.contains(".") || candTrimmed.contains(",") || candTrimmed.contains("%") {
                            continue
                        }
                    }

                    let candNS = NSRange(candLine.startIndex..<candLine.endIndex, in: candLine)
                    let beforeCount = spans[candIdx].count
                    for m in spec.valueRegex.matches(in: candLine, range: candNS) {
                        guard let r = Range(m.range, in: candLine) else { continue }
                        if spec.category == "CARD" {
                            let prefix = candLine[..<r.lowerBound]
                            let windowStart = prefix.index(prefix.endIndex, offsetBy: -min(prefix.count, 48))
                            let tail = String(prefix[windowStart...])
                            let tailNS = NSRange(tail.startIndex..<tail.endIndex, in: tail)
                            if PIIDetector.negatedCardLabelRegex.firstMatch(in: tail, range: tailNS) != nil {
                                continue
                            }
                        }
                        let val = String(candLine[r])
                        if let v = spec.validator, !v(val) { continue }
                        appendNonOverlappingSpan(category: spec.category, range: r, in: candLine, into: &spans[candIdx])
                    }
                    // Only stop if this header actually claimed a new span (so multi-column adjacent headers
                    // skip cells already claimed by an earlier column header and match their own column's value).
                    if spans[candIdx].count > beforeCount {
                        claimedByStacked.insert(candIdx)
                        matchedValue = true
                        break
                    }
                }
                if matchedValue { break }
            }
        }
    }

    /// Length- and UTF-16-offset-preserving OCR homoglyph normalizer.
    /// Apple Vision `.accurate` with `usesLanguageCorrection = false` routinely reads macOS monospaced
    /// slashed zeros (`0` in Menlo / SF Mono / JetBrains Mono) as `Ø`/`ø` and isolated Latin glyphs inside
    /// Base64/JWT/API tokens as Cyrillic homoglyphs (`Р`, `О`, `А`, `Е`, `С`, `Т`, `Х`).
    /// Because every replacement maps 1 BMP UTF-16 code unit -> 1 ASCII UTF-16 code unit, matched `NSRange`s
    /// map back to exact indices in the original string for `VNRecognizedText.boundingBox(for:)`.
    public static func normalizeOCRHomoglyphsPreservingUTF16(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text }

        let scalars = Array(text.unicodeScalars)
        @inline(__always)
        func isCyrillic(_ v: UInt32) -> Bool { v >= 0x0400 && v <= 0x04FF }
        @inline(__always)
        func isTokenASCII(_ v: UInt32) -> Bool {
            (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x2E || v == 0x5F || v == 0x3A || v == 0x2F || v == 0x3D
        }

        var changed = false
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)

        for i in 0..<scalars.count {
            let s = scalars[i]
            let v = s.value
            var rep: Unicode.Scalar? = nil

            if v == 0x00D8 || v == 0x00F8 { // Ø, ø (Menlo/SF Mono slashed zero `0`)
                let prevASCII = i > 0 && isTokenASCII(scalars[i - 1].value)
                let nextASCII = i + 1 < scalars.count && isTokenASCII(scalars[i + 1].value)
                if prevASCII || nextASCII {
                    rep = Unicode.Scalar(0x30) // '0'
                }
            } else if isCyrillic(v) {
                let prevIsCyr = i > 0 && isCyrillic(scalars[i - 1].value)
                let nextIsCyr = i + 1 < scalars.count && isCyrillic(scalars[i + 1].value)
                let prevASCII = i > 0 && isTokenASCII(scalars[i - 1].value)
                let nextASCII = i + 1 < scalars.count && isTokenASCII(scalars[i + 1].value)
                if !prevIsCyr && !nextIsCyr && (prevASCII || nextASCII) {
                    switch v {
                    case 0x0410: rep = "A"
                    case 0x0412: rep = "B"
                    case 0x0415: rep = "E"
                    case 0x041A: rep = "K"
                    case 0x041C: rep = "M"
                    case 0x041D: rep = "H"
                    case 0x041E: rep = "O"
                    case 0x0420: rep = "P"
                    case 0x0421: rep = "C"
                    case 0x0422: rep = "T"
                    case 0x0425: rep = "X"
                    case 0x0430: rep = "a"
                    case 0x0435: rep = "e"
                    case 0x043E: rep = "o"
                    case 0x0440: rep = "p"
                    case 0x0441: rep = "c"
                    case 0x0445: rep = "x"
                    default: break
                    }
                }
            }

            if let r = rep {
                out.append(r)
                changed = true
            } else {
                out.append(s)
            }
        }
        return changed ? String(out) : text
    }

    // MARK: - Canonical Token Keys & Semantic Span Merging

    private static func canonicalVaultKey(for raw: String, category: String) -> String {
        let dashFixed = raw
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch category {
        case "OPENAI_KEY", "ANTHROPIC_KEY":
            let parts = dashFixed.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3 {
                var p1 = parts[1].lowercased()
                if p1 == "proi" || p1 == "pro1" { p1 = "proj" }
                return "\(parts[0].lowercased())-\(p1)-\(parts[2])"
            } else if parts.count == 2 {
                return "\(parts[0].lowercased())-\(parts[1])"
            }
            return dashFixed
        case "EMAIL":
            return dashFixed.components(separatedBy: .whitespacesAndNewlines).joined().lowercased()
        default:
            return dashFixed
        }
    }

    /// Merges Stage 2 semantic spans (from Pure-Swift ONNX Runtime GLiNER CPU INT8) into Stage 1 deterministic spans.
    /// Stage 1 wins on overlaps so structured secrets keep exact labels (`[OPENAI_KEY_1]`, `[SSN_1]`, `[CARD_1]`),
    /// while unstructured natural-language PII (`[SECRET_1]`, `[ACCOUNT_1]`, `[DOB_DATE_1]`, opt-in `[PERSON_1]`) fills the gaps.
    public func mergeSemanticSpans(
        lines: [String],
        stage1PerLine: [[PIISpan]],
        semanticPerLine: [[SemanticRawSpan]]
    ) -> [[PIISpan]] {
        guard lines.count == stage1PerLine.count, lines.count == semanticPerLine.count else {
            return stage1PerLine
        }
        var merged = stage1PerLine
        for idx in 0..<lines.count {
            let rawSpans = semanticPerLine[idx]
            guard !rawSpans.isEmpty else { continue }
            let line = lines[idx]
            let scalars = line.unicodeScalars
            let scalarCount = scalars.count
            var lineAccepted = merged[idx]

            for s in rawSpans {
                guard s.startScalar >= 0, s.endScalar <= scalarCount, s.startScalar < s.endScalar else { continue }
                let lo = scalars.index(scalars.startIndex, offsetBy: s.startScalar)
                let hi = scalars.index(scalars.startIndex, offsetBy: s.endScalar)
                guard let strLo = lo.samePosition(in: line),
                      let strHi = hi.samePosition(in: line),
                      strLo < strHi else {
                    continue
                }
                let range = strLo..<strHi
                if lineAccepted.contains(where: { $0.range.overlaps(range) }) {
                    continue
                }
                let value = String(line[range])
                let token = vault.token(for: value, category: s.category)
                lineAccepted.append(PIISpan(category: s.category, tokenLabel: token, range: range))
            }
            merged[idx] = lineAccepted
        }
        propagateConfirmedPersistentIDs(lines: lines, spans: &merged)
        return merged
    }

    // =========================================================================
    // MARK: - Mathematical Checksum & Structural Validators
    // =========================================================================

    /// Normalizes common Apple Vision OCR-B misreads on ICAO 9303 MRZ lines (`‹`->`<`, `Ä`->`A`, spaces removed).
    public static func normalizeMRZLine(_ raw: String) -> String {
        let folded = raw
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .uppercased()
        var out = ""
        out.reserveCapacity(folded.count)
        for ch in folded {
            switch ch {
            case "A"..."Z", "0"..."9", "<":
                out.append(ch)
            case "‹", "«", "›", "»", "⟨", "〈":
                out.append("<")
            case " ", "\t", "\r", "\n":
                continue
            default:
                out.append(ch)
            }
        }
        return out
    }

    /// Official ICAO 9303 7-3-1 weighted Mod-10 check digit (`0-9` -> 0..9, `A-Z` -> 10..35, `<` -> 0).
    public static func icao9303CheckDigit(for field: String) -> Int? {
        let weights = [7, 3, 1]
        var sum = 0
        for (i, scalar) in field.unicodeScalars.enumerated() {
            let v = scalar.value
            let num: Int
            if v >= 48 && v <= 57 {
                num = Int(v - 48)
            } else if v >= 65 && v <= 90 {
                num = Int(v - 55)
            } else if v == 60 { // '<'
                num = 0
            } else {
                return nil
            }
            sum += num * weights[i % 3]
        }
        return sum % 10
    }

    private static func parseTD3OrTD2Line2(_ norm: String) -> (docNumber: String, dobYYMMDD: String)? {
        guard norm.count >= 28 && norm.count <= 48 else { return nil }
        let chars = Array(norm)
        // Must consist strictly of MRZ alphabet
        guard chars.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "<" }) else {
            return nil
        }

        let docField = String(chars[0..<9])
        guard let chk1Char = chars[9].wholeNumberValue,
              let expChk1 = icao9303CheckDigit(for: docField),
              chk1Char == expChk1 else {
            return nil
        }

        // Nationality: 3 uppercase letters or '<'
        let nat = chars[10..<13]
        guard nat.allSatisfy({ ($0 >= "A" && $0 <= "Z") || $0 == "<" }) else { return nil }

        // DOB: YYMMDD + check digit
        let dobField = String(chars[13..<19])
        guard dobField.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              isValidYYMMDD(dobField),
              let chk2Char = chars[19].wholeNumberValue,
              let expChk2 = icao9303CheckDigit(for: dobField),
              chk2Char == expChk2 else {
            return nil
        }

        // Sex: M, F, or <
        let sex = chars[20]
        guard sex == "M" || sex == "F" || sex == "<" else { return nil }

        // Expiry: YYMMDD + check digit
        let expField = String(chars[21..<27])
        guard expField.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              isValidYYMMDD(expField),
              let chk3Char = chars[27].wholeNumberValue,
              let expChk3 = icao9303CheckDigit(for: expField),
              chk3Char == expChk3 else {
            return nil
        }

        let cleanDoc = docField.replacingOccurrences(of: "<", with: "")
        return (cleanDoc, dobField)
    }

    private static func parseTD3OrTD2Line1(_ norm: String) -> (surname: String?, givenNames: [String])? {
        guard norm.count >= 24 && norm.count <= 48 else { return nil }
        let chars = Array(norm)
        guard chars.allSatisfy({ ($0 >= "A" && $0 <= "Z") || $0 == "<" }) else { return nil }
        guard (chars[0] == "P" || chars[0] == "V") && (chars[1] == "<" || (chars[1] >= "A" && chars[1] <= "Z")) else {
            return nil
        }
        // Country code chars[2..4] must be letters or '<'
        guard chars[2..<5].allSatisfy({ ($0 >= "A" && $0 <= "Z") || $0 == "<" }) else { return nil }
        let nameZone = String(chars[5...])
        // Must contain `<<` separating surname and given name, plus trailing filler chevrons `<<<`
        guard nameZone.contains("<<") && norm.contains("<<<") else { return nil }
        let parsed = splitMRZNameField(nameZone)
        guard parsed.surname != nil else { return nil }
        return parsed
    }

    private static func parseTD1Line1(_ norm: String) -> String? {
        guard norm.count >= 24 && norm.count <= 34 else { return nil }
        let chars = Array(norm)
        guard chars.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "<" }) else {
            return nil
        }
        // ICAO 9303 TD1 Line 1 MUST contain chevron fillers (`<<<` or `chars[1] == '<'` with >= 2 chevrons)
        guard chars.contains("<"),
              (norm.contains("<<<") || (chars[1] == "<" && norm.filter({ $0 == "<" }).count >= 2)) else {
            return nil
        }
        guard (chars[0] == "I" || chars[0] == "A" || chars[0] == "C") else { return nil }
        guard chars[2..<5].allSatisfy({ ($0 >= "A" && $0 <= "Z") || $0 == "<" }) else { return nil }
        let docField = String(chars[5..<14])
        guard let chkChar = chars[14].wholeNumberValue,
              let expChk = icao9303CheckDigit(for: docField),
              chkChar == expChk else {
            return nil
        }
        let cleanDoc = docField.replacingOccurrences(of: "<", with: "")
        guard cleanDoc.count >= 5 && cleanDoc.contains(where: { $0.isNumber }) else { return nil }
        return cleanDoc
    }

    private static func parseTD1Line2(_ norm: String) -> String? {
        guard norm.count >= 24 && norm.count <= 34 else { return nil }
        let chars = Array(norm)
        guard chars.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "<" }) else {
            return nil
        }
        let dobField = String(chars[0..<6])
        guard dobField.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              isValidYYMMDD(dobField),
              let chk1 = chars[6].wholeNumberValue,
              let exp1 = icao9303CheckDigit(for: dobField),
              chk1 == exp1 else {
            return nil
        }
        let sex = chars[7]
        guard sex == "M" || sex == "F" || sex == "<" else { return nil }
        let expField = String(chars[8..<14])
        guard expField.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              isValidYYMMDD(expField),
              let chk2 = chars[14].wholeNumberValue,
              let exp2 = icao9303CheckDigit(for: expField),
              chk2 == exp2 else {
            return nil
        }
        guard chars[15..<18].allSatisfy({ ($0 >= "A" && $0 <= "Z") || $0 == "<" }) else { return nil }
        return dobField
    }

    private static func splitMRZNameField(_ zone: String) -> (surname: String?, givenNames: [String]) {
        guard let sep = zone.range(of: "<<") else { return (nil, []) }
        let rawSurname = String(zone[..<sep.lowerBound]).replacingOccurrences(of: "<", with: " ").trimmingCharacters(in: .whitespaces)
        let rawGiven = String(zone[sep.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "<"))
        let givenParts = rawGiven.split(separator: "<").map(String.init).filter { $0.count >= 2 }
        return (rawSurname.count >= 2 ? rawSurname : nil, givenParts)
    }

    private static func isValidYYMMDD(_ s: String) -> Bool {
        let chars = Array(s)
        guard chars.count == 6,
              let mm = Int(String(chars[2...3])), mm >= 1 && mm <= 12,
              let dd = Int(String(chars[4...5])), dd >= 1 && dd <= 31 else {
            return false
        }
        return true
    }

    private static func trimmedRange(of line: String) -> Range<String.Index>? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return line.range(of: trimmed)
    }

    private static let otpKeywordRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:otp|2fa|mfa|verification\s+code|security\s+code|one[-\s]time(?:\s+(?:code|passcode|password|pin))?|auth(?:entication)?\s+code|login\s+code|confirm(?:ation)?\s+code|passcode)\b"#
    )

    private static func isNearOTPKeyword(in line: String, matchRange: Range<String.Index>, maxDistance: Int) -> Bool {
        let fullNS = NSRange(line.startIndex..<line.endIndex, in: line)
        let matchNS = NSRange(matchRange, in: line)
        for m in otpKeywordRegex.matches(in: line, range: fullNS) {
            let dist: Int
            let betweenRange: Range<String.Index>?
            if matchNS.location >= m.range.location + m.range.length {
                dist = matchNS.location - (m.range.location + m.range.length)
                betweenRange = Range(NSRange(location: m.range.location + m.range.length, length: dist), in: line)
            } else if m.range.location >= matchNS.location + matchNS.length {
                dist = m.range.location - (matchNS.location + matchNS.length)
                betweenRange = Range(NSRange(location: matchNS.location + matchNS.length, length: dist), in: line)
            } else {
                dist = 0
                betweenRange = nil
            }
            guard dist <= maxDistance else { continue }
            if let br = betweenRange {
                let between = line[br]
                if between.contains("|") || between.contains(";") || between.contains("\n") {
                    continue
                }
            }
            return true
        }
        return false
    }

    private static func isNearRoutingKeyword(in line: String, matchRange: Range<String.Index>) -> Bool {
        let fullNS = NSRange(line.startIndex..<line.endIndex, in: line)
        let matchNS = NSRange(matchRange, in: line)
        for m in routingKeywordRegex.matches(in: line, range: fullNS) {
            // 1. Preceding keyword (`Wire routing number: 021000021`, `ABA 021000021`) within 40 chars, same clause
            if m.range.location + m.range.length <= matchNS.location {
                let dist = matchNS.location - (m.range.location + m.range.length)
                guard dist <= 40 else { continue }
                if let br = Range(NSRange(location: m.range.location + m.range.length, length: dist), in: line) {
                    let between = line[br]
                    if between.contains("|") || between.contains("·") || between.contains("•") || between.contains(";") {
                        continue
                    }
                }
                return true
            }
            // 2. Trailing keyword ONLY if parenthesized/bracketed suffix like `021000021 (ABA routing)` (never `"263290291 · Routing number"`)
            if m.range.location >= matchNS.location + matchNS.length {
                let dist = m.range.location - (matchNS.location + matchNS.length)
                guard dist <= 16 else { continue }
                if let br = Range(NSRange(location: matchNS.location + matchNS.length, length: dist), in: line) {
                    let between = line[br]
                    if between.contains("(") && !between.contains("·") && !between.contains("|") {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func looksLikeCalendarYear(_ raw: String) -> Bool {
        guard raw.count == 4, let y = Int(raw) else { return false }
        return y >= 1980 && y <= 2039
    }

    private static func looksLikeCalendarYearInContext(_ raw: String, fullLine: String, range: Range<String.Index>) -> Bool {
        guard looksLikeCalendarYear(raw) else { return false }
        let prefixLower = String(fullLine[..<range.lowerBound]).lowercased()
        let yearPrepositions = ["in ", "since ", "until ", "by ", "year ", "© ", "(c) ", "copyright "]
        if yearPrepositions.contains(where: { prefixLower.hasSuffix($0) }) {
            return true
        }
        // Adjacent to date separator (`2026-04-01`, `04/12/2026`)
        if let prev = fullLine[..<range.lowerBound].last, prev == "-" || prev == "/" {
            return true
        }
        if range.upperBound < fullLine.endIndex {
            let next = fullLine[range.upperBound]
            if next == "-" || next == "/" { return true }
        }
        return false
    }

    private static func looksLikeYearOrDate(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if looksLikeCalendarYear(trimmed) { return true }
        if trimmed.contains("/") { return true }
        // ISO date `YYYY-MM-DD`
        if trimmed.count == 10, trimmed.hasPrefix("19") || trimmed.hasPrefix("20"),
           trimmed.filter({ $0 == "-" }).count == 2 {
            return true
        }
        return false
    }

    private static func isInvalidPasswordCandidate(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        // Existing token placeholders (`[SECRET_1]`, `[OPENAI_KEY_1]`)
        if raw.hasPrefix("[") && raw.hasSuffix("]") { return true }
        // Parenthesized UI hints (`(required)`, `(optional)`)
        if raw.hasPrefix("(") && raw.hasSuffix(")") { return true }
        // File paths, CLI flags, URLs
        if raw.hasPrefix("/") || raw.hasPrefix("~/") || raw.hasPrefix("./") || raw.hasPrefix("--") || lower.contains("://") {
            return true
        }
        let cleaned = lower.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.,:;"))
        return placeholderLiterals.contains(cleaned)
    }

    /// Extracts OCR-normalized digits and validates major payment card BIN/IIN issuer prefixes and exact length.
    private static func normalizedCardDigitsIfValidBIN(_ raw: String) -> [Int]? {
        var digits: [Int] = []
        digits.reserveCapacity(19)
        for ch in raw {
            switch ch {
            case "0"..."9":
                if let d = ch.wholeNumberValue { digits.append(d) }
            case "O", "o":
                digits.append(0)
            case "I", "l":
                digits.append(1)
            case "-", " ":
                continue
            default:
                return nil
            }
        }
        let len = digits.count
        guard len >= 13 && len <= 19 else { return nil }
        if digits.allSatisfy({ $0 == 0 }) { return nil }

        // BIN/IIN issuer prefix check (Visa 4, MC 51-55/2221-2720, Amex 34/37, Discover 6011/644-649/65,
        // UnionPay 62, JCB 3528-3589, Diners 300-305/36/38) — prevents random 16-digit IDs passing!
        let d1 = digits[0]
        let d2 = digits[0] * 10 + digits[1]
        let d3 = d2 * 10 + digits[2]
        let d4 = d3 * 10 + digits[3]

        let validBIN: Bool =
            (d1 == 4 && (len == 13 || len == 16 || len == 19)) // Visa
            || ((d2 >= 51 && d2 <= 55) && len == 16) // Mastercard 5-series
            || ((d4 >= 2221 && d4 <= 2720) && len == 16) // Mastercard 2-series
            || ((d2 == 34 || d2 == 37) && len == 15) // Amex
            || ((d4 == 6011 || d2 == 65 || (d3 >= 644 && d3 <= 649)) && (len == 16 || len == 19)) // Discover
            || (d2 == 62 && len >= 16 && len <= 19) // UnionPay
            || ((d4 >= 3528 && d4 <= 3589) && (len == 16 || len == 19)) // JCB
            || (((d3 >= 300 && d3 <= 305) || d2 == 36 || d2 == 38) && (len == 14 || len == 16)) // Diners
        return validBIN ? digits : nil
    }

    public static func passesCardBIN(_ raw: String) -> Bool {
        normalizedCardDigitsIfValidBIN(raw) != nil
    }

    /// Validates BOTH major payment card BIN/IIN issuer prefixes AND OCR-resilient Luhn mod-10 checksum.
    public static func passesCardBINAndLuhn(_ raw: String) -> Bool {
        guard let digits = normalizedCardDigitsIfValidBIN(raw) else { return false }

        var sum = 0
        for (i, d) in digits.reversed().enumerated() {
            if i % 2 == 1 {
                let dbl = d * 2
                sum += dbl > 9 ? dbl - 9 : dbl
            } else {
                sum += d
            }
        }
        return sum % 10 == 0
    }

    public static func passesIBANChecksum(_ raw: String) -> Bool {
        let compact = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard compact.count >= 15 && compact.count <= 34 else { return false }
        let rearranged = String(compact.dropFirst(4)) + String(compact.prefix(4))

        var remainder = 0
        for scalar in rearranged.unicodeScalars {
            let v = scalar.value
            if v >= 48 && v <= 57 {
                remainder = (remainder * 10 + Int(v - 48)) % 97
            } else if v >= 65 && v <= 90 {
                let num = Int(v - 55)
                remainder = (remainder * 100 + num) % 97
            } else {
                return false
            }
        }
        return remainder == 1
    }

    public static func passesABARoutingChecksum(_ raw: String) -> Bool {
        let digits = raw.compactMap { $0.wholeNumberValue }
        guard digits.count == 9 else { return false }
        let sum = 3 * (digits[0] + digits[3] + digits[6])
                + 7 * (digits[1] + digits[4] + digits[7])
                + 1 * (digits[2] + digits[5] + digits[8])
        return sum > 0 && sum % 10 == 0
    }

    public static func shannonEntropy(_ string: String) -> Double {
        guard !string.isEmpty else { return 0 }
        var counts: [Character: Int] = [:]
        for ch in string { counts[ch, default: 0] += 1 }
        let len = Double(string.count)
        var entropy = 0.0
        for (_, c) in counts {
            let p = Double(c) / len
            entropy -= p * log2(p)
        }
        return entropy
    }
}
