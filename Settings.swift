import AVFoundation
import AppKit
import Carbon

// Recording preferences, stored in UserDefaults so they survive relaunches.

enum Codec: String, CaseIterable, Identifiable {
    case h264, hevc, proRes422, proRes4444

    var id: String { rawValue }

    var label: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .proRes422: return "ProRes 422"
        case .proRes4444: return "ProRes 4444"
        }
    }

    var isProRes: Bool { self == .proRes422 || self == .proRes4444 }
    var supportsHDR: Bool { self != .h264 }
    var supportsAlpha: Bool { self == .hevc || self == .proRes4444 }

    func writerType(alpha: Bool) -> AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return alpha ? .hevcWithAlpha : .hevc
        case .proRes422: return .proRes422
        case .proRes4444: return .proRes4444
        }
    }

    /// Pixel format ScreenCaptureKit delivers for HDR capture with this codec.
    var hdrPixelFormat: OSType {
        switch self {
        case .h264: return kCVPixelFormatType_32BGRA
        case .hevc: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case .proRes422: return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        case .proRes4444: return kCVPixelFormatType_64RGBAHalf
        }
    }

    /// Bits per pixel per frame for the bitrate of the delivery codecs. ProRes is fixed quality.
    var bitsPerPixel: Double? {
        switch self {
        case .h264: return 0.12
        case .hevc: return 0.08
        case .proRes422, .proRes4444: return nil
        }
    }
}

enum CaptureMode: String, CaseIterable, Identifiable {
    case display, window, app, area

    var id: String { rawValue }

    var label: String {
        switch self {
        case .display: return "Display"
        case .window: return "Window"
        case .app: return "App"
        case .area: return "Area"
        }
    }
}

enum Pref {
    static let captureMode = "captureMode"
    /// Chosen windows as "id,id"; empty means the front window.
    static let windowIDs = "windowIDs"
    static let appBundleID = "appBundleID"
    static let area = "area"
    static let askForArea = "askForArea"
    static let showCursor = "showCursor"
    static let clickHighlights = "clickHighlights"
    static let countdown = "countdown"
    static let trimAfterRecording = "trimAfterRecording"
    static let hideIconWhileRecording = "hideIconWhileRecording"
    static let codec = "codec"
    static let frameRate = "frameRate"
    static let systemAudio = "systemAudio"
    static let microphone = "microphone"
    static let microphoneID = "microphoneID"
    static let hdr = "hdr"
    static let alpha = "alpha"
    static let hideMenuBar = "hideMenuBar"
    static let hideDock = "hideDock"
    static let hideWallpaper = "hideWallpaper"
    static let saveFolder = "saveFolder"
    static let displayID = "displayID"
    static let hotkeyCode = "hotkeyCode"
    static let hotkeyModifiers = "hotkeyModifiers"
    static let hotkeyLabel = "hotkeyLabel"

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Cliff Capture")
    }

    static func register() {
        UserDefaults.standard.register(defaults: [
            captureMode: CaptureMode.display.rawValue,
            windowIDs: "",
            appBundleID: "",
            area: "",
            askForArea: true,
            showCursor: true,
            clickHighlights: false,
            countdown: 0,
            trimAfterRecording: false,
            hideIconWhileRecording: false,
            codec: Codec.hevc.rawValue,
            frameRate: 60,
            systemAudio: true,
            microphone: false,
            microphoneID: "",
            hdr: false,
            alpha: false,
            hideMenuBar: false,
            hideDock: false,
            hideWallpaper: false,
            saveFolder: defaultFolder.path,
            displayID: 0,
            hotkeyCode: Shortcut.standard.keyCode,
            hotkeyModifiers: Shortcut.standard.modifiers,
            hotkeyLabel: Shortcut.standard.label,
        ])
    }

    static func windowIDList(_ value: String) -> [CGWindowID] {
        value.split(separator: ",").compactMap { CGWindowID($0) }
    }

    static var saveFolderURL: URL {
        let path = UserDefaults.standard.string(forKey: saveFolder) ?? ""
        return path.isEmpty ? defaultFolder : URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Every stored preference, for `cliffcap settings`.
    static func snapshot() -> [String: String] {
        let keys = [captureMode, windowIDs, appBundleID, area, askForArea, showCursor, clickHighlights, countdown,
                    trimAfterRecording, hideIconWhileRecording, codec, frameRate, systemAudio, microphone, microphoneID,
                    hdr, alpha, hideMenuBar, hideDock, hideWallpaper, saveFolder, displayID, hotkeyLabel]
        var result: [String: String] = [:]
        for key in keys {
            result[key] = UserDefaults.standard.object(forKey: key).map { "\($0)" } ?? ""
        }
        return result
    }
}

