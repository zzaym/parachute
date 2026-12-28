import AppKit
import ParachuteCore

@MainActor
final class CustomRulesEditor: NSObject {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 660, height: 460),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
    )
    private let editor = NSTextView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var original: Data?
    private let didSave: () -> Void

    init(didSave: @escaping () -> Void) {
        self.didSave = didSave
        super.init()

        window.title = "Parachute · Custom Rules"
        window.minSize = NSSize(width: 520, height: 340)
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.center()

        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel("Custom rules JSON")

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = editor
        let location = NSTextField(labelWithString: "~/.config/parachute/rules.json")
        location.textColor = .secondaryLabelColor
        let save = NSButton(title: "Save Rules", target: self, action: #selector(saveRules))
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = [.command]
        let reload = NSButton(title: "Reload from Disk", target: self, action: #selector(reloadRules))
        let buttons = NSStackView(views: [reload, save])

        let stack = NSStackView(views: [location, scroll, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { preconditionFailure("Rules editor requires a content view") }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    func show() {
        if !window.isVisible, !hasUnsavedEdits { loadRules() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
    }

    func hide() {
        if window.isVisible { window.orderOut(nil) }
    }

    private var hasUnsavedEdits: Bool {
        original.map { Data(editor.string.utf8) != $0 } ?? false
    }

    @objc private func reloadRules() {
        guard hasUnsavedEdits else { loadRules(); return }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved rule edits?"
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Reload from Disk")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.loadRules() }
        }
    }

    private func loadRules() {
        do {
            let data = try CustomRulesConfig.readDocument()
            guard let text = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            original = data
            editor.isEditable = true
            editor.string = text
            _ = try CustomRulesConfig.decode(data)
            setStatus("Edit the JSON, then save to apply the rules.")
        } catch let error as DecodingError {
            setStatus(CustomRulesConfig.validationMessage(for: error), isError: true)
        } catch let error as CustomRulesConfig.RegexValidationError {
            setStatus(error.localizedDescription, isError: true)
        } catch {
            CustomRulesConfig.logFailure("Open custom rules editor", error: error)
            if original == nil { editor.isEditable = false }
            setStatus("Couldn’t open rules.json. \(error.localizedDescription)", isError: true)
        }
    }

    @objc private func saveRules() {
        guard let original else { return }
        let data = Data(editor.string.utf8)
        do {
            try CustomRulesConfig.saveDocument(data, replacing: original)
            self.original = data
            didSave()
            setStatus("Rules saved and applied.")
        } catch let error as DecodingError {
            setStatus(CustomRulesConfig.validationMessage(for: error), isError: true)
        } catch let error as CustomRulesConfig.RegexValidationError {
            setStatus(error.localizedDescription, isError: true)
        } catch {
            CustomRulesConfig.logFailure("Save custom rules editor", error: error)
            setStatus("Couldn’t save rules.json. \(error.localizedDescription)", isError: true)
        }
    }

    private func setStatus(_ text: String, isError: Bool = false) {
        status.stringValue = text
        status.textColor = isError ? .systemRed : .secondaryLabelColor
    }
}
