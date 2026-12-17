import Foundation

public struct AuditEvent: Identifiable, Sendable {
    public enum Kind: String, Sendable {
        case piiRedacted = "PII_REDACTED"
        case windowShielded = "WINDOW_SHIELDED"
        case actionBlocked = "ACTION_BLOCKED"
        case actionAllowedOnce = "ACTION_ALLOWED"
        case system = "SYSTEM"
    }

    public let id = UUID()
    public let timestamp: Date
    public let kind: Kind
    public let summary: String

    public init(kind: Kind, summary: String, timestamp: Date = Date()) {
        self.kind = kind
        self.summary = summary
        self.timestamp = timestamp
    }
}

/// Thread-safe in-memory audit ring buffer. Never stores raw secret plaintext.
/// Deduplicates repetitive per-frame redaction updates so high-value security events are never evicted.
public final class AuditLogger: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AuditEvent] = []
    private let capacity: Int

    private var _blockedActionCount: Int = 0
    private var _totalRedactionFrames: Int = 0
    private var lastRedactionSignature: String = ""
    private var lastRedactionLogUptime: TimeInterval = 0

    public var blockedActionCount: Int {
        lock.withLock { _blockedActionCount }
    }

    public var onChange: (() -> Void)?

    public init(capacity: Int = 200) {
        self.capacity = capacity
    }

    public func record(kind: AuditEvent.Kind, summary: String) {
        let cb: (() -> Void)? = lock.withLock {
            if kind == .actionBlocked { _blockedActionCount += 1 }
            if kind == .piiRedacted { _totalRedactionFrames += 1 }
            events.insert(AuditEvent(kind: kind, summary: summary), at: 0)
            if events.count > capacity {
                events.removeLast(events.count - capacity)
            }
            return onChange
        }
        cb?()
    }

    /// Logs a PII redaction event only when the active token signature changes or after a cooldown interval,
    /// preventing steady-state OCR frames from flooding the ring buffer and evicting `ACTION_BLOCKED` events.
    public func recordRedactionThrottled(signature: String, summary: String, minIntervalSeconds: TimeInterval = 10.0) {
        let now = ProcessInfo.processInfo.systemUptime
        let cb: (() -> Void)? = lock.withLock {
            _totalRedactionFrames += 1
            guard signature != lastRedactionSignature || (now - lastRedactionLogUptime) >= minIntervalSeconds else {
                return nil
            }
            lastRedactionSignature = signature
            lastRedactionLogUptime = now
            events.insert(AuditEvent(kind: .piiRedacted, summary: summary), at: 0)
            if events.count > capacity {
                events.removeLast(events.count - capacity)
            }
            return onChange
        }
        cb?()
    }

    public func snapshot() -> (events: [AuditEvent], blockedCount: Int, redactionFrames: Int) {
        lock.withLock {
            (events, _blockedActionCount, _totalRedactionFrames)
        }
    }
}