/// The selected area: display-local points with a top-left origin, as `SCStreamConfiguration.sourceRect` wants.
struct Area: Equatable {
    var displayID: CGDirectDisplayID
    var rect: CGRect

    static var saved: Area? {
        get {
            let parts = (UserDefaults.standard.string(forKey: Pref.area) ?? "").split(separator: " ").compactMap { Double($0) }
            guard parts.count == 5 else { return nil }
            return Area(displayID: CGDirectDisplayID(parts[0]), rect: CGRect(x: parts[1], y: parts[2], width: parts[3], height: parts[4]))
        }
        set {
            let value = newValue.map { "\($0.displayID) \($0.rect.minX) \($0.rect.minY) \($0.rect.width) \($0.rect.height)" } ?? ""
            UserDefaults.standard.set(value, forKey: Pref.area)
        }
    }

    /// The area in global screen coordinates (bottom-left origin), for windows drawn around it.
    var screenFrame: CGRect? {
        guard let screen = NSScreen.screens.first(where: { Displays.id(of: $0) == displayID }) else { return nil }
        return CGRect(x: screen.frame.minX + rect.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    var label: String {
        let name = NSScreen.screens.first { Displays.id(of: $0) == displayID }?.localizedName ?? "a disconnected display"
        return "\(Int(rect.width)) × \(Int(rect.height)) on \(name)"
    }
}

/// A global shortcut in Carbon terms, plus how to show it.
struct Shortcut: Equatable {
    var keyCode: Int
    var modifiers: Int
    var label: String

    static let standard = Shortcut(keyCode: kVK_ANSI_R, modifiers: cmdKey | optionKey, label: "⌥⌘R")
    static let none = Shortcut(keyCode: -1, modifiers: 0, label: "None")

    static var saved: Shortcut {
        get {
            let defaults = UserDefaults.standard
            return Shortcut(keyCode: defaults.integer(forKey: Pref.hotkeyCode),
                            modifiers: defaults.integer(forKey: Pref.hotkeyModifiers),
                            label: defaults.string(forKey: Pref.hotkeyLabel) ?? "")
        }
        set {
            let defaults = UserDefaults.standard
            defaults.set(newValue.keyCode, forKey: Pref.hotkeyCode)
            defaults.set(newValue.modifiers, forKey: Pref.hotkeyModifiers)
            defaults.set(newValue.label, forKey: Pref.hotkeyLabel)
        }
    }

    /// Builds a shortcut from a key press, or nil if it has no modifier and isn't a function key.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let functionKeys: [Int: String] = [
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
            kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
            kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
        ]
        let named: [Int: String] = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_LeftArrow: "←", kVK_RightArrow: "→",
                                    kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟"]
        let code = Int(event.keyCode)
        let isFunctionKey = functionKeys[code] != nil
        guard isFunctionKey || !flags.intersection([.command, .option, .control]).isEmpty else { return nil }
        var carbon = 0
        var label = ""
        if flags.contains(.control) { carbon |= controlKey; label += "⌃" }
        if flags.contains(.option) { carbon |= optionKey; label += "⌥" }
        if flags.contains(.shift) { carbon |= shiftKey; label += "⇧" }
        if flags.contains(.command) { carbon |= cmdKey; label += "⌘" }
        label += functionKeys[code] ?? named[code] ?? (event.charactersIgnoringModifiers ?? "?").uppercased()
        self.init(keyCode: code, modifiers: carbon, label: label)
    }

    init(keyCode: Int, modifiers: Int, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }
}

/// What a recording captures, resolved when it starts.
enum CaptureTarget {
    case display(CGDirectDisplayID)
    case window(CGWindowID)
    /// Several windows, shown on their display with everything else left out.
    case windows([CGWindowID], display: CGDirectDisplayID)
    case app(pid_t)
    case area(Area)
}

