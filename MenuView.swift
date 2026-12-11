import AVFoundation
import Combine
import SwiftUI

// The panel shown from the menu bar icon, styled like BetterCapture's but kept short: what to record,
// a preview and the everyday toggles. Everything else is in the Settings window. It belongs to this
// app, so it never appears in recordings.

struct MenuView: View {
    @ObservedObject var recorder = Recorder.shared
    var close: () -> Void = {}

    @AppStorage(Pref.captureMode) private var mode = CaptureMode.display.rawValue
    @AppStorage(Pref.displayID) private var displayID = 0
    @AppStorage(Pref.windowIDs) private var windowIDs = ""
    @AppStorage(Pref.appBundleID) private var appBundleID = ""
    @AppStorage(Pref.askForArea) private var askForArea = true
    @AppStorage(Pref.area) private var areaValue = ""
    @AppStorage(Pref.showCursor) private var showCursor = true
    @AppStorage(Pref.systemAudio) private var systemAudio = true
    @AppStorage(Pref.microphone) private var microphone = false
    @AppStorage(Pref.alpha) private var alpha = false
    @AppStorage(Pref.hideMenuBar) private var hideMenuBar = false
    @AppStorage(Pref.hideDock) private var hideDock = false
    @AppStorage(Pref.hideWallpaper) private var hideWallpaper = false
    @AppStorage(Pref.hotkeyLabel) private var hotkeyLabel = Shortcut.standard.label

    private var isIdle: Bool { recorder.state == .idle }

    /// Everything the preview depends on; it's retaken when this changes.
    private var previewKey: String {
        [mode, "\(displayID)", windowIDs, appBundleID, areaValue, "\(showCursor)", "\(alpha)",
         "\(hideMenuBar)", "\(hideDock)", "\(hideWallpaper)"].joined(separator: "|")
    }

    var body: some View {
        VStack(spacing: 0) {
            if isIdle, Permissions.needsAttention(microphone: microphone) {
                PermissionBanner(microphone: microphone, close: close)
                MenuBarDivider()
            }

            recordRow
                .padding(.top, 8)
            if let error = recorder.lastError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
            }

            MenuBarDivider()

            ContentSelectionButton(close: close)
                .disabled(!isIdle)
            PreviewThumbnail()
            if CaptureMode(rawValue: mode) == .area {
                MenuBarToggle(name: "Ask for Area Each Time", isOn: $askForArea)
                    .disabled(!isIdle)
            }
            if hasSpecificSelection {
                Button(action: resetSelection) {
                    Text("Reset Selection")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(.gray.opacity(0.15), in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .disabled(!isIdle)
            }

            MenuBarDivider()

            Group {
                MenuBarToggle(name: "Show Cursor", isOn: $showCursor)
                MenuBarToggle(name: "Capture System Audio", isOn: $systemAudio)
                MenuBarToggle(name: "Capture Microphone", isOn: $microphone)
            }
            .disabled(!isIdle)

            MenuBarDivider()

            MenuBarActionButton(title: "Open Output Folder", systemImage: "folder") {
                recorder.openRecordings()
                close()
            }
            if let saved = recorder.lastSaved, FileManager.default.fileExists(atPath: saved.path) {
                MenuBarActionButton(title: "Trim Last Recording...", systemImage: "scissors", isDisabled: !isIdle) {
                    close()
                    Task { await recorder.trim(saved) }
                }
            }
            MenuBarActionButton(title: "Check for Updates...", systemImage: "arrow.down.circle") {
                close()
                Updater.checkNow()
            }
            MenuBarActionButton(title: "Settings...", systemImage: "gear") {
                close()
                SettingsWindow.show()
            }
            MenuBarActionButton(title: "Quit...", systemImage: "power") {
                NSApp.terminate(nil)
            }
            .padding(.bottom, 8)
        }
        .frame(width: 320)
        .onChange(of: previewKey) { Preview.shared.refresh() }
    }

    @ViewBuilder private var recordRow: some View {
        switch recorder.state {
        case .idle:
            MenuBarActionButton(title: "Start Recording", systemImage: "record.circle", accentColor: .green, trailing: hotkeyLabel) {
                close()
                Task { await recorder.toggle() }
            }
        case .countdown:
            MenuBarActionButton(title: "Cancel Countdown", systemImage: "xmark.circle", accentColor: .orange,
                                trailing: "\(recorder.countdownRemaining)") {
                Task { await recorder.toggle() }
            }
        case .starting, .stopping:
            MenuBarActionButton(title: recorder.state == .starting ? "Starting..." : "Saving...",
                                systemImage: "ellipsis.circle", isDisabled: true) {}
        case .recording, .paused:
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                RecordingButton(duration: Self.clock(recorder.elapsed), isPaused: recorder.state == .paused,
                                pauseAction: { recorder.togglePause() },
                                action: {
                                    close()
                                    Task { await recorder.toggle() }
                                })
            }
        }
    }

