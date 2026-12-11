import AVFoundation
import SwiftUI

// The Settings window, laid out like BetterCapture's: a sidebar of panes, each a grouped form.
// It shares its preferences with the menu panel.

@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView())
            hosting.sceneBridgingOptions = [.toolbars]
            let window = NSWindow(contentViewController: hosting)
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 720, height: 520))
            window.center()
            window.title = SettingsPane.general.rawValue
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// A hosted SwiftUI view can't set its window's title, so the selected pane sets it here.
    static func setTitle(_ title: String) {
        window?.title = title
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General"
    case video = "Video"
    case audio = "Audio"
    case shortcuts = "Shortcuts"
    case commandLine = "Command Line"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .general: return "gearshape.fill"
        case .video: return "video.fill"
        case .audio: return "waveform"
        case .shortcuts: return "command"
        case .commandLine: return "terminal.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: return .gray
        case .video: return .blue
        case .audio: return .pink
        case .shortcuts: return .indigo
        case .commandLine: return .teal
        }
    }
}

/// The selected pane, with browser-style back and forward.
struct SettingsNavigation {
    private(set) var current = SettingsPane.general
    private var backStack: [SettingsPane] = []
    private var forwardStack: [SettingsPane] = []

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    mutating func visit(_ pane: SettingsPane) {
        guard pane != current else { return }
        backStack.append(current)
        forwardStack.removeAll()
        current = pane
    }

    mutating func goBack() {
        guard let pane = backStack.popLast() else { return }
        forwardStack.append(current)
        current = pane
    }

    mutating func goForward() {
        guard let pane = forwardStack.popLast() else { return }
        backStack.append(current)
        current = pane
    }
}

struct SettingsView: View {
    @State private var navigation = SettingsNavigation()

    var body: some View {
        NavigationSplitView {
            // Plain buttons rather than List selection, so the current pane gets a gray highlight.
            List(SettingsPane.allCases) { pane in
                Button {
                    navigation.visit(pane)
                } label: {
                    Label {
                        Text(pane.rawValue)
                            .bold(pane == navigation.current)
                    } icon: {
                        Image(systemName: pane.systemImage)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(pane.tint.gradient, in: .rect(cornerRadius: 5))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                    .background(.fill.secondary.opacity(pane == navigation.current ? 1 : 0), in: .rect(cornerRadius: 8))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets())
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(220)
        } detail: {
            Group {
                switch navigation.current {
                case .general: GeneralSettingsView()
                case .video: VideoSettingsView()
                case .audio: AudioSettingsView()
                case .shortcuts: ShortcutsSettingsView()
                case .commandLine: CommandLineSettingsView()
                }
            }
            .navigationTitle(navigation.current.rawValue)
            .onChange(of: navigation.current, initial: true) { SettingsWindow.setTitle(navigation.current.rawValue) }
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button("Back", systemImage: "chevron.left") { navigation.goBack() }
                        .disabled(!navigation.canGoBack)
                    Button("Forward", systemImage: "chevron.right") { navigation.goForward() }
                        .disabled(!navigation.canGoForward)
                }
            }
        }
        .frame(width: 720, height: 520)
    }
}

/// A section footer with a leading info icon.
struct SettingsFooter: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

// MARK: - General

struct GeneralSettingsView: View {
    @AppStorage(Pref.saveFolder) private var saveFolder = Pref.defaultFolder.path
    @AppStorage(Pref.countdown) private var countdown = 0
    @AppStorage(Pref.trimAfterRecording) private var trimAfterRecording = false
    @AppStorage(Pref.hideIconWhileRecording) private var hideIcon = false
    @AppStorage(Pref.hotkeyLabel) private var hotkeyLabel = Shortcut.standard.label

