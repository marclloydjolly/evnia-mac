import Cocoa
import Carbon.HIToolbox

// ---------------------------------------------------------------------------
// Evnia KVM — a macOS menu-bar app that switches the Philips Evnia monitor's
// input source over DDC/CI. With the monitor's KVM set to "Auto", the USB
// peripherals (keyboard / mouse / webcam) follow the active video input, so
// switching the input hands the whole KVM over to the other computer.
//
// The heavy lifting (Apple-Silicon I2C / display matching) is delegated to
// `m1ddc` (https://github.com/waydabber/m1ddc), installed via Homebrew.
//
// Input names, "this Mac", and the F13 swap target are all editable at
// runtime via the Preferences window (stored in UserDefaults) — no rebuild
// needed when you re-wire devices.
// ---------------------------------------------------------------------------

struct InputSource {
    let name: String   // fixed connector label
    let code: Int      // DDC VCP 0x60 value
}

// The physical inputs present on the Evnia 49M2C8900L, confirmed by probing
// the monitor (USB-C is 21 on this model, not the generic 27 m1ddc assumes).
let INPUTS: [InputSource] = [
    InputSource(name: "DisplayPort", code: 15),
    InputSource(name: "USB-C",       code: 21),
    InputSource(name: "HDMI 1",      code: 17),
    InputSource(name: "HDMI 2",      code: 18),
]

// ---------------------------------------------------------------------------
// User-editable settings (UserDefaults)
// ---------------------------------------------------------------------------

// Seed names — used until the user edits them in Preferences.
let DEFAULT_LABELS: [Int: String] = [
    15: "Home MacBook",
    21: "Work MacBook",
    17: "Xbox Series X",
    18: "HDMI 2",
]

func defaultsKeyForLabel(_ code: Int) -> String { "label_\(code)" }

// Friendly, user-set name for an input code (falls back to seed, then connector).
func label(forCode code: Int) -> String {
    if let custom = UserDefaults.standard.string(forKey: defaultsKeyForLabel(code)),
       !custom.trimmingCharacters(in: .whitespaces).isEmpty {
        return custom
    }
    return DEFAULT_LABELS[code] ?? connectorName(forCode: code)
}

func connectorName(forCode code: Int) -> String {
    INPUTS.first(where: { $0.code == code })?.name ?? "Input \(code)"
}

// Which input THIS Mac is plugged into (so its menu row reads "this Mac").
let DEFAULT_SELF_INPUT = 15
func selfInputCode() -> Int {
    let v = UserDefaults.standard.integer(forKey: "selfInput")
    return v == 0 ? DEFAULT_SELF_INPUT : v
}

// Which input the F13 hotkey swaps to. Defaults to "the other original Mac".
func toggleTargetCode() -> Int {
    let v = UserDefaults.standard.integer(forKey: "toggleTarget")
    if v != 0 { return v }
    return selfInputCode() == 15 ? 21 : 15
}

// ---------------------------------------------------------------------------
// Global hotkey configuration
// ---------------------------------------------------------------------------
func toggleHotKeyCode() -> Int {
    let v = UserDefaults.standard.integer(forKey: "toggleKeyCode")
    return v == 0 ? kVK_F13 : v
}
func toggleHotKeyMods() -> UInt32 {
    UInt32(UserDefaults.standard.integer(forKey: "toggleModifiers"))
}
func keyName(_ keyCode: Int) -> String {
    let names: [Int: String] = [
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
        kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]
    return names[keyCode] ?? "key \(keyCode)"
}

// ---------------------------------------------------------------------------
// m1ddc bridge
// ---------------------------------------------------------------------------

final class DDC {
    static let candidatePaths = [
        "/opt/homebrew/bin/m1ddc",
        "/usr/local/bin/m1ddc",
        "/opt/local/bin/m1ddc",
    ]

    static func binaryPath() -> String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs m1ddc with the given args, returns trimmed stdout (nil on failure).
    @discardableResult
    static func run(_ args: [String]) -> String? {
        guard let path = binaryPath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return nil
        }
        proc.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func currentInput() -> Int? {
        guard let s = run(["get", "input"]) else { return nil }
        return Int(s)
    }

    @discardableResult
    static func setInput(_ code: Int) -> Bool {
        run(["set", "input", "\(code)"]) != nil
    }
}

// ---------------------------------------------------------------------------
// Global hotkeys (Carbon RegisterEventHotKey — no Accessibility permission
// required, works system-wide while the app runs in the menu bar).
// ---------------------------------------------------------------------------

