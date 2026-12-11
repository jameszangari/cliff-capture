import AVKit
import AppKit

// Windows shown around a recording: the area selector, the border around a recorded area, the
// countdown, and the trim window. They all belong to this app, so none of them is ever recorded.

/// Full-screen overlays to drag out an area. Escape cancels.
@MainActor
enum AreaSelector {
    private static var windows: [NSWindow] = []
    private static var continuation: CheckedContinuation<Area?, Never>?

    static func choose() async -> Area? {
        finish(nil)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            NSApp.activate(ignoringOtherApps: true)
            for screen in NSScreen.screens {
                let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.level = .screenSaver
                window.isOpaque = false
                window.backgroundColor = .clear
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                window.contentView = SelectionView(screen: screen)
                window.setFrame(screen.frame, display: true)
                window.makeKeyAndOrderFront(nil)
                windows.append(window)
            }
            NSCursor.crosshair.push()
        }
    }

    static func finish(_ area: Area?) {
        guard let continuation else { return }
        self.continuation = nil
        NSCursor.pop()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        continuation.resume(returning: area)
    }

    final class OverlayWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    final class SelectionView: NSView {
        let screen: NSScreen
        var start: NSPoint?
        var current: NSPoint?

        init(screen: NSScreen) {
            self.screen = screen
            super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
        }

        required init?(coder: NSCoder) { fatalError() }

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }

        var selection: NSRect? {
            guard let start, let current else { return nil }
            return NSRect(x: min(start.x, current.x), y: min(start.y, current.y),
                          width: abs(start.x - current.x), height: abs(start.y - current.y)).integral
        }

        override func mouseDown(with event: NSEvent) {
            start = convert(event.locationInWindow, from: nil)
            current = start
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            current = convert(event.locationInWindow, from: nil)
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            current = convert(event.locationInWindow, from: nil)
            guard let selection, selection.width >= 16, selection.height >= 16 else {
                start = nil
                needsDisplay = true
                return
            }
            // Views have a bottom-left origin; ScreenCaptureKit's source rect has a top-left one.
            let rect = CGRect(x: selection.minX, y: bounds.height - selection.maxY, width: selection.width, height: selection.height)
            AreaSelector.finish(Area(displayID: Displays.id(of: screen), rect: rect))
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { AreaSelector.finish(nil) }  // Escape
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.35).setFill()
            bounds.fill()
            guard let selection else {
                drawHint("Drag to choose the area to record. Press Escape to cancel.", at: NSPoint(x: bounds.midX, y: bounds.midY))
                return
            }
            NSColor.clear.setFill()
            selection.fill(using: .copy)
            NSColor.white.setStroke()
            let border = NSBezierPath(rect: selection.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1
            border.stroke()
            drawHint("\(Int(selection.width)) × \(Int(selection.height))", at: NSPoint(x: selection.midX, y: selection.minY - 18))
        }

        private func drawHint(_ text: String, at point: NSPoint) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let string = NSAttributedString(string: text, attributes: attributes)
            let size = string.size()
            let box = NSRect(x: point.x - size.width / 2 - 8, y: point.y - size.height / 2 - 4, width: size.width + 16, height: size.height + 8)
            NSColor.black.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            string.draw(at: NSPoint(x: box.minX + 8, y: box.minY + 4))
        }
    }
}

/// A thin frame drawn just outside a recorded area, so you can see what's being recorded.
@MainActor
final class AreaBorder {
    private let window: NSWindow
    private static let width: CGFloat = 2

    init(around frame: CGRect) {
        let outer = frame.insetBy(dx: -AreaBorder.width, dy: -AreaBorder.width)
        window = NSWindow(contentRect: outer, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.contentView = BorderView(frame: NSRect(origin: .zero, size: outer.size))
        window.orderFrontRegardless()
    }

    func close() { window.orderOut(nil) }

    private final class BorderView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(rect: bounds.insetBy(dx: AreaBorder.width / 2, dy: AreaBorder.width / 2))
            path.lineWidth = AreaBorder.width
            path.setLineDash([6, 4], count: 2, phase: 0)
            NSColor.systemRed.setStroke()
            path.stroke()
        }
    }
}

/// Big numbers in the middle of the display before recording starts.
@MainActor
final class CountdownHUD {
    private let window: NSWindow
    private let label = NSTextField(labelWithString: "")

    init(on screen: NSScreen?) {
        let size = NSSize(width: 160, height: 160)
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        window = NSWindow(contentRect: NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 32
        label.font = .monospacedDigitSystemFont(ofSize: 88, weight: .semibold)
        label.alignment = .center
        label.textColor = .white
        label.frame = NSRect(x: 0, y: 24, width: size.width, height: 110)
        background.addSubview(label)
        window.contentView = background
    }

    func show(_ number: Int) {
        label.stringValue = "\(number)"
        window.orderFrontRegardless()
    }

    func close() { window.orderOut(nil) }
}

/// Lets the user trim a finished recording with AVKit's trim controls, then replaces the file.
@MainActor
enum Trimmer {
    enum TrimError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The recording can't be trimmed." }
    }

    private static var window: NSWindow?

    /// Returns once the user has trimmed or cancelled.
    static func trim(_ url: URL) async throws {
        window?.close()
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        let playerView = AVPlayerView()
        playerView.player = player
        playerView.controlsStyle = .inline

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Trim — \(url.lastPathComponent)"
        window.isReleasedWhenClosed = false
        window.contentView = playerView
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer {
            player.pause()
            window.close()
            self.window = nil
        }

        // The trim controls can only start once the item is ready to play.
        for _ in 0..<50 where !playerView.canBeginTrimming {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard playerView.canBeginTrimming else { throw TrimError.unavailable }
        var closeObserver: NSObjectProtocol?
        let result = await withCheckedContinuation { continuation in
            var finished = false
            let finish = { (result: AVPlayerViewTrimResult) in
                guard !finished else { return }
                finished = true
                continuation.resume(returning: result)
            }
            // Closing the window counts as Cancel; the trim controls would otherwise never answer.
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                finish(.cancelButton)
            }
            playerView.beginTrimming { finish($0) }
        }
        closeObserver.map(NotificationCenter.default.removeObserver)
        guard result == .okButton else { return }

        let start = item.reversePlaybackEndTime.isNumeric ? item.reversePlaybackEndTime : .zero
        let end = item.forwardPlaybackEndTime.isNumeric ? item.forwardPlaybackEndTime : duration
        guard start > .zero || end < duration else { return }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { throw TrimError.unavailable }
        export.timeRange = CMTimeRange(start: start, end: end)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".trimming-\(UUID().uuidString).\(url.pathExtension)")
        do {
            try await export.export(to: temporary, as: url.pathExtension == "mov" ? .mov : .mp4)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
