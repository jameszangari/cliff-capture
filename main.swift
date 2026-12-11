import AppKit
import Combine
import SwiftUI
import UserNotifications

// Menu bar app (LSUIElement, no Dock icon). Everything it shows is excluded from recordings.

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private var panel: MenuPanel!
    private var stateObserver: AnyCancellable?
    static weak var shared: AppDelegate?

    func applicationWillFinishLaunching(_ notification: Notification) {
        Pref.register()
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // macOS remembers a hidden status item across launches; the icon is only ever hidden while recording.
        statusItem.isVisible = true
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        panel = MenuPanel(rootView: MenuView(close: { [weak self] in self?.panel.close() }))
        panel.anchor = { [weak self] in self?.iconFrame }
        stateObserver = Recorder.shared.$state.receive(on: RunLoop.main).sink { [weak self] state in self?.updateIcon(state) }

        Hotkey.action = {
            Task { @MainActor in await Recorder.shared.toggle() }
        }
        if !Hotkey.register(Shortcut.saved) {
            Notifier.failed("The shortcut \(Shortcut.saved.label) is in use by another app. Choose another in the Cliff Capture menu.")
        }
        CommandServer.listen()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            Task { @MainActor in Recorder.shared.lastFrontApp = app }
        }
        UNUserNotificationCenter.current().delegate = self
        Notifier.requestAuthorization()
        if !Permissions.hasScreenRecording {
            Permissions.showOnboarding()
        }
        Updater.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Finish the movie before quitting so the file is playable.
        guard Recorder.shared.isActive else { return .terminateNow }
        Task { @MainActor in
            _ = await Recorder.shared.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusItem.isVisible = true
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: string) else { return }
        CommandServer.handle(url: url)
    }

    @objc private func togglePanel() {
        if panel.isVisible || panel.closedRecently {
            panel.close()
        } else {
            panel.show()
        }
    }

    /// Opens or closes the panel. It opens under the icon if that's showing, otherwise at the top right
    /// of the screen with the pointer.
    func showMenu() {
        if panel.isVisible { panel.close() } else { panel.show() }
    }

    /// The icon's frame on screen, or nil when it's hidden or macOS reports a frame on no screen.
    private var iconFrame: NSRect? {
        guard statusItem.isVisible, let button = statusItem.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return NSScreen.screens.contains { $0.frame.intersects(frame) } ? frame : nil
    }

    private func updateIcon(_ state: Recorder.State) {
        let symbol: String
        switch state {
        case .idle: symbol = "record.circle"
        case .starting, .stopping, .countdown: symbol = "ellipsis.circle"
        case .recording: symbol = "stop.circle.fill"
        case .paused: symbol = "pause.circle.fill"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Cliff Capture")
        image?.isTemplate = true
        statusItem.button?.image = image
        // Menu bar icons are drawn by macOS rather than this app, so excluding the app from the
        // capture does not hide this one. Removing it while recording is the only way to keep it out.
        let recording = state != .idle
        statusItem.isVisible = !(recording && UserDefaults.standard.bool(forKey: Pref.hideIconWhileRecording))
    }

    static func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: - Notifications

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        completionHandler()
    }
}

/// The menu bar panel. NSPopover anchored to the status item can land off screen on recent macOS,
/// where the menu bar is drawn by another process, so this panel places itself and stays on screen.
final class MenuPanel: NSPanel, NSWindowDelegate {
    var anchor: () -> NSRect? = { nil }
    private var clickMonitor: Any?
    private var closedAt = Date.distantPast
    private var placing = false

    var closedRecently: Bool { Date().timeIntervalSince(closedAt) < 0.25 }

    init<Content: View>(rootView: Content) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        delegate = self
        let hosting = NSHostingController(rootView: rootView
            .background(VisualEffect())
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12))))
        hosting.sizingOptions = [.preferredContentSize]
        contentViewController = hosting
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { close() }

    func show() {
        Preview.shared.isShown = true
        Preview.shared.refresh()
        setContentSize(contentViewController?.view.fittingSize ?? frame.size)
        place()
        makeKeyAndOrderFront(nil)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
    }

    override func close() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        if isVisible { closedAt = Date() }
        Preview.shared.isShown = false
        Task { await Preview.shared.stopLive() }
        super.close()
    }

    /// Puts the panel under the icon, kept inside the screen's visible area below the menu bar.
    private func place() {
        placing = true
        defer { placing = false }
        let icon = anchor()
        let screen = icon.flatMap { icon in NSScreen.screens.first { $0.frame.intersects(icon) } }
            ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = frame.size
        let top = min(icon.map { $0.minY - 6 } ?? visible.maxY - 6, visible.maxY - 6)
        let centerX = icon?.midX ?? visible.maxX - 8 - size.width / 2
        let x = min(max(centerX - size.width / 2, visible.minX + 8), visible.maxX - 8 - size.width)
        let y = max(top - size.height, visible.minY + 8)
        setFrameOrigin(NSPoint(x: x, y: y))
    }

    func windowDidResize(_ notification: Notification) {
        // The panel resizes when its content changes; keep its top edge under the icon.
        if isVisible && !placing { place() }
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