    private var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return saveFolder.hasPrefix(home) ? "~" + saveFolder.dropFirst(home.count) : saveFolder
    }

    var body: some View {
        Form {
            Section("Output Location") {
                LabeledContent {
                    HStack {
                        Button("Change...", action: chooseFolder)
                        if saveFolder != Pref.defaultFolder.path {
                            Button("Reset", role: .destructive) { saveFolder = Pref.defaultFolder.path }
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "folder")
                        Text(displayPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Section {
                Picker("Countdown", selection: $countdown) {
                    Text("None").tag(0)
                    Text("3 s").tag(3)
                    Text("5 s").tag(5)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Toggle("Trim After Recording", isOn: $trimAfterRecording)
            } header: {
                Text("Recording")
            } footer: {
                SettingsFooter("The countdown shows on the display being recorded and is never in the recording. Trim opens each recording in a trim window, then saves the trimmed copy without re-encoding.")
            }

            Section {
                Toggle("Hide Menu Bar Icon While Recording", isOn: $hideIcon)
            } header: {
                Text("Menu Bar")
            } footer: {
                SettingsFooter("macOS draws menu bar icons itself, so this one would otherwise show in recordings. Stop with \(hotkeyLabel), cliffcap stop or cliffcapture://stop.")
            }

            Section("About") {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")
            }
        }
        .formStyle(.grouped)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Select Output Directory"
        panel.message = "Choose where recordings will be saved"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: saveFolder)
        if panel.runModal() == .OK, let url = panel.url {
            saveFolder = url.path
        }
    }
}

// MARK: - Video

struct VideoSettingsView: View {
    @AppStorage(Pref.codec) private var codec = Codec.hevc.rawValue
    @AppStorage(Pref.frameRate) private var frameRate = 60
    @AppStorage(Pref.hdr) private var hdr = false
    @AppStorage(Pref.alpha) private var alpha = false
    @AppStorage(Pref.showCursor) private var showCursor = true
    @AppStorage(Pref.clickHighlights) private var clickHighlights = false
    @AppStorage(Pref.hideMenuBar) private var hideMenuBar = false
    @AppStorage(Pref.hideDock) private var hideDock = false
    @AppStorage(Pref.hideWallpaper) private var hideWallpaper = false

    private var selectedCodec: Codec { Codec(rawValue: codec) ?? .hevc }

    var body: some View {
        Form {
            Section {
                Picker("Frame Rate", selection: $frameRate) {
                    Text("24 fps").tag(24)
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                Picker("Codec", selection: $codec) {
                    ForEach(Codec.allCases) { Text($0.label).tag($0.rawValue) }
                }
            } header: {
                Text("Recording")
            } footer: {
                SettingsFooter("H.264 and HEVC save as .mp4, ProRes and transparent recordings as .mov. H.264 recordings larger than 4096 × 2304 are scaled down to fit.")
            }

            Section("Advanced") {
                Toggle("Capture Alpha Channel", isOn: $alpha)
                    .disabled(!selectedCodec.supportsAlpha)
                    .help(selectedCodec.supportsAlpha
                          ? "Keeps a recorded window's shadow and rounded corners see-through"
                          : "Alpha channel needs HEVC or ProRes 4444")
                Toggle("HDR Recording", isOn: $hdr)
                    .disabled(!selectedCodec.supportsHDR)
                    .help(selectedCodec.supportsHDR
                          ? "Records 10-bit BT.2020 PQ for high dynamic range content"
                          : "HDR needs HEVC or ProRes")
            }

            Section {
                Toggle("Show Cursor", isOn: $showCursor)
                Toggle("Highlight Clicks", isOn: $clickHighlights)
                    .disabled(hdr && selectedCodec.supportsHDR)
                Toggle("Show Wallpaper", isOn: !$hideWallpaper)
                Toggle("Show Menu Bar", isOn: !$hideMenuBar)
                Toggle("Show Dock", isOn: !$hideDock)
            } header: {
                Text("Display Elements")
            } footer: {
                SettingsFooter("Highlight Clicks draws a fading ring where you click, in the recording only. It isn't available with HDR. Cliff Capture's own windows are never recorded.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Audio

struct AudioSettingsView: View {
    @AppStorage(Pref.systemAudio) private var systemAudio = true
    @AppStorage(Pref.microphone) private var microphone = false
    @AppStorage(Pref.microphoneID) private var microphoneID = ""

    var body: some View {
        Form {
            Section {
                Toggle("Capture System Audio", isOn: $systemAudio)
                    .help("Record audio from applications and system sounds")
                Toggle("Capture Microphone", isOn: $microphone)
                    .help("Record audio from the selected microphone input")
                if microphone {
                    Picker("Microphone", selection: $microphoneID) {
                        Text("System Default").tag("")
                        ForEach(Microphones.all, id: \.uniqueID) { device in
                            Text(device.localizedName).tag(device.uniqueID)
                        }
                    }
                }
            } header: {
                Text("Sources")
            } footer: {
                SettingsFooter("Each source is recorded to its own AAC track, padded with silence at the start so it lines up with the video. Window and app recordings get all system audio, not just that app's.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Shortcuts

struct ShortcutsSettingsView: View {
    var body: some View {
        Form {
            Section {
                LabeledContent("Toggle Recording") { ShortcutRecorder() }
            } header: {
                Text("Recording")
            } footer: {
                SettingsFooter("Shortcuts work globally, even when Cliff Capture is not focused. Click the shortcut and press new keys; Delete turns it off, Escape cancels.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Command line

struct CommandLineSettingsView: View {
    private static let commands: [(String, String)] = [
        ("record, stop", "Start; stop and print the saved file"),
        ("toggle, toggle-copy", "Start or stop; copy the file when saved"),
        ("pause, resume, toggle-pause", "Pause or resume"),
        ("select-area", "Choose an area to record"),
        ("trim-last", "Trim the last recording"),
        ("show-menu, open-settings", "Open the panel or this window"),
        ("open-recordings", "Open the output folder"),
        ("status, settings", "Print the state or the preferences"),
    ]

    private var linked: Bool {
        FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cliffcap").path)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Command") {
                    Text(linked ? "~/.local/bin/cliffcap" : Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/cliffcap").path)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("URL Scheme") {
                    Text("cliffcapture://<command>")
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("cliffcap")
            } footer: {
                SettingsFooter("build.py --install links cliffcap into ~/.local/bin. It opens Cliff Capture if it isn't running.")
            }

            Section("Commands") {
                ForEach(Self.commands, id: \.0) { name, summary in
                    LabeledContent {
                        Text(summary).foregroundStyle(.secondary)
                    } label: {
                        Text(name).font(.system(.body, design: .monospaced))
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Shortcut recorder

/// Click, then press the new shortcut. Escape cancels; Delete turns the shortcut off.
struct ShortcutRecorder: View {
    @AppStorage(Pref.hotkeyLabel) private var label = Shortcut.standard.label
    @State private var listening = false
    @State private var monitor: Any?
    @State private var message: String?

    var body: some View {
        HStack(spacing: 6) {
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            Button(listening ? "Type shortcut…" : label) {
                listening ? stop(restore: true) : start()
            }
            .frame(minWidth: 90)
            if label != Shortcut.standard.label && !listening {
                Button("Reset") { save(.standard) }
            }
        }
        .onDisappear { stop(restore: true) }
    }

    private func start() {
        message = nil
        listening = true
        // Free the current shortcut so pressing it again records it rather than starting a recording.
        Hotkey.unregister()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch Int(event.keyCode) {
            case 53:  // Escape
                stop(restore: true)
            case 51, 117:  // Delete, Forward Delete
                stop(restore: false)
                save(.none)
            default:
                guard let shortcut = Shortcut(event: event) else {
                    message = "Add ⌘, ⌥ or ⌃"
                    return nil
                }
                stop(restore: false)
                save(shortcut)
            }
            return nil
        }
    }

    private func stop(restore: Bool) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if listening && restore { Hotkey.register(Shortcut.saved) }
        listening = false
    }

    private func save(_ shortcut: Shortcut) {
        if Hotkey.register(shortcut) {
            Shortcut.saved = shortcut
            label = shortcut.label
            message = nil
        } else {
            message = "In use by another app"
            Hotkey.register(Shortcut.saved)
        }
    }
}