/// A snapshot of the preferences, taken when a recording starts.
struct CaptureOptions {
    var mode: CaptureMode
    var displayID: CGDirectDisplayID
    var windowIDs: [CGWindowID]
    var appBundleID: String
    var askForArea: Bool
    var codec: Codec
    var frameRate: Int
    var showCursor: Bool
    var clickHighlights: Bool
    var countdown: Int
    var systemAudio: Bool
    var microphone: Bool
    var microphoneID: String?
    var hdr: Bool
    var alpha: Bool
    var hideMenuBar: Bool
    var hideDock: Bool
    var hideWallpaper: Bool

    static func current() -> CaptureOptions {
        let defaults = UserDefaults.standard
        let codec = Codec(rawValue: defaults.string(forKey: Pref.codec) ?? "") ?? .hevc
        let chosen = CGDirectDisplayID(defaults.integer(forKey: Pref.displayID))
        let micID = defaults.string(forKey: Pref.microphoneID) ?? ""
        let hdr = defaults.bool(forKey: Pref.hdr) && codec.supportsHDR
        return CaptureOptions(
            mode: CaptureMode(rawValue: defaults.string(forKey: Pref.captureMode) ?? "") ?? .display,
            displayID: chosen != 0 && Displays.isConnected(chosen) ? chosen : Displays.underPointer(),
            windowIDs: Pref.windowIDList(defaults.string(forKey: Pref.windowIDs) ?? ""),
            appBundleID: defaults.string(forKey: Pref.appBundleID) ?? "",
            askForArea: defaults.bool(forKey: Pref.askForArea),
            codec: codec,
            frameRate: max(1, defaults.integer(forKey: Pref.frameRate)),
            showCursor: defaults.bool(forKey: Pref.showCursor),
            // Highlights are drawn into 8-bit BGRA frames, which HDR capture doesn't use.
            clickHighlights: defaults.bool(forKey: Pref.clickHighlights) && !hdr,
            countdown: max(0, defaults.integer(forKey: Pref.countdown)),
            systemAudio: defaults.bool(forKey: Pref.systemAudio),
            microphone: defaults.bool(forKey: Pref.microphone),
            microphoneID: micID.isEmpty ? nil : micID,
            hdr: hdr,
            alpha: defaults.bool(forKey: Pref.alpha) && codec.supportsAlpha,
            hideMenuBar: defaults.bool(forKey: Pref.hideMenuBar),
            hideDock: defaults.bool(forKey: Pref.hideDock),
            hideWallpaper: defaults.bool(forKey: Pref.hideWallpaper)
        )
    }

    var fileExtension: String { codec.isProRes || alpha ? "mov" : "mp4" }
}

enum Displays {
    static func id(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { self.id(of: $0) == id }
    }

    static func underPointer() -> CGDirectDisplayID {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        return screen.map(id(of:)) ?? CGMainDisplayID()
    }

    static func isConnected(_ id: CGDirectDisplayID) -> Bool {
        screen(for: id) != nil
    }

    /// The display holding most of a rectangle in global top-left (CoreGraphics) coordinates.
    static func containing(_ bounds: CGRect) -> CGDirectDisplayID {
        var best = (id: Displays.underPointer(), area: CGFloat(0))
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        for id in ids {
            let overlap = CGDisplayBounds(id).intersection(bounds)
            if !overlap.isNull, overlap.width * overlap.height > best.area {
                best = (id, overlap.width * overlap.height)
            }
        }
        return best.id
    }
}

/// On-screen windows from the window server, front to back, without needing ScreenCaptureKit.
enum WindowList {
    struct Entry: Identifiable, Hashable {
        var id: CGWindowID
        var pid: pid_t
        var app: String
        var title: String
        var bounds: CGRect

        var label: String { title.isEmpty ? app : "\(app) — \(title)" }
    }

    static func onScreen() -> [Entry] {
        let own = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo),
                  bounds.width >= 40, bounds.height >= 40 else { return nil }
            return Entry(id: id, pid: pid, app: info[kCGWindowOwnerName as String] as? String ?? "",
                         title: info[kCGWindowName as String] as? String ?? "", bounds: bounds)
        }
    }

    static func bounds(of id: CGWindowID) -> CGRect? {
        let list = CGWindowListCreateDescriptionFromArray([NSNumber(value: id)] as CFArray) as? [[String: Any]]
        guard let info = list?.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: info)
    }
}
