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
// ---------------------------------------------------------------------------

struct InputSource {
    let name: String
    let code: Int
}

// Input-source codes (VCP 0x60) actually present on the Evnia 49M2C8900L,
// confirmed by probing the monitor (note: USB-C is 21 on this model, not the
// generic 27 that m1ddc assumes).
let INPUTS: [InputSource] = [
    InputSource(name: "DisplayPort", code: 15),
    InputSource(name: "USB-C",       code: 21),
    InputSource(name: "HDMI 1",      code: 17),
    InputSource(name: "HDMI 2",      code: 18),
]

// A real-world device wired to one of the inputs above. Each code is
// overridable via its UserDefaults key.
struct Device {
    let name: String
    let defaultCode: Int
    let defaultsKey: String
}

let DEVICES: [Device] = [
    Device(name: "Home MacBook",  defaultCode: 15, defaultsKey: "homeMacInput"),
    Device(name: "Work MacBook",  defaultCode: 21, defaultsKey: "workMacInput"),
    Device(name: "Xbox Series X", defaultCode: 17, defaultsKey: "xboxInput"),
]

func code(for device: Device) -> Int {
    let v = UserDefaults.standard.integer(forKey: device.defaultsKey)
    return v == 0 ? device.defaultCode : v
}

// The input this particular Mac is plugged into (so its menu entry is marked
// "this Mac"). Defaults to DisplayPort/15 (the Home MacBook); set the
// "selfInput" key to 21 when running on the Work MacBook.
let DEFAULT_SELF_INPUT = 15
func selfInputCode() -> Int {
    let v = UserDefaults.standard.integer(forKey: "selfInput")
    return v == 0 ? DEFAULT_SELF_INPUT : v
}

func macCode(_ name: String, fallback: Int) -> Int {
    DEVICES.first(where: { $0.name == name }).map(code(for:)) ?? fallback
}

// The "other Mac" — the one this Mac can toggle to. If we're the Home MacBook,
// that's the Work MacBook, and vice-versa.
func otherMacCode() -> Int {
    let home = macCode("Home MacBook", fallback: 15)
    let work = macCode("Work MacBook", fallback: 21)
    return selfInputCode() == home ? work : home
}

// ---------------------------------------------------------------------------
// Global hotkey configuration. F-keys above F12 are conflict-free and a
// programmable keyboard can emit them directly. Override the key codes /
// modifiers via UserDefaults if you want a different binding.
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

// Raw connector label, e.g. "DisplayPort 1", "USB-C", "HDMI 1".
func rawInputName(forCode target: Int) -> String {
    INPUTS.first(where: { $0.code == target })?.name ?? "Input \(target)"
}

// Friendly device name if one is wired to this code, else the connector label.
func inputName(forCode target: Int) -> String {
    if let dev = DEVICES.first(where: { code(for: $0) == target }) {
        return dev.name
    }
    return rawInputName(forCode: target)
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
// App
// ---------------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!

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
        rebuildMenu(menu, currentInput: nil) // initial placeholder

        registerHotKeys()
    }

    private func registerHotKeys() {
        HotKeyManager.shared.register([
            .init(id: 1,
                  keyCode: UInt32(toggleHotKeyCode()),
                  modifiers: toggleHotKeyMods()) { [weak self] in
                self?.switchInput(otherMacCode())
            },
        ])
    }

    // Refresh the menu (and current-input readout) each time it opens.
    func menuWillOpen(_ menu: NSMenu) {
        let current = DDC.currentInput()
        rebuildMenu(menu, currentInput: current)
    }

    private func rebuildMenu(_ menu: NSMenu, currentInput: Int?) {
        menu.removeAllItems()

        // m1ddc missing -> show install guidance only.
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

        // Header
        let header = NSMenuItem(title: "Philips Evnia KVM", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let status: String
        if let c = currentInput {
            status = "Showing: \(inputName(forCode: c))"
        } else {
            status = "Showing: (unknown)"
        }
        let statusMI = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        statusMI.isEnabled = false
        menu.addItem(statusMI)

        menu.addItem(.separator())

        // One click per real device. The current source gets a checkmark; the
        // Mac we're running on is labelled but still selectable (to grab back).
        let selfCode = selfInputCode()
        for dev in DEVICES {
            let c = code(for: dev)
            let suffix = (c == selfCode) ? "  (\(rawInputName(forCode: c)), this Mac)"
                                         : "  (\(rawInputName(forCode: c)))"
            let title = (currentInput == c ? "Showing — \(dev.name)" : "Switch to \(dev.name)") + suffix
            let mi = NSMenuItem(title: title, action: #selector(switchToInput(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = c
            if currentInput == c { mi.state = .on }
            menu.addItem(mi)
        }

        menu.addItem(.separator())

        // Full raw-input picker (escape hatch if the codes differ on your unit).
        let pickerItem = NSMenuItem(title: "All inputs", action: nil, keyEquivalent: "")
        let picker = NSMenu()
        for src in INPUTS {
            let mi = NSMenuItem(title: "\(src.name)  (\(src.code))",
                                action: #selector(switchToInput(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = src.code
            if currentInput == src.code { mi.state = .on }
            picker.addItem(mi)
        }
        pickerItem.submenu = picker
        menu.addItem(pickerItem)

        menu.addItem(.separator())

        // Hotkey hint (non-clickable).
        let hint = NSMenuItem(
            title: "Hotkey — Swap Macs: \(keyName(toggleHotKeyCode()))",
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
        // Run off the main thread so the menu closes snappily.
        DispatchQueue.global(qos: .userInitiated).async {
            DDC.setInput(code)
        }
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
