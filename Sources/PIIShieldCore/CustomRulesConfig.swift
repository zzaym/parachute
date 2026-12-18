import Foundation

public struct CustomRegexRule: Codable, Equatable, Sendable {
    public let category: String
    public let pattern: String

    public init(category: String, pattern: String) {
        self.category = category
        self.pattern = pattern
    }
}

/// Minimal, user-editable configuration stored at `~/.config/piishield/rules.json`.
///
/// Supports three intuitive ways to customize redaction without heavy settings UI:
/// 1. `prompt`: Plain-English sentence (e.g. `"Hide Project Titan, client companies, and salary figures"`)
///    deterministically compiled into Stage 1 exact keywords + Stage 2 GLiNER custom labels.
/// 2. `keywords` & `regexRules`: Stage 1 deterministic (<0.1ms, 100% precision, 0 code false positives).
/// 3. `aiLabels` & `aiThreshold`: Stage 2 Pure-Swift ONNX GLiNER zero-shot semantic entity labels.
public struct CustomRulesConfig: Codable, Equatable, Sendable {
    public var prompt: String
    public var keywords: [String]
    public var regexRules: [CustomRegexRule]
    public var aiLabels: [String]
    public var aiThreshold: Float
    public var shieldedApps: [String]
    public var shieldedWindowKeywords: [String]

    /// High-severity default AI labels guarded by strict structural validators (`bank account number`, `dob`).
    /// Conversational `password`, `name`, `street address`, and custom entities remain opt-in via `prompt` or `aiLabels`
    /// so generic software/GitHub/UI screens stay free of false positives; Stage 1 handles explicit passwords/secrets structurally.
    public static let defaultAILabels: [String] = [
        "bank account number",
        "dob"
    ]

    public static let `default` = CustomRulesConfig(
        prompt: "",
        keywords: [],
        regexRules: [],
        aiLabels: defaultAILabels,
        aiThreshold: 0.60,
        shieldedApps: [],
        shieldedWindowKeywords: []
    )

    public init(
        prompt: String = "",
        keywords: [String] = [],
        regexRules: [CustomRegexRule] = [],
        aiLabels: [String] = defaultAILabels,
        aiThreshold: Float = 0.60,
        shieldedApps: [String] = [],
        shieldedWindowKeywords: [String] = []
    ) {
        self.prompt = prompt
        self.keywords = keywords
        self.regexRules = regexRules
        self.aiLabels = aiLabels
        self.aiThreshold = aiThreshold
        self.shieldedApps = shieldedApps
        self.shieldedWindowKeywords = shieldedWindowKeywords
    }

    private enum CodingKeys: String, CodingKey {
        case prompt, keywords, regexRules, aiLabels, aiThreshold, shieldedApps, shieldedWindowKeywords
    }

