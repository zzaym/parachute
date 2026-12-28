import Darwin
import Foundation
import OSLog

public struct CustomRegexRule: Codable, Equatable, Sendable {
    public let category: String
    public let pattern: String

    public init(category: String, pattern: String) {
        self.category = category
        self.pattern = pattern
    }

    func compilePattern() throws -> NSRegularExpression {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CocoaError(.formatting) }
        return try NSRegularExpression(pattern: trimmed)
    }
}

/// Minimal, user-editable configuration stored at `~/.config/parachute/rules.json`.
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

    /// Omit unexposed `shieldedApps` / `shieldedWindowKeywords` when empty so fresh rules files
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
            .appendingPathComponent(".config/parachute/rules.json")
    }

    private static var legacyConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/piishield/rules.json")
    }

    private static let logger = Logger(subsystem: "io.github.zzaym.parachute", category: "CustomRules")

    public enum LoadResult: Sendable {
        case loaded(CustomRulesConfig)
        case createdDefault(CustomRulesConfig)
        case parseError(String)
        case fileError(String)
    }

    package struct RegexValidationError: LocalizedError {
        let index: Int
        let underlyingError: Error

        package var errorDescription: String? { "Enter a valid, nonempty regular expression at regexRules[\(index)].pattern." }
    }

    /// Leaves existing files alone, including invalid JSON. Callers can keep the last valid rules on failure.
    public static func loadSafely(at url: URL = configURL) -> LoadResult {
        loadSafely(at: url, legacyURL: url == configURL ? legacyConfigURL : nil)
    }

    package static func loadSafely(at url: URL, legacyURL: URL?) -> LoadResult {
        do {
            let document = try prepareDocument(at: url, legacyURL: legacyURL)
            let decoded = try decode(document.data)
            return document.createdDefault ? .createdDefault(decoded) : .loaded(decoded)
        } catch let error as DecodingError {
            let message = validationMessage(for: error)
            logFailure("Decode rules.json", error: error)
            return .parseError(message)
        } catch let error as RegexValidationError {
            logFailure("Validate regexRules[\(error.index)].pattern", error: error.underlyingError)
            return .parseError(error.localizedDescription)
        } catch {
            logFailure("Prepare rules.json", error: error)
            let failure = error as NSError
            return .fileError("Couldn’t read or create rules.json (\(failure.domain) \(failure.code)).")
        }
    }

    public static func loadOrCreateDefault(at url: URL = configURL, fallback: CustomRulesConfig = .default) -> CustomRulesConfig {
        switch loadSafely(at: url) {
        case .loaded(let cfg), .createdDefault(let cfg):
            return cfg
        case .parseError, .fileError:
            return fallback
        }
    }

    public static func save(_ config: CustomRulesConfig, to url: URL = configURL) throws {
        try config.validatePatterns()
        try writePrivateAtomically(encoded(config), to: url)
    }

    package static func readDocument() throws -> Data {
        try prepareDocument(at: configURL, legacyURL: legacyConfigURL).data
    }

    package static func decode(_ data: Data) throws -> CustomRulesConfig {
        let config = try JSONDecoder().decode(Self.self, from: data)
        try config.validatePatterns()
        return config
    }

    private func validatePatterns() throws {
        for (index, rule) in regexRules.enumerated() {
            do { _ = try rule.compilePattern() }
            catch { throw RegexValidationError(index: index, underlyingError: error) }
        }
    }

    package static func saveDocument(_ data: Data, replacing original: Data, at url: URL = configURL) throws {
        _ = try decode(data)
        guard try Data(contentsOf: url) == original else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "rules.json changed on disk. Copy your edits, then reload the file and reapply them."
            ])
        }
        try writePrivateAtomically(data, to: url)
    }

    package static func validationMessage(for error: DecodingError) -> String {
        let context: DecodingError.Context
        switch error {
        case .dataCorrupted(let details):
            if details.codingPath.isEmpty { return "Invalid JSON. Check commas, quotation marks, and brackets." }
            context = details
        case .typeMismatch(_, let details), .valueNotFound(_, let details), .keyNotFound(_, let details):
            context = details
        @unknown default:
            return "rules.json does not match the rules format."
        }
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? "rules.json must contain a JSON object." : "Check the value or required fields at \(path)."
    }

    package static func logFailure(_ operation: String, error: Error) {
        let failure = error as NSError
        logger.error("\(operation, privacy: .public): \(failure.domain, privacy: .public) \(failure.code)\n\(Thread.callStackSymbols.joined(separator: "\n"), privacy: .public)")
    }

    private static func encoded(_ config: CustomRulesConfig) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(config)
    }

    private static func prepareDocument(at url: URL, legacyURL: URL?) throws -> (data: Data, createdDefault: Bool) {
        let directory = url.deletingLastPathComponent()
        if let existing = try readIfPresent(url) {
            do {
                try ensurePrivatePermissions(at: directory.path, mode: 0o700, expectDirectory: true)
                try ensurePrivatePermissions(at: url.path, mode: 0o600, expectDirectory: false)
            } catch {
                logFailure("Tighten rules.json permissions", error: error)
            }
            return (existing, false)
        }
        let legacy = try legacyURL.flatMap(readIfPresent)
        let data = try legacy ?? encoded(.default)
        let fm = FileManager.default
        try ensurePrivateDirectory(directory)
        let temporary = try writePrivateTemporaryFile(data, in: directory)
        defer { removeTemporaryIfPresent(temporary, using: fm) }
        do {
            // Publish a complete 0600 file without replacing a file another process just created.
            try fm.linkItem(at: temporary, to: url)
            return (data, legacy == nil)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            return (try Data(contentsOf: url), false)
        }
    }

    private static func ensurePrivateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try ensurePrivatePermissions(at: directory.path, mode: 0o700, expectDirectory: true)
    }

    private static func ensurePrivatePermissions(at path: String, mode: mode_t, expectDirectory: Bool) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let expectedType: mode_t = expectDirectory ? S_IFDIR : S_IFREG
        // Leave symlinks and entries owned by other users untouched.
        guard (info.st_mode & S_IFMT) == expectedType, info.st_uid == getuid() else { return }
        if (info.st_mode & 0o777) != mode {
            guard chmod(path, mode) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            }
        }
    }

    private static func writePrivateTemporaryFile(_ data: Data, in directory: URL) throws -> URL {
        let temporary = directory.appendingPathComponent(".rules-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer { if !closed { close(fd) } }
        do {
            guard fchmod(fd, 0o600) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
            }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let count = write(fd, base.advanced(by: written), raw.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += count
                }
            }
            guard fsync(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closed = true
            guard close(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return temporary
        } catch {
            if !closed { close(fd); closed = true }
            removeTemporaryIfPresent(temporary, using: FileManager.default)
            throw error
        }
    }

    private static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try ensurePrivateDirectory(directory)
        let temporary = try writePrivateTemporaryFile(data, in: directory)
        defer { removeTemporaryIfPresent(temporary, using: FileManager.default) }
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func removeTemporaryIfPresent(_ url: URL, using fm: FileManager) {
        guard fm.fileExists(atPath: url.path) else { return }
        do { try fm.removeItem(at: url) }
        catch { logFailure("Remove temporary rules file", error: error) }
    }

    private static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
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
