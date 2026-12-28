import AppKit
import OSLog

@MainActor
final class ScreenRecordingSetup: NSObject {
    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")!
    private let bundleURL: URL?
    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 368, height: 236),
        styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false
    )
    private let guidance = NSTextField(wrappingLabelWithString: "")
    private let logger = Logger(subsystem: "io.github.zzaym.parachute", category: "ScreenRecordingSetup")
    private var restartRequested = false

    override init() {
        let bundle = Bundle.main
        bundleURL = bundle.bundleURL.pathExtension == "app" && bundle.executableURL != nil ? bundle.bundleURL : nil
        super.init()

        panel.title = "Parachute · Screen Recording Setup"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let title = NSTextField(labelWithString: "Screen Recording")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "Allow Parachute to mask sensitive text.")
        subtitle.textColor = .secondaryLabelColor
        guidance.font = .systemFont(ofSize: 12)
        setGuidance()

        let settings = NSButton(title: "Open System Settings", target: self, action: #selector(openSettings))
        settings.keyEquivalent = "\r"
        settings.bezelStyle = .rounded
        let restart = NSButton(title: "Reopen", target: self, action: #selector(reopen))
        restart.bezelStyle = .rounded
        restart.toolTip = "After turning on Screen Recording, reopen Parachute to apply it."
        let buttons = NSStackView(views: bundleURL == nil ? [settings] : [settings, restart])
        buttons.spacing = 8

        var rows: [NSView] = [title, subtitle]
        let appRow = bundleURL.map { url in
            let iconFile = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String
            let icon = iconFile.flatMap { bundle.url(forResource: $0, withExtension: nil) }.flatMap(NSImage.init(contentsOf:))
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? url.deletingPathExtension().lastPathComponent
            return DraggableApplicationRow(bundleURL: url, name: name, icon: icon ?? NSWorkspace.shared.icon(forFile: url.path))
        }
        if let appRow { rows.append(appRow) }
        rows.append(contentsOf: [guidance, buttons])
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(4, after: title)
        stack.setCustomSpacing(15, after: subtitle)
        stack.setCustomSpacing(14, after: guidance)
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = panel.contentView else { preconditionFailure("Screen Recording panel requires a content view") }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 32),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16),
            guidance.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        if let appRow {
            appRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    func show() {
        if !panel.isVisible, let frame = (panel.screen ?? NSScreen.main)?.visibleFrame {
            // Leave the center of the screen available for System Settings. The user can also move the panel.
            panel.setFrameOrigin(NSPoint(x: max(frame.minX, frame.maxX - panel.frame.width - 16), y: frame.minY + 16))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func setGuidance(error: String? = nil) {
        guidance.stringValue = error ?? (bundleURL == nil
            ? "Open a packaged Parachute.app to set up Screen Recording."
            : "Already listed? Turn it on. Or add the app with +.")
        guidance.textColor = error == nil ? .secondaryLabelColor : .systemRed
    }

    @objc private func openSettings() {
        setGuidance()
        if !NSWorkspace.shared.open(Self.settingsURL) {
            setGuidance(error: "Open System Settings → Privacy & Security → Screen & System Audio Recording.")
        }
    }

    @objc private func reopen() {
        guard let bundleURL, !restartRequested else { return }
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for AppKit's normal shutdown. Launch Services reuses the app if macOS also reopened it.
        relauncher.arguments = ["-c", """
            attempt=0
            while [ "$attempt" -lt 150 ]; do
                if ! /bin/kill -0 "$1" 2>/dev/null; then
                    /usr/bin/open -a "$2" || {
                        /usr/bin/logger -t Parachute 'Screen Recording setup: Launch Services could not reopen Parachute'
                        exit 1
                    }
                    exit 0
                fi
                attempt=$((attempt + 1))
                /bin/sleep 0.1
            done
            /usr/bin/logger -t Parachute 'Screen Recording setup: timed out waiting for Parachute to quit'
            exit 1
            """, "parachute-reopen", String(ProcessInfo.processInfo.processIdentifier), bundleURL.path]
        do {
            try relauncher.run()
            restartRequested = true
            NSApp.terminate(nil)
        } catch {
            let failure = error as NSError
            logger.error("Reopen after Screen Recording setup failed: \(failure.domain, privacy: .public) \(failure.code)\n\(Thread.callStackSymbols.joined(separator: "\n"), privacy: .public)")
            setGuidance(error: "Couldn’t reopen Parachute. Quit it from the menu bar, then open the app again.")
        }
    }
}

@MainActor
private final class DraggableApplicationRow: NSView, NSDraggingSource {
    private let bundleURL: URL
    private let icon: NSImage

    init(bundleURL: URL, name appName: String, icon: NSImage) {
        self.bundleURL = bundleURL
        self.icon = icon
        super.init(frame: .zero)

        let surface = NSBox()
        surface.boxType = .custom
        surface.titlePosition = .noTitle
        surface.cornerRadius = 10
        surface.borderWidth = 1
        surface.borderColor = .separatorColor
        surface.fillColor = .controlBackgroundColor
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)

        let image = NSImageView(image: icon)
        image.widthAnchor.constraint(equalToConstant: 32).isActive = true
        image.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let name = NSTextField(labelWithString: appName)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        let hint = NSTextField(labelWithString: "Drag into the recording list")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let labels = NSStackView(views: [name, hint])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        let row = NSStackView(views: [image, labels])
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        let handle = NSImageView()
        handle.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        handle.contentTintColor = .tertiaryLabelColor
        handle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(handle)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: handle.leadingAnchor, constant: -10),
            handle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            handle.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 58)
        ])
        toolTip = "Drag this app into the Screen & System Audio Recording list."
    }

    required init?(coder: NSCoder) { fatalError("DraggableApplicationRow requires an app URL") }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
        item.setDraggingFrame(NSRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
