import CoreImage
import ScreenCaptureKit
import SwiftUI

/// The thumbnail of what will be recorded, shown in the menu panel. It uses the same filter as a
/// recording, so it leaves out the same things. Live mode streams it at 15 fps until stopped.
@MainActor
final class Preview: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    static let shared = Preview()

    @Published private(set) var image: CGImage?
    @Published private(set) var isLive = false
    /// Whether the menu panel is showing; the preview does no work while it isn't.
    var isShown = false

    private var stream: SCStream?
    private var filter: SCContentFilter?
    private var configuration: SCStreamConfiguration?
    private var refreshTask: Task<Void, Never>?
    private let queue = DispatchQueue(label: "local.jameszangari.CliffCapture.preview", qos: .userInteractive)
    private nonisolated let context = CIContext()
    private static let width = 640

    /// Takes a new still of the current target, or retargets the live stream.
    func refresh() {
        guard isShown else { return }
        refreshTask?.cancel()
        refreshTask = Task {
            let options = CaptureOptions.current()
            guard Permissions.hasScreenRecording,
                  let target = try? Recorder.shared.currentTarget(options),
                  let plan = try? await ContentFilters.plan(for: target, options: options) else {
                guard !Task.isCancelled else { return }
                image = nil
                filter = nil
                await stopLive()
                return
            }
            guard !Task.isCancelled else { return }
            let configuration = Self.configuration(plan: plan, options: options)
            filter = plan.filter
            self.configuration = configuration
            if let stream {
                try? await stream.updateContentFilter(plan.filter)
                try? await stream.updateConfiguration(configuration)
            } else if let still = try? await SCScreenshotManager.captureImage(contentFilter: plan.filter, configuration: configuration),
                      !Task.isCancelled {
                image = still
            }
        }
    }

    func startLive() async {
        guard stream == nil, let filter, let configuration else { return }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            self.stream = stream
            isLive = true
        } catch {
            Log.capture.error("Preview failed to start: \(error.localizedDescription)")
        }
    }

    func stopLive() async {
        // Detach first so a second caller doesn't stop the same stream again.
        let running = stream
        stream = nil
        isLive = false
        try? await running?.stopCapture()
    }

    private static func configuration(plan: ContentFilters.Plan, options: CaptureOptions) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let size = plan.sourceRect?.size ?? plan.contentSize
        config.width = width
        config.height = max(2, Int((CGFloat(width) * size.height / max(size.width, 1)).rounded()))
        if let sourceRect = plan.sourceRect {
            config.sourceRect = sourceRect
        }
        if plan.isWindow {
            config.scalesToFit = true
            config.ignoreShadowsSingleWindow = !options.alpha
        }
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.showsCursor = options.showCursor
        config.capturesAudio = false
        return config
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = (attachments[.status] as? Int).flatMap(SCFrameStatus.init), status == .complete,
              let pixels = sampleBuffer.imageBuffer else { return }
        let ciImage = CIImage(cvPixelBuffer: pixels)
        guard let image = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        Task { @MainActor in
            if self.isLive { self.image = image }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.stream = nil
            self.isLive = false
        }
    }
}