final class HotKeyManager {
    static let shared = HotKeyManager()
    private var actions: [UInt32: () -> Void] = [:]
    private var installed = false

    struct Binding {
        let id: UInt32
        let keyCode: UInt32
        let modifiers: UInt32
        let action: () -> Void
    }

    func register(_ bindings: [Binding]) {
        installHandler()
        for b in bindings {
            actions[b.id] = b.action
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: OSType(0x4B564D31), id: b.id) // 'KVM1'
            let status = RegisterEventHotKey(b.keyCode, b.modifiers, hkID,
                                             GetEventDispatcherTarget(), 0, &ref)
            if status != noErr {
                NSLog("EvniaKVM: could not register hotkey id=\(b.id) (status \(status))")
            }
        }
    }

    private func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: OSType(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(),
            { (_, eventRef, _) -> OSStatus in
                guard let eventRef = eventRef else { return OSStatus(eventNotHandledErr) }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
                if err == noErr {
                    let id = hkID.id
                    DispatchQueue.main.async { HotKeyManager.shared.actions[id]?() }
                }
                return noErr
            }, 1, &spec, nil, nil)
    }
}

// ---------------------------------------------------------------------------
// Preferences window (built programmatically — no nib)
// ---------------------------------------------------------------------------

final class FlippedView: NSView { override var isFlipped: Bool { true } }

