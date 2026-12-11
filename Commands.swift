import AppKit
import Carbon

// Ways to drive the recorder without any on-screen UI: the cliffcapture:// URL scheme,
// the cliffcap command-line tool (distributed notifications), and a global hotkey.

enum Command: String {
    case toggle, toggleCopy = "toggle-copy", start, record, stop, pause, resume
    case togglePause = "toggle-pause", openRecordings = "open-recordings", showMenu = "show-menu"
    case selectArea = "select-area", trimLast = "trim-last", openSettings = "open-settings", status, settings

    /// Runs the command and describes the result for the CLI.
    @MainActor func run() async -> [String: String] {
        let recorder = Recorder.shared
        var reply: [String: String] = [:]
        switch self {
        case .toggle: await recorder.toggle()
        case .toggleCopy: await recorder.toggle(copy: true)
        case .start, .record: await recorder.start()
        case .stop:
            if let url = await recorder.stop() { reply["path"] = url.path }
        case .pause: recorder.pause()
        case .resume: recorder.resume()
        case .togglePause: recorder.togglePause()
        case .openRecordings: recorder.openRecordings()
        case .showMenu: AppDelegate.shared?.showMenu()
        case .openSettings: SettingsWindow.show()
        case .selectArea:
            if recorder.state == .idle, let area = await AreaSelector.choose() {
                Area.saved = area
                UserDefaults.standard.set(CaptureMode.area.rawValue, forKey: Pref.captureMode)
            }
        case .trimLast:
            if let saved = recorder.lastSaved { Task { await recorder.trim(saved) } }
        case .status: break
        case .settings: reply = Pref.snapshot()
        }
        if recorder.state == .idle, let error = recorder.lastError, self != .status {
            reply["error"] = error
        }
        reply["state"] = recorder.state.rawValue
        reply["elapsed"] = String(format: "%.1f", recorder.elapsed)
        if reply["path"] == nil, let saved = recorder.lastSaved, self == .status { reply["lastSaved"] = saved.path }
        return reply
    }
}

enum CommandServer {
    static let commandName = Notification.Name("local.jameszangari.CliffCapture.command")
    static let replyName = Notification.Name("local.jameszangari.CliffCapture.reply")

    static func handle(url: URL) {
        // cliffcapture://toggle, cliffcapture://toggle-copy, ...
        let name = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let command = Command(rawValue: name.lowercased()) else {
            Notifier.failed("Unknown command: \(url.absoluteString)")
            return
        }
        Task { @MainActor in _ = await command.run() }
    }

    /// Request ids already handled; the CLI resends until it gets a reply.
    private static var seen: Set<String> = []

    static func listen() {
        DistributedNotificationCenter.default().addObserver(forName: commandName, object: nil, queue: .main) { note in
            guard let info = note.userInfo, let id = info["id"] as? String, !seen.contains(id),
                  let command = (info["command"] as? String).flatMap(Command.init(rawValue:)) else { return }
            seen.insert(id)
            Task { @MainActor in
                var reply = await command.run()
                reply["id"] = id
                DistributedNotificationCenter.default().postNotificationName(replyName, object: nil, userInfo: reply, deliverImmediately: true)
            }
        }
    }
}

/// The system-wide shortcut, through Carbon's hot key API, which needs no Accessibility permission.
enum Hotkey {
    static var action: (() -> Void)?
    private static var reference: EventHotKeyRef?
    private static var installed = false

    /// Registers the shortcut in place of the current one. Returns false if another app already has it.
    @discardableResult
    static func register(_ shortcut: Shortcut) -> Bool {
        unregister()
        guard shortcut.keyCode >= 0 else { return true }
        if !installed {
            installed = true
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                Hotkey.action?()
                return noErr
            }, 1, &event, nil, nil)
        }
        let id = EventHotKeyID(signature: OSType(0x434C_4346), id: 1)  // 'CLCF'
        return RegisterEventHotKey(UInt32(shortcut.keyCode), UInt32(shortcut.modifiers), id, GetApplicationEventTarget(), 0, &reference) == noErr
    }

    static func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
    }
}