    // MARK: - Selection

    /// Whether a specific display, window, app or area is chosen rather than the default.
    private var hasSpecificSelection: Bool {
        switch CaptureMode(rawValue: mode) ?? .display {
        case .display: return displayID != 0
        case .window: return !windowIDs.isEmpty
        case .app: return !appBundleID.isEmpty
        case .area: return !areaValue.isEmpty
        }
    }

    private func resetSelection() {
        switch CaptureMode(rawValue: mode) ?? .display {
        case .display: displayID = 0
        case .window: windowIDs = ""
        case .app: appBundleID = ""
        case .area: areaValue = ""
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

prefix func ! (binding: Binding<Bool>) -> Binding<Bool> {
    Binding(get: { !binding.wrappedValue }, set: { binding.wrappedValue = !$0 })
}

extension CaptureMode {
    var icon: String {
        switch self {
        case .display: return "display"
        case .window: return "macwindow"
        case .app: return "square.on.square"
        case .area: return "rectangle.dashed"
        }
    }
}

// MARK: - Content selection

/// A split button: the left part picks what to record in the current mode, the chevron switches mode.
struct ContentSelectionButton: View {
    var close: () -> Void
    @AppStorage(Pref.captureMode) private var mode = CaptureMode.display.rawValue
    @AppStorage(Pref.displayID) private var displayID = 0
    @AppStorage(Pref.windowIDs) private var windowIDs = ""
    @AppStorage(Pref.appBundleID) private var appBundleID = ""
    @AppStorage(Pref.area) private var areaValue = ""
    @State private var isExpanded = false
    @State private var isMainHovered = false
    @State private var windows: [WindowList.Entry] = []
    @State private var apps: [NSRunningApplication] = []

    private var selectedMode: CaptureMode { CaptureMode(rawValue: mode) ?? .display }

    /// Switching mode opens that mode's list so the choices are in view.
    private var modeBinding: Binding<CaptureMode> {
        Binding {
            selectedMode
        } set: { option in
            mode = option.rawValue
            setExpanded(option != .area)
        }
    }

    private var hasSelection: Bool {
        switch selectedMode {
        case .display: return displayID != 0
        case .window: return !windowIDs.isEmpty
        case .app: return !appBundleID.isEmpty
        case .area: return !areaValue.isEmpty
        }
    }

    private var label: String {
        switch selectedMode {
        case .display:
            guard displayID != 0 else { return "Current Display" }
            return Displays.screen(for: CGDirectDisplayID(displayID))?.localizedName ?? "Disconnected Display"
        case .window:
            let chosen = Pref.windowIDList(windowIDs)
            switch chosen.count {
            case 0: return "Front Window"
            case 1: return windows.first { $0.id == chosen[0] }?.label ?? "Closed Window"
            default: return "\(chosen.count) Windows"
            }
        case .app:
            guard !appBundleID.isEmpty else { return "Front App" }
            return NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID).first?.localizedName ?? appBundleID
        case .area:
            _ = areaValue
            return Area.saved.map { "Change Area (\(Int($0.rect.width)) × \(Int($0.rect.height)))..." } ?? "Select Area..."
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            Picker("Record", selection: modeBinding) {
                ForEach(CaptureMode.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)

            VStack(spacing: 0) {
                Button(action: mainAction) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(hasSelection ? .blue.opacity(0.8) : .gray.opacity(0.2))
                                .frame(width: 24, height: 24)
                            Image(systemName: selectedMode.icon)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(hasSelection ? .white : .primary)
                        }
                        Text(label)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if selectedMode != .area {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .frame(width: 28, height: 28)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { isMainHovered = $0 }
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isMainHovered ? .gray.opacity(0.1) : .clear)
                        .padding(.horizontal, 4)
                )

                if isExpanded {
                    targetList
                        .padding(.leading, 12)
                        .background(.quaternary.opacity(0.3))
                }
            }
        }
        .onAppear(perform: refreshLists)
    }

    @ViewBuilder private var targetList: some View {
        switch selectedMode {
        case .display:
            VStack(spacing: 0) {
                DeviceRow(name: "Current Display", icon: "display", isSelected: displayID == 0) { pick { displayID = 0 } }
                    .help("Whichever display the mouse is on when recording starts")
                ForEach(NSScreen.screens, id: \.self) { screen in
                    let id = Int(Displays.id(of: screen))
                    DeviceRow(name: screen.localizedName, icon: "display", isSelected: displayID == id) { pick { displayID = id } }
                }
            }
        case .window:
            scrolling(rows: windows.count + 1) {
                DeviceRow(name: "Front Window", icon: "macwindow.badge.plus", isSelected: windowIDs.isEmpty) { pick { windowIDs = "" } }
                    .help("The front window of the app you were last using")
                // Pick several windows to record them on their display with everything else left out.
                ForEach(windows) { window in
                    let chosen = Pref.windowIDList(windowIDs)
                    DeviceRow(name: window.label, icon: "macwindow", isSelected: chosen.contains(window.id)) {
                        let updated = chosen.contains(window.id) ? chosen.filter { $0 != window.id } : chosen + [window.id]
                        windowIDs = updated.map(String.init).joined(separator: ",")
                    }
                }
            }
        case .app:
            scrolling(rows: apps.count + 1) {
                DeviceRow(name: "Front App", icon: "square.on.square", isSelected: appBundleID.isEmpty) { pick { appBundleID = "" } }
                ForEach(apps, id: \.processIdentifier) { app in
                    let id = app.bundleIdentifier ?? ""
                    DeviceRow(name: app.localizedName ?? id, icon: "app", isSelected: appBundleID == id) { pick { appBundleID = id } }
                }
            }
        case .area:
            EmptyView()
        }
    }

    /// Long lists scroll rather than growing the panel past the screen.
    private func scrolling<Content: View>(rows: Int, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(spacing: 0) { content() }
        }
        .frame(height: min(CGFloat(rows) * 32, 256))
    }

