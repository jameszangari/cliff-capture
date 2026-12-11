import AVFoundation
import AppKit
import SwiftUI
import UserNotifications

// The one place that starts, pauses and stops recordings. The menu, hotkey, URL scheme and CLI all call in here.

@MainActor
final class Recorder: ObservableObject {
    enum State: String {
        case idle, starting, countdown, recording, paused, stopping
    }

    static let shared = Recorder()

    @Published private(set) var state = State.idle
    @Published private(set) var lastError: String?
    @Published private(set) var lastSaved: URL?
    @Published private(set) var countdownRemaining = 0
    /// The last app the user worked in, which "front window" and "front app" refer to.
    var lastFrontApp: NSRunningApplication?
    /// Recorded time so far, excluding pauses; read together with `resumedAt`.
    private(set) var elapsedBeforePause: TimeInterval = 0
    private(set) var resumedAt: Date?

    private var recording: Recording?
    private var copyWhenSaved = false
    private var countdownCancelled = false
    private var clickMonitor: Any?
    private var areaBorder: AreaBorder?

    var elapsed: TimeInterval {
        elapsedBeforePause + (resumedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    var isActive: Bool { state == .recording || state == .paused }

    func toggle(copy: Bool = false) async {
        switch state {
        case .idle:
            copyWhenSaved = copy
            await start()
        case .recording, .paused:
            if copy { copyWhenSaved = true }
            _ = await stop()
        case .countdown:
            countdownCancelled = true
        case .starting, .stopping:
            break
        }
    }

    func togglePause() {
        if state == .recording { pause() } else if state == .paused { resume() }
    }

    func start() async {
        guard state == .idle else { return }
        guard Permissions.hasScreenRecording else {
            Permissions.showOnboarding()
            fail("Cliff Capture needs Screen Recording permission.")
            return
        }
        state = .starting
        lastError = nil
        await Preview.shared.stopLive()
        let options = CaptureOptions.current()
        do {
            guard let target = try await resolveTarget(options) else {
                // The area selection was cancelled.
                state = .idle
                return
            }
            if options.countdown > 0, !(await countDown(from: options.countdown, on: target)) {
                state = .idle
                return
            }
            if UserDefaults.standard.bool(forKey: Pref.hideIconWhileRecording) {
                // Give the menu bar a moment to redraw without the icon before the first frame.
                state = .starting
                try? await Task.sleep(for: .milliseconds(250))
            }
            if options.microphone, !(await Permissions.requestMicrophone()) {
                throw RecordingError.writer("Microphone access is off. Allow it in System Settings → Privacy & Security → Microphone, or turn off the microphone.")
            }
            let folder = Pref.saveFolderURL
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = Recorder.uniqueURL(in: folder, ext: options.fileExtension)
            let recording = try await Recording.start(options: options, target: target, url: url)
            recording.onStreamStopped = { [weak self] error in
                Task { await self?.streamStopped(error) }
            }
            self.recording = recording
            if options.clickHighlights {
                watchClicks(for: target, recording: recording)
            }
            if case .area(let area) = target, let frame = area.screenFrame {
                areaBorder = AreaBorder(around: frame)
            }
            elapsedBeforePause = 0
            resumedAt = Date()
            state = .recording
        } catch {
            state = .idle
            fail(error.localizedDescription)
        }
    }

    /// Works out what to record from the preferences. Returns nil if the user cancelled choosing an area.
    private func resolveTarget(_ options: CaptureOptions) async throws -> CaptureTarget? {
        if options.mode == .area, options.askForArea || Area.saved.map({ Displays.isConnected($0.displayID) }) != true {
            guard let area = await AreaSelector.choose() else { return nil }
            Area.saved = area
            return .area(area)
        }
        return try currentTarget(options)
    }

    /// What the preferences point at right now, without asking for an area; nil in area mode when no
    /// area is saved. The preview shows this too.
    func currentTarget(_ options: CaptureOptions) throws -> CaptureTarget? {
        let own = ProcessInfo.processInfo.processIdentifier
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontApp = lastFrontApp ?? (frontmost?.processIdentifier == own ? nil : frontmost)
        switch options.mode {
        case .display:
            return .display(options.displayID)
        case .window:
            let windows = WindowList.onScreen()
            let chosen = options.windowIDs.filter { id in windows.contains { $0.id == id } }
            if chosen.count == 1 {
                return .window(chosen[0])
            }
            if let first = chosen.first, let bounds = WindowList.bounds(of: first) {
                return .windows(chosen, display: Displays.containing(bounds))
            }
            let front = windows.first { $0.pid == frontApp?.processIdentifier } ?? windows.first
            guard let front else { throw RecordingError.noWindow }
            return .window(front.id)
        case .app:
            let app = options.appBundleID.isEmpty
                ? frontApp
                : NSRunningApplication.runningApplications(withBundleIdentifier: options.appBundleID).first
            guard let app, !app.isTerminated else { throw RecordingError.noApp }
            return .app(app.processIdentifier)
        case .area:
            guard let saved = Area.saved, Displays.isConnected(saved.displayID) else { return nil }
            return .area(saved)
        }
    }

    /// Shows a countdown on the display being recorded. Returns false if it was cancelled.
    private func countDown(from seconds: Int, on target: CaptureTarget) async -> Bool {
        let screen: NSScreen?
        switch target {
        case .display(let id): screen = Displays.screen(for: id)
        case .area(let area): screen = Displays.screen(for: area.displayID)
        case .window(let id): screen = WindowList.bounds(of: id).flatMap { Displays.screen(for: Displays.containing($0)) }
        case .windows(_, let display): screen = Displays.screen(for: display)
        case .app: screen = Displays.screen(for: Displays.underPointer())
        }
        countdownCancelled = false
        state = .countdown
        let hud = CountdownHUD(on: screen ?? NSScreen.main)
        defer { hud.close() }
        for remaining in stride(from: seconds, to: 0, by: -1) {
            countdownRemaining = remaining
            hud.show(remaining)
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if countdownCancelled { return false }
            }
        }
        countdownRemaining = 0
        return true
    }

    /// Feeds clicks to the recording as fractions of the captured content.
    private func watchClicks(for target: CaptureTarget, recording: Recording) {
        // The captured content's rectangle in global top-left coordinates, looked up per click
        // because a window can move while it's recorded.
        var appDisplay = CGMainDisplayID()
        if case .app(let pid) = target {
            appDisplay = WindowList.onScreen().first { $0.pid == pid }.map { Displays.containing($0.bounds) } ?? Displays.underPointer()
        }
        let region: () -> CGRect? = {
            switch target {
            case .display(let id): return CGDisplayBounds(id)
            case .area(let area): return area.rect.offsetBy(dx: CGDisplayBounds(area.displayID).minX, dy: CGDisplayBounds(area.displayID).minY)
            case .window(let id): return WindowList.bounds(of: id)
            case .windows(_, let display): return CGDisplayBounds(display)
            case .app: return CGDisplayBounds(appDisplay)
            }
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            guard let region = region(), let primary = NSScreen.screens.first else { return }
            let mouse = NSEvent.mouseLocation
            let point = CGPoint(x: mouse.x, y: primary.frame.maxY - mouse.y)
            guard region.contains(point) else { return }
            recording.addClick(x: (point.x - region.minX) / region.width, y: (point.y - region.minY) / region.height)
        }
    }

    func pause() {
        guard state == .recording, let recording else { return }
        recording.pause()
        elapsedBeforePause = elapsed
        resumedAt = nil
        state = .paused
    }

    func resume() {
        guard state == .paused, let recording else { return }
        recording.resume()
        resumedAt = Date()
        state = .recording
    }

    /// Stops and saves; returns the saved file.
    func stop() async -> URL? {
        guard isActive, let recording else { return nil }
        state = .stopping
        lastError = nil
        self.recording = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        areaBorder?.close()
        areaBorder = nil
        elapsedBeforePause = elapsed
        resumedAt = nil
        defer { state = .idle }
        do {
            let url = try await recording.stop()
            lastSaved = url
            let copy = copyWhenSaved
            copyWhenSaved = false
            if UserDefaults.standard.bool(forKey: Pref.trimAfterRecording) {
                // Trimming waits for the user, so it runs after `stop` has returned the file.
                Task { await self.trim(url, thenCopy: copy) }
            } else {
                finishSaving(url, copy: copy)
            }
            return url
        } catch {
            copyWhenSaved = false
            fail(error.localizedDescription)
            return nil
        }
    }

    private func streamStopped(_ error: Error) async {
        // The user chose "Stop Sharing" in the menu bar, or the display went away: keep what was recorded.
        guard isActive else { return }
        _ = await stop()
    }

    /// Opens the trim window; the trimmed movie replaces the original.
    func trim(_ url: URL, thenCopy copy: Bool = false) async {
        do {
            try await Trimmer.trim(url)
            finishSaving(url, copy: copy)
        } catch {
            fail("Trimming failed: \(error.localizedDescription). The untrimmed recording is kept.")
            finishSaving(url, copy: copy)
        }
    }

    private func finishSaving(_ url: URL, copy: Bool) {
        if copy {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
        }
        Notifier.saved(url, copied: copy)
    }

    func openRecordings() {
        let folder = Pref.saveFolderURL
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    private func fail(_ message: String) {
        lastError = message
        Notifier.failed(message)
    }

    static func uniqueURL(in folder: URL, ext: String) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Cliff Capture \(formatter.string(from: Date()))"
        var url = folder.appendingPathComponent("\(base).\(ext)")
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(number).\(ext)")
            number += 1
        }
        return url
    }
}

enum Notifier {
    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func saved(_ url: URL, copied: Bool) {
        post(title: copied ? "Recording copied" : "Recording saved",
             body: url.lastPathComponent + (copied ? " is on the clipboard." : ""),
             path: url.path)
    }

    static func failed(_ message: String) {
        post(title: "Recording failed", body: message, path: nil)
    }

    private static func post(title: String, body: String, path: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let path { content.userInfo = ["path": path] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

enum Permissions {
    static var hasScreenRecording: Bool { CGPreflightScreenCaptureAccess() }

    static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    static var microphoneDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .denied || status == .restricted
    }

    /// Whether the menu panel should show the permission banner.
    static func needsAttention(microphone: Bool) -> Bool {
        !hasScreenRecording || (microphone && microphoneDenied)
    }

    static func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    static func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @MainActor static var onboarding: NSWindow?

    @MainActor static func showOnboarding() {
        if onboarding == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Cliff Capture"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: OnboardingView())
            window.center()
            onboarding = window
        }
        NSApp.activate(ignoringOtherApps: true)
        onboarding?.makeKeyAndOrderFront(nil)
    }

    @MainActor static func closeOnboarding() {
        onboarding?.close()
    }
}