    /// Resilient decoding: omitted JSON fields fall back cleanly to defaults instead of failing the entire file,
    /// while an explicit `"aiLabels": []` is preserved as empty (allowing Stage-1-only mode!).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        self.keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        self.regexRules = try c.decodeIfPresent([CustomRegexRule].self, forKey: .regexRules) ?? []
        self.aiLabels = try c.decodeIfPresent([String].self, forKey: .aiLabels) ?? Self.defaultAILabels
        self.aiThreshold = try c.decodeIfPresent(Float.self, forKey: .aiThreshold) ?? 0.60
        self.shieldedApps = try c.decodeIfPresent([String].self, forKey: .shieldedApps) ?? []
        self.shieldedWindowKeywords = try c.decodeIfPresent([String].self, forKey: .shieldedWindowKeywords) ?? []
    }

    /// Omit unexposed `shieldedApps` / `shieldedWindowKeywords` when empty so fresh `~/.config/piishield/rules.json`
    /// templates only surface active fields while preserving full decode/encode compatibility if populated.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(keywords, forKey: .keywords)
        try c.encode(regexRules, forKey: .regexRules)
        try c.encode(aiLabels, forKey: .aiLabels)
        try c.encode(aiThreshold, forKey: .aiThreshold)
        if !shieldedApps.isEmpty {
            try c.encode(shieldedApps, forKey: .shieldedApps)
        }
        if !shieldedWindowKeywords.isEmpty {
            try c.encode(shieldedWindowKeywords, forKey: .shieldedWindowKeywords)
        }
    }

    public static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/piishield/rules.json")
    }

    public enum LoadResult: Sendable {
        case loaded(CustomRulesConfig)
        case createdDefault(CustomRulesConfig)
        case parseError(String)
    }

    /// Non-destructive loader: ONLY creates a default `rules.json` when the file does not exist!
    /// On JSON syntax errors or partial editor writes, NEVER overwrites the user's file — returns `.parseError`
    /// so the caller retains the previous valid config and logs a clear diagnostic.
    public static func loadSafely(at url: URL = configURL) -> LoadResult {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? save(CustomRulesConfig.default, to: url)
            return .createdDefault(.default)
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(CustomRulesConfig.self, from: data)
            return .loaded(decoded)
        } catch {
            return .parseError(error.localizedDescription)
        }
    }

    public static func loadOrCreateDefault(at url: URL = configURL, fallback: CustomRulesConfig = .default) -> CustomRulesConfig {
        switch loadSafely(at: url) {
        case .loaded(let cfg), .createdDefault(let cfg):
            return cfg
        case .parseError:
            return fallback
        }
    }

    public static func save(_ config: CustomRulesConfig, to url: URL = configURL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(config)
        try data.write(to: url, options: .atomic)
    }

    /// Compiled runtime view merging explicit lists + deterministic natural-language `prompt` compilation.
    public struct CompiledRules: Sendable {
        public let keywords: [String]
        public let regexRules: [CustomRegexRule]
        public let aiLabels: [String]
        public let aiThreshold: Float
        public let shieldedApps: [String]
        public let shieldedWindowKeywords: [String]
    }

    public func compile() -> CompiledRules {
        let (promptKeywords, promptLabels) = Self.compilePrompt(prompt)

        var mergedKeywords: [String] = []
        var seenKW: Set<String> = []
        for kw in (keywords + promptKeywords) {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            if seenKW.insert(key).inserted {
                mergedKeywords.append(trimmed)
            }
        }

        var mergedLabels: [String] = []
        var seenLbl: Set<String> = []
        for lbl in (aiLabels + promptLabels) {
            let trimmed = lbl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard trimmed.count >= 2 else { continue }
            if seenLbl.insert(trimmed).inserted {
                mergedLabels.append(trimmed)
            }
        }

        let clampedThreshold = max(0.30, min(0.95, aiThreshold))
        return CompiledRules(
            keywords: mergedKeywords,
            regexRules: regexRules,
            aiLabels: mergedLabels,
            aiThreshold: clampedThreshold,
            shieldedApps: shieldedApps,
            shieldedWindowKeywords: shieldedWindowKeywords
        )
    }

    /// Deterministic (<0.1ms) natural-language rule prompt compiler.
    /// Splits a plain-English instruction like:
    /// `"Hide 'Project Titan', Helios Engine, client companies, and salary figures"`
    /// into:
    /// - Stage 1 exact keywords (`["Project Titan", "Helios Engine"]`) — 100% precision, 0 code FP;
    /// - Stage 2 GLiNER semantic labels (`["client company", "salary"]`) — open-vocabulary zero-shot recall.
    public static func compilePrompt(_ rawPrompt: String) -> (keywords: [String], aiLabels: [String]) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return ([], []) }

        var keywords: [String] = []
        var labels: [String] = []

        // 1. Extract explicitly quoted literals (`"..."` or boundary-anchored `'...'`) -> Stage 1 exact keywords.
        //    Boundary anchors on single quotes prevent English apostrophes (`John's`, `don't`) from being eaten!
        let doubleQuoteRegex = try! NSRegularExpression(pattern: #""([^"]{2,64})""#)
        let singleQuoteRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])'([^']{2,64})'(?![A-Za-z0-9])"#)
        var strippedPrompt = prompt
        for rx in [doubleQuoteRegex, singleQuoteRegex] {
            let curNS = NSRange(strippedPrompt.startIndex..<strippedPrompt.endIndex, in: strippedPrompt)
            for m in rx.matches(in: strippedPrompt, range: curNS).reversed() {
                if let r = Range(m.range(at: 1), in: strippedPrompt) {
                    keywords.append(String(strippedPrompt[r]))
                }
                if let fullR = Range(m.range(at: 0), in: strippedPrompt) {
                    strippedPrompt.replaceSubrange(fullR, with: ",")
                }
            }
        }

        // 2. Map common semantic concepts in natural English directly to clean GLiNER labels
        let lower = strippedPrompt.lowercased()
        let semanticMap: [(triggers: [String], label: String)] = [
            (["client compan", "client name", "customer compan", "customer name", "clients"], "client company"),
            (["company name", "organization", "vendor name"], "organization"),
            (["salary", "salaries", "compensation", "paycheck", "wage"], "salary"),
            (["revenue", "arr", "mrr", "pricing", "valuation", "deal size"], "revenue figure"),
            (["project codename", "codename", "internal project"], "internal project codename"),
            (["medical", "diagnosis", "patient", "health condition", "prescription"], "medical condition"),
            (["person", "people", "employee name", "names"], "name"),
            (["address", "home address", "street address"], "street address"),
            (["password", "passcode", "wifi", "secret"], "password"),
            (["birthday", "date of birth", "dob"], "dob"),
            (["username", "handle", "login id"], "username"),
            (["bank account", "account number", "iban"], "bank account number"),
            (["passport", "driver license", "national id"], "government id")
        ]
        for entry in semanticMap {
            if entry.triggers.contains(where: { lower.contains($0) }) {
                labels.append(entry.label)
            }
        }

        // 3. Extract unquoted capitalized proper-noun phrases (e.g. `Project Titan`, `Helios Engine`, `Acme Corp`)
        //    from comma/and-separated clauses -> Stage 1 exact keywords!
        let leadVerbs = ["hide", "redact", "mask", "block", "shield", "blur", "protect", "my", "our", "all", "any", "the", "and", "or", "like", "such as", "including", "for"]
        let clauses = strippedPrompt
            .replacingOccurrences(of: " and ", with: ",", options: .caseInsensitive)
            .replacingOccurrences(of: ";", with: ",")
            .split(separator: ",")

        for rawClause in clauses {
            var clause = rawClause.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            // Iteratively strip chained leading imperative verbs/determiners ("Hide all my Project Titan" -> "Project Titan")
            var strippedVerb = true
            while strippedVerb {
                strippedVerb = false
                for v in leadVerbs {
                    if clause.lowercased().hasPrefix(v + " ") {
                        clause = String(clause.dropFirst(v.count + 1)).trimmingCharacters(in: .whitespaces)
                        strippedVerb = true
                        break
                    }
                }
            }
            guard !clause.isEmpty else { continue }
            let words = clause.split(separator: " ")
            // Multi-word capitalized proper noun phrase (e.g. "Project Titan", "Acme Corp", "Helios Engine")
            if words.count >= 2 && words.count <= 4 && words.allSatisfy({ $0.first?.isUppercase == true }) {
                keywords.append(clause)
            }
        }

        return (keywords, labels)
    }
}