    private func mainAction() {
        if selectedMode == .area {
            close()
            Task {
                if let area = await AreaSelector.choose() { Area.saved = area }
            }
        } else {
            setExpanded(!isExpanded)
        }
    }

    private func pick(_ change: () -> Void) {
        change()
        setExpanded(false)
    }

    private func setExpanded(_ open: Bool) {
        if open { refreshLists() }
        withAnimation(.easeInOut(duration: 0.2)) {
            isExpanded = open
        }
    }

    private func refreshLists() {
        windows = WindowList.onScreen()
        apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }
}

// MARK: - Preview

/// A still of what will be recorded. Play streams it live; it stops when the panel closes.
struct PreviewThumbnail: View {
    @ObservedObject private var preview = Preview.shared
    @State private var isHovered = false

    var body: some View {
        Group {
            if let image = preview.image {
                ZStack {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 8))
                    controls
                }
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary)
                    .overlay {
                        Text(Permissions.hasScreenRecording ? "Nothing to preview" : "Preview needs Screen Recording permission")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 180)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onHover { isHovered = $0 }
    }

    private var controls: some View {
        ZStack {
            if isHovered || !preview.isLive {
                Color.black.opacity(0.3)
                    .clipShape(.rect(cornerRadius: 8))
                    .allowsHitTesting(false)
                Button {
                    Task {
                        if preview.isLive { await preview.stopLive() } else { await preview.startLive() }
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(.ultraThinMaterial)
                            .frame(width: 48, height: 48)
                        Image(systemName: preview.isLive ? "stop.fill" : "play.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
                .help(preview.isLive ? "Stop live preview" : "Live preview")
            }
            if preview.isLive {
                VStack {
                    HStack {
                        Spacer()
                        Text("LIVE")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.red, in: .capsule)
                    }
                    Spacer()
                }
                .padding(8)
            }
        }
    }
}

// MARK: - Recording button

/// Pause, stop and the elapsed time while recording.
struct RecordingButton: View {
    let duration: String
    let isPaused: Bool
    let pauseAction: () -> Void
    let action: () -> Void
    @State private var isHovered = false
    @State private var isPauseHovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button(isPaused ? "Resume recording" : "Pause recording", systemImage: isPaused ? "play.fill" : "pause.fill", action: pauseAction)
                .labelStyle(.iconOnly)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isPaused ? Color.orange : Color.primary)
                .frame(width: 28, height: 28)
                .background((isPaused ? Color.orange : Color.gray).opacity(isPauseHovered ? 0.2 : 0.12), in: .circle)
                .contentShape(.circle)
                .buttonStyle(.plain)
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .onHover { isPauseHovered = $0 }
                .help(isPaused ? "Resume recording" : "Pause recording")

            Button(action: action) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(.gray.opacity(0.2))
                            .frame(width: 24, height: 24)
                        Image(systemName: "stop.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.red.opacity(0.8))
                    }
                    Text(isPaused ? "Paused" : "Stop Recording")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isPaused ? Color.orange : Color.primary)
                }
                .padding(.leading, 2)
                .padding(.trailing, 12)
                .padding(.vertical, 6)
                .contentShape(.rect)
                .background(isHovered ? Color.red.opacity(0.1) : .clear, in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Stop recording")
            .onHover { isHovered = $0 }

            Spacer(minLength: 8)

            Text(duration)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .padding(.trailing, 24)
        }
    }
}