final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    private var fields: [Int: NSTextField] = [:]   // input code -> name field
    private var selfPopup: NSPopUpButton!
    private var togglePopup: NSPopUpButton!
    private let onSave: () -> Void

    init(onSave: @escaping () -> Void) {
        self.onSave = onSave
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 372),
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = "Evnia KVM Preferences"
        super.init(window: win)
        win.delegate = self
        win.center()
        buildUI()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func makeLabel(_ text: String, _ frame: NSRect, bold: Bool = false, secondary: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.frame = frame
        if bold { l.font = .boldSystemFont(ofSize: NSFont.systemFontSize) }
        if secondary { l.textColor = .secondaryLabelColor }
        return l
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let root = FlippedView(frame: content.bounds)
        root.autoresizingMask = [.width, .height]
        content.addSubview(root)

        var y: CGFloat = 18
        root.addSubview(makeLabel("Name each monitor input:", NSRect(x: 20, y: y, width: 420, height: 18), bold: true))
        y += 30

        for input in INPUTS {
            root.addSubview(makeLabel("\(input.name)",
                                  NSRect(x: 24, y: y + 4, width: 110, height: 18)))
            root.addSubview(makeLabel("· \(input.code)",
                                  NSRect(x: 130, y: y + 4, width: 40, height: 18), secondary: true))
            let tf = NSTextField(frame: NSRect(x: 176, y: y, width: 260, height: 24))
            tf.stringValue = currentName(forCode: input.code)
            tf.placeholderString = DEFAULT_LABELS[input.code] ?? input.name
            tf.isEditable = true
            tf.isBezeled = true
            tf.bezelStyle = .roundedBezel
            fields[input.code] = tf
            root.addSubview(tf)
            y += 34
        }

        y += 8
        let sep = NSBox(frame: NSRect(x: 20, y: y, width: 420, height: 1))
        sep.boxType = .separator
        root.addSubview(sep)
        y += 16

        root.addSubview(makeLabel("This Mac is on:", NSRect(x: 24, y: y + 4, width: 150, height: 18)))
        selfPopup = makePopup(frame: NSRect(x: 176, y: y, width: 260, height: 26), selected: selfInputCode())
        root.addSubview(selfPopup)
        y += 36

        root.addSubview(makeLabel("F13 swaps to:", NSRect(x: 24, y: y + 4, width: 150, height: 18)))
        togglePopup = makePopup(frame: NSRect(x: 176, y: y, width: 260, height: 26), selected: toggleTargetCode())
        root.addSubview(togglePopup)
        y += 40

        let cancel = NSButton(frame: NSRect(x: 250, y: y, width: 90, height: 30))
        cancel.title = "Cancel"
        cancel.bezelStyle = .rounded
        cancel.target = self
        cancel.action = #selector(cancel(_:))
        root.addSubview(cancel)

        let save = NSButton(frame: NSRect(x: 346, y: y, width: 90, height: 30))
        save.title = "Save"
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"   // default button
        save.target = self
        save.action = #selector(save(_:))
        root.addSubview(save)
    }

    private func makePopup(frame: NSRect, selected: Int) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: frame, pullsDown: false)
        for input in INPUTS {
            popup.addItem(withTitle: "\(currentName(forCode: input.code))  (\(input.name))")
            popup.lastItem?.tag = input.code
        }
        popup.selectItem(withTag: selected)
        return popup
    }

    // Reads the CURRENT field value if the window is open, else the stored label.
    private func currentName(forCode code: Int) -> String {
        if let tf = fields[code], window?.isVisible == true {
            let v = tf.stringValue.trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { return v }
        }
        return label(forCode: code)  // free function above
    }

    @objc private func save(_ sender: Any?) {
        let d = UserDefaults.standard
        for (code, tf) in fields {
            let v = tf.stringValue.trimmingCharacters(in: .whitespaces)
            if v.isEmpty {
                d.removeObject(forKey: defaultsKeyForLabel(code))   // revert to default
            } else {
                d.set(v, forKey: defaultsKeyForLabel(code))
            }
        }
        if let selfTag = selfPopup.selectedItem?.tag { d.set(selfTag, forKey: "selfInput") }
        if let tgtTag = togglePopup.selectedItem?.tag { d.set(tgtTag, forKey: "toggleTarget") }
        onSave()
        window?.close()
    }

    @objc private func cancel(_ sender: Any?) {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        // Return to menu-bar-only once the window is dismissed.
        NSApp.setActivationPolicy(.accessory)
    }

    func show() {
        NSApp.setActivationPolicy(.regular)   // give the window real focus for typing
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var prefs: PreferencesWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "keyboard.macwindow",
                              accessibilityDescription: "Evnia KVM")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "Evnia KVM"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu(menu, currentInput: nil)

        registerHotKeys()
    }

    private func registerHotKeys() {
        HotKeyManager.shared.register([
            .init(id: 1,
                  keyCode: UInt32(toggleHotKeyCode()),
                  modifiers: toggleHotKeyMods()) { [weak self] in
                self?.switchInput(toggleTargetCode())
            },
        ])
    }

    // Refresh the menu (and current-input readout) each time it opens.
    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu(menu, currentInput: DDC.currentInput())
    }

    private func rebuildMenu(_ menu: NSMenu, currentInput: Int?) {
        menu.removeAllItems()

        guard DDC.binaryPath() != nil else {
            let warn = NSMenuItem(title: "m1ddc not found", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
            let help = NSMenuItem(title: "Install:  brew install m1ddc",
                                  action: #selector(copyInstallCmd), keyEquivalent: "")
            help.target = self
            menu.addItem(help)
            menu.addItem(.separator())
            addQuit(to: menu)
            return
        }

        let header = NSMenuItem(title: "Philips Evnia KVM", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let selfCode = selfInputCode()

        // One row per input, using the user's editable names.
        for input in INPUTS {
            let c = input.code
            let lbl = label(forCode: c)
            var title = (currentInput == c ? "Showing — \(lbl)" : "Switch to \(lbl)")
            title += "  (\(input.name)\(c == selfCode ? ", this Mac" : ""))"
            let mi = NSMenuItem(title: title, action: #selector(switchToInput(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = c
            if currentInput == c { mi.state = .on }
            menu.addItem(mi)
        }

        menu.addItem(.separator())

        let prefsItem = NSMenuItem(title: "Preferences…", action: #selector(openPreferences),
                                   keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        let hint = NSMenuItem(
            title: "Hotkey — \(keyName(toggleHotKeyCode())) swaps to \(label(forCode: toggleTargetCode()))",
            action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)

        menu.addItem(.separator())
        addQuit(to: menu)
    }

    private func addQuit(to menu: NSMenu) {
        let quit = NSMenuItem(title: "Quit Evnia KVM", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: - Actions

    @objc private func switchToInput(_ sender: NSMenuItem) {
        switchInput(sender.tag)
    }

    private func switchInput(_ code: Int) {
        DispatchQueue.global(qos: .userInitiated).async {
            DDC.setInput(code)
        }
    }

    @objc private func openPreferences() {
        if prefs == nil {
            prefs = PreferencesWindowController(onSave: { [weak self] in
                // Re-register the hotkey in case its target changed, and the
                // menu will pick up new names on next open.
                self?.registerHotKeys()
            })
        }
        prefs?.show()
    }

    @objc private func copyInstallCmd() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("brew install m1ddc", forType: .string)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // no Dock icon, menu-bar only
let delegate = AppDelegate()
app.delegate = delegate
app.run()
