import Foundation

/// Independent off-main-thread heartbeat watchdog using sleep-paused monotonic uptime
/// (`ProcessInfo.processInfo.systemUptime`) so system sleep/wake or NTP clock jumps never trigger false kills.
/// Each started monitor thread carries a unique generation token so rapid stop/start never leaks duplicate threads.
public final class FreezeWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: Bool = false
    private var lastHeartbeatUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var activeGeneration: UInt64 = 0
    private let timeoutSeconds: Double

    public init(timeoutSeconds: Double = 2.0) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func startMonitoring() {
        let gen: UInt64 = lock.withLock {
            activeGeneration &+= 1
            lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
            return activeGeneration
        }
        let thread = Thread { [weak self] in
            self?.loop(generation: gen)
        }
        thread.name = "piishield.freeze.watchdog.\(gen)"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func stopMonitoring() {
        lock.withLock {
            armed = false
            activeGeneration &+= 1
        }
    }

    public func arm() {
        lock.withLock {
            lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
            armed = true
        }
    }

    public func disarm() {
        lock.withLock {
            armed = false
        }
    }

    /// Must be called periodically (~200ms) from RunLoop.main in `.common` mode
    /// (covering `.default`, `.eventTracking` menu opens, and `.modalPanel`).
    public func beat() {
        lock.withLock {
            lastHeartbeatUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    private func loop(generation: UInt64) {
        while true {
            Thread.sleep(forTimeInterval: 0.25)
            let state: (alive: Bool, isArmed: Bool, lastBeat: TimeInterval) = lock.withLock {
                (activeGeneration == generation, armed, lastHeartbeatUptime)
            }
            if !state.alive { return }
            if state.isArmed {
                let stalled = ProcessInfo.processInfo.systemUptime - state.lastBeat
                if stalled > timeoutSeconds {
                    let msg = "[PIIShield Watchdog] Main thread stalled for \(String(format: "%.2f", stalled))s while full-screen shield active — forcing immediate exit to restore native display.\n"
                    fputs(msg, stderr)
                    fflush(stderr)
                    _exit(99)
                }
            }
        }
    }
}