// MARK: - Permissions

/// Shown at the top of the panel while a permission is missing.
struct PermissionBanner: View {
    let microphone: Bool
    var close: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Permissions Required")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            if !Permissions.hasScreenRecording {
                PermissionRow(title: "Screen Recording") {
                    close()
                    Permissions.showOnboarding()
                }
            }
            if microphone && Permissions.microphoneDenied {
                PermissionRow(title: "Microphone") {
                    close()
                    Permissions.openMicrophoneSettings()
                }
            }
        }
        .padding(.bottom, 8)
    }
}

struct PermissionRow: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.system(size: 12))
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                Spacer()
                Text("Open Settings")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isHovered ? .gray.opacity(0.1) : .clear)
                .padding(.horizontal, 4)
        )
        .onHover { isHovered = $0 }
    }
}

// MARK: - Rows

struct MenuBarDivider: View {
    var body: some View {
        Divider()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }
}

/// A row with an icon in a circle, highlighted on hover.
struct MenuBarActionButton: View {
    let title: String
    var systemImage: String?
    var accentColor: Color = .primary
    var trailing: String?
    var isDisabled = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let systemImage {
                    ZStack {
                        Circle()
                            .fill(.gray.opacity(0.2))
                            .frame(width: 24, height: 24)
                        Image(systemName: systemImage)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(isDisabled ? Color.gray.opacity(0.3) : accentColor.opacity(0.8))
                    }
                }
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isDisabled ? Color.gray.opacity(0.5) : Color.primary)
                Spacer()
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isHovered && !isDisabled ? accentColor.opacity(0.1) : .clear)
                .padding(.horizontal, 4)
        )
        .onHover { isHovered = $0 }
    }
}

/// A label with a switch on the right.
struct MenuBarToggle: View {
    let name: String
    @Binding var isOn: Bool
    var isDisabled = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        HStack {
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isDisabled || !isEnabled ? .secondary : .primary)
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(.blue)
                .controlSize(.small)
                .disabled(isDisabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .contentShape(.rect)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isHovered && !isDisabled ? .gray.opacity(0.1) : .clear)
                .padding(.horizontal, 4)
        )
        .onHover { isHovered = $0 }
    }
}

/// A choice with an icon in a circle, as in BetterCapture's device lists.
struct DeviceRow: View {
    let name: String
    let icon: String
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isSelected ? .blue.opacity(0.8) : .gray.opacity(0.3))
                        .frame(width: 24, height: 24)
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSelected ? .white : .primary)
                }
                Text(name)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.blue)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isHovered ? .gray.opacity(0.1) : .clear)
                .padding(.horizontal, 4)
        )
        .onHover { isHovered = $0 }
    }
}

enum Microphones {
    static var all: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }
}

struct OnboardingView: View {
    @State private var granted = Permissions.hasScreenRecording
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Allow Screen Recording").font(.title2.bold())
            Text("Cliff Capture records your screen with ScreenCaptureKit, which needs Screen Recording permission. Turn on Cliff Capture in System Settings → Privacy & Security → Screen Recording.")
                .fixedSize(horizontal: false, vertical: true)
            if granted {
                Label("Permission granted. You can record now.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Text("If macOS asks you to quit and reopen, use Relaunch below.").foregroundStyle(.secondary).font(.callout)
            }
            HStack {
                if granted {
                    Button("Done") { Permissions.closeOnboarding() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Open System Settings") {
                        // The first request shows the system prompt; later ones do nothing, so open the pane too.
                        if !CGRequestScreenCaptureAccess() { Permissions.openScreenRecordingSettings() }
                    }
                    .keyboardShortcut(.defaultAction)
                    Button("Relaunch", action: AppDelegate.relaunch)
                }
            }
        }
        .padding(22)
        .frame(width: 420)
        .onReceive(timer) { _ in granted = Permissions.hasScreenRecording }
    }
}
