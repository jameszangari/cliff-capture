import AVFoundation
import OSLog
import ScreenCaptureKit
import VideoToolbox

// One recording: ScreenCaptureKit streams feeding an AVAssetWriter.
// Every sample callback and every writer call runs on `queue`, so the writer is single-threaded.

enum RecordingError: LocalizedError {
    case noDisplay
    case noWindow
    case noApp
    case noFrames
    case writer(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "The display to record is not available."
        case .noWindow: return "There is no window to record."
        case .noApp: return "The app to record is not running or has no windows."
        case .noFrames: return "No video frames were captured."
        case .writer(let message): return message
        }
    }
}

enum Log {
    static let capture = Logger(subsystem: "local.jameszangari.CliffCapture", category: "capture")
}

// Sendable by confinement: mutable state is only touched on `queue`, apart from setup and `stop()`.
final class Recording: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let url: URL
    /// Called on the main queue when the stream stops on its own, e.g. from the system's "Stop Sharing".
    var onStreamStopped: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "local.jameszangari.CliffCapture.samples", qos: .userInteractive)
    private let options: CaptureOptions
    private let plan: ContentFilters.Plan
    private var stream: SCStream?
    /// Window and app filters only hear their own apps, so system audio comes from a display stream of its own.
    private var audioStream: SCStream?
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let systemInput: AVAssetWriterInput?
    private let micInput: AVAssetWriterInput?
    private let tagsHDRFrames: Bool
    private let size: CGSize

    // Timing, all in host-clock time as ScreenCaptureKit stamps samples.
    private var sessionStart: CMTime?
    private var lastVideoTime = CMTime.negativeInfinity
    private var lastFrameCaptured = CMTime.negativeInfinity
    private var audioEnds: [ObjectIdentifier: CMTime] = [:]
    /// Pauses as host-time intervals; the last one is open while paused.
    private var pauses: [(start: CMTime, end: CMTime?)] = []
    private var finished = false

    // Click highlights, drawn into copies of the captured frames.
    private var clicks: [(x: CGFloat, y: CGFloat, time: CMTime)] = []
    private var lastSource: CVPixelBuffer?
    private var framePool: CVPixelBufferPool?
    private var highlightTimer: DispatchSourceTimer?
    private var drewHighlight = false

    /// A window recorded with its app's other windows: the crop that follows it as it moves.
    private var sourceRect: CGRect?
    private var followTimer: DispatchSourceTimer?
    static let highlightDuration = 0.45

    static func start(options: CaptureOptions, target: CaptureTarget, url: URL) async throws -> Recording {
        let plan = try await ContentFilters.plan(for: target, options: options)
        let recording = try Recording(options: options, plan: plan, url: url)
        try await recording.begin()
        return recording
    }

    private init(options: CaptureOptions, plan: ContentFilters.Plan, url: URL) throws {
        self.options = options
        self.plan = plan
        self.url = url
        let size = Recording.outputSize(points: plan.contentSize, scale: plan.scale, codec: options.codec)
        let writer = try AVAssetWriter(outputURL: url, fileType: options.fileExtension == "mov" ? .mov : .mp4)
        self.writer = writer

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: Recording.videoSettings(options: options, size: size))
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        writer.add(videoInput)
        tagsHDRFrames = options.hdr && options.codec.isProRes

        func audioInput(_ name: String) -> AVAssetWriterInput {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000,
            ])
            input.expectsMediaDataInRealTime = true
            input.metadata = [Recording.trackName(name)]
            writer.add(input)
            return input
        }
        systemInput = options.systemAudio ? audioInput("System Audio") : nil
        micInput = options.microphone ? audioInput("Microphone") : nil
        self.size = size
        super.init()
        guard writer.startWriting() else {
            throw RecordingError.writer(writer.error?.localizedDescription ?? "Could not start writing the movie.")
        }
    }

    private func begin() async throws {
        let ownAudio = options.systemAudio && plan.audioFilter == nil
        let stream = SCStream(filter: plan.filter, configuration: streamConfiguration(capturesAudio: ownAudio), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if ownAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        if options.microphone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }
        self.stream = stream
        do {
            try await stream.startCapture()
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        if options.systemAudio, let audioFilter = plan.audioFilter {
            await startAudioStream(filter: audioFilter)
        }
        if options.clickHighlights {
            startHighlightTimer()
        }
        if plan.follows != nil {
            startFollowing()
        }
    }

    /// Moves the crop with the window. Its size stays as it was when recording started.
    private func startFollowing() {
        guard let follows = plan.follows, let start = plan.sourceRect else { return }
        sourceRect = start
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in
            guard let self, !self.finished, let stream = self.stream, let current = self.sourceRect,
                  let bounds = WindowList.bounds(of: follows.window) else { return }
            let display = follows.display
            let x = min(max(bounds.minX - display.minX, 0), max(0, display.width - current.width))
            let y = min(max(bounds.minY - display.minY, 0), max(0, display.height - current.height))
            let moved = CGRect(x: x, y: y, width: current.width, height: current.height).integral
            guard moved != current else { return }
            self.sourceRect = moved
            let config = self.streamConfiguration(capturesAudio: self.options.systemAudio && self.plan.audioFilter == nil)
            Task { try? await stream.updateConfiguration(config) }
        }
        timer.resume()
        followTimer = timer
    }

    private func startAudioStream(filter: SCContentFilter) async {
        let config = SCStreamConfiguration()
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await stream.startCapture()
            audioStream = stream
        } catch {
            // Losing system audio shouldn't stop the video.
            Log.capture.error("System audio stream failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func streamConfiguration(capturesAudio: Bool) -> SCStreamConfiguration {
        let config: SCStreamConfiguration
        if options.hdr {
            if #available(macOS 26, *) {
                config = SCStreamConfiguration(preset: .captureHDRRecordingPreservedSDRHDR10)
                // The preset's own format keeps HEVC's EDR headroom; ProRes needs its own chroma layout.
                if options.codec.isProRes { config.pixelFormat = options.codec.hdrPixelFormat }
            } else {
                // Setting a color space name here would tone-map away the EDR headroom.
                config = SCStreamConfiguration()
                config.captureDynamicRange = .hdrCanonicalDisplay
                config.pixelFormat = options.codec.hdrPixelFormat
            }
        } else {
            config = SCStreamConfiguration()
            config.pixelFormat = kCVPixelFormatType_32BGRA
        }
        config.width = Int(size.width)
        config.height = Int(size.height)
        if let sourceRect = sourceRect ?? plan.sourceRect {
            config.sourceRect = sourceRect
        }
        if plan.isWindow {
            // A single window keeps its shadow only when the shadow can be transparent.
            config.scalesToFit = true
            config.ignoreShadowsSingleWindow = !options.alpha
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.frameRate))
        config.queueDepth = 8
        config.showsCursor = options.showCursor
        if options.alpha {
            config.backgroundColor = .clear
        }
        config.capturesAudio = capturesAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        config.captureMicrophone = options.microphone
        if let microphoneID = options.microphoneID {
            config.microphoneCaptureDeviceID = microphoneID
        }
        return config
    }

    // MARK: - Writer settings

    private static func outputSize(points: CGSize, scale: CGFloat, codec: Codec) -> CGSize {
        var width = points.width * scale
        var height = points.height * scale
        // H.264 hardware encoding tops out at 4096 x 2304, so larger captures are scaled down to fit.
        if codec == .h264 {
            let fit = min(1, 4096 / width, 2304 / height)
            width *= fit
            height *= fit
        }
        // 4:2:0 encoders need even dimensions.
        return CGSize(width: max(2, Int(width) & ~1), height: max(2, Int(height) & ~1))
    }

    private static func videoSettings(options: CaptureOptions, size: CGSize) -> [String: Any] {
        var settings: [String: Any] = [
            AVVideoCodecKey: options.codec.writerType(alpha: options.alpha),
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]
        if let bitsPerPixel = options.codec.bitsPerPixel {
            let fps = Double(options.frameRate)
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: Int(size.width * size.height * bitsPerPixel * fps),
                AVVideoExpectedSourceFrameRateKey: options.frameRate,
                AVVideoMaxKeyFrameIntervalKey: options.frameRate * 2,
            ]
            if options.codec == .hevc && options.hdr {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
                compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] = kVTHDRMetadataInsertionMode_Auto as String
            }
            settings[AVVideoCompressionPropertiesKey] = compression
        }
        if options.hdr && options.codec.isProRes {
            // AVAssetWriter refuses color properties for ProRes's high-bit-depth formats; frames are tagged instead.
        } else if options.hdr {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        } else {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        }
        return settings
    }

    private static func trackName(_ name: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeUserDataTrackName
        item.value = name as NSString
        return item
    }

    // MARK: - Pause

    static var hostNow: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    func pause() {
        let now = Recording.hostNow
        queue.async {
            guard self.pauses.last.map({ $0.end != nil }) ?? true else { return }
            self.pauses.append((now, nil))
        }
    }

    func resume() {
        let now = Recording.hostNow
        queue.async {
            guard let last = self.pauses.indices.last, self.pauses[last].end == nil else { return }
            self.pauses[last].end = now
        }
    }

    /// Maps a capture time onto the movie's timeline, or nil when it falls inside a pause.
    private func mediaTime(_ time: CMTime) -> CMTime? {
        var offset = CMTime.zero
        for pause in pauses where pause.start <= time {
            guard let end = pause.end, time >= end else { return nil }
            offset = offset + (end - pause.start)
        }
        return time - offset
    }

    // MARK: - Click highlights

    /// Marks a click at a point in the captured content, as fractions of its width and height from the top left.
    func addClick(x: CGFloat, y: CGFloat) {
        let now = Recording.hostNow
        queue.async {
            self.clicks.append((x, y, now))
        }
    }

    /// Captured frames only arrive when the screen changes, so while a highlight is animating
    /// the last frame is re-sent with the highlight drawn on it.
    private func startHighlightTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = 1.0 / Double(options.frameRate)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.finished, let source = self.lastSource else { return }
            let now = Recording.hostNow
            guard self.drewHighlight || self.hasActiveClicks(at: now),
                  (now - self.lastFrameCaptured).seconds >= interval * 0.9 else { return }
            self.write(source, captured: now)
        }
        timer.resume()
        highlightTimer = timer
    }

    private func hasActiveClicks(at time: CMTime) -> Bool {
        clicks.contains { (time - $0.time).seconds < Recording.highlightDuration }
    }

    /// A copy of the frame with the active highlights drawn on it, or nil when there are none.
    private func highlighted(_ source: CVPixelBuffer, at time: CMTime) -> CVPixelBuffer? {
        clicks.removeAll { (time - $0.time).seconds >= Recording.highlightDuration }
        let active = clicks.filter { time >= $0.time }
        guard !active.isEmpty, CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        if framePool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &framePool)
        }
        var copy: CVPixelBuffer?
        guard let framePool, CVPixelBufferPoolCreatePixelBuffer(nil, framePool, &copy) == kCVReturnSuccess, let copy,
              CVPixelBufferGetWidth(copy) == width, CVPixelBufferGetHeight(copy) == height else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(copy) else { return nil }
        let fromRow = CVPixelBufferGetBytesPerRow(source)
        let toRow = CVPixelBufferGetBytesPerRow(copy)
        for row in 0..<height {
            memcpy(to + row * toRow, from + row * fromRow, min(fromRow, toRow))
        }
        guard let context = CGContext(data: to, width: width, height: height, bitsPerComponent: 8, bytesPerRow: toRow,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let points = CGFloat(width) / plan.contentSize.width
        for click in active {
            let progress = CGFloat((time - click.time).seconds / Recording.highlightDuration)
            let radius = (16 + 20 * progress) * points
            let center = CGPoint(x: click.x * CGFloat(width), y: (1 - click.y) * CGFloat(height))
            let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let alpha = 1 - progress
            context.setFillColor(CGColor(srgbRed: 1, green: 0.8, blue: 0.1, alpha: 0.3 * alpha))
            context.fillEllipse(in: circle)
            context.setStrokeColor(CGColor(srgbRed: 1, green: 0.75, blue: 0, alpha: 0.95 * alpha))
            context.setLineWidth(3 * points)
            context.strokeEllipse(in: circle)
        }
        return copy
    }

    // MARK: - Samples

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !finished, sampleBuffer.isValid, writer.status == .writing else { return }
        switch type {
        case .screen: appendVideo(sampleBuffer)
        case .audio: appendAudio(sampleBuffer, to: systemInput)
        case .microphone: appendAudio(sampleBuffer, to: micInput)
        @unknown default: break
        }
    }

    private func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        // ScreenCaptureKit also sends idle and blank frames; only complete frames carry new pixels.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        if options.clickHighlights {
            lastSource = pixelBuffer
        }
        write(pixelBuffer, captured: sampleBuffer.presentationTimeStamp)
    }

    private func write(_ source: CVPixelBuffer, captured: CMTime) {
        guard let time = mediaTime(captured) else { return }
        if sessionStart == nil {
            sessionStart = captured
            writer.startSession(atSourceTime: captured)
        }
        guard time > lastVideoTime, videoInput.isReadyForMoreMediaData else { return }
        let decorated = options.clickHighlights ? highlighted(source, at: captured) : nil
        let pixelBuffer = decorated ?? source
        if tagsHDRFrames {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        if adaptor.append(pixelBuffer, withPresentationTime: time) {
            lastVideoTime = time
            lastFrameCaptured = captured
            // One more plain frame is needed after a highlight fades, or the last ring stays on a still screen.
            drewHighlight = decorated != nil
        }
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        guard let input, let sessionStart, input.isReadyForMoreMediaData else { return }
        let captured = sampleBuffer.presentationTimeStamp
        guard captured >= sessionStart, var time = mediaTime(captured) else { return }
        let track = ObjectIdentifier(input)
        if let end = audioEnds[track] {
            // The writer lays audio end to end anyway; after a pause, butt the next buffer against the
            // track's end so timestamps never run backwards.
            if time < end { time = end }
        } else if time > sessionStart, let format = sampleBuffer.formatDescription,
                  let silence = Silence.buffer(matching: format, duration: time - sessionStart, at: sessionStart),
                  input.append(silence) {
            // Audio starts a little after the video (a microphone can take a few hundred milliseconds),
            // so the gap is filled with silence and every track starts at the same time. Players that
            // ignore edit lists would otherwise shift the audio early.
            audioEnds[track] = time
        }
        guard let buffer = time == captured ? sampleBuffer : retimed(sampleBuffer, to: time) else { return }
        if input.append(buffer) {
            audioEnds[track] = time + sampleBuffer.duration
        }
    }

    private func retimed(_ sampleBuffer: CMSampleBuffer, to time: CMTime) -> CMSampleBuffer? {
        guard var timings = try? sampleBuffer.sampleTimingInfos(), !timings.isEmpty else { return nil }
        let shift = time - sampleBuffer.presentationTimeStamp
        for index in timings.indices {
            timings[index].presentationTimeStamp = timings[index].presentationTimeStamp + shift
            if timings[index].decodeTimeStamp.isNumeric {
                timings[index].decodeTimeStamp = timings[index].decodeTimeStamp + shift
            }
        }
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timings.count, sampleTimingArray: &timings, sampleBufferOut: &copy)
        return status == noErr ? copy : nil
    }

    // MARK: - Stop

    /// Stops capture and finishes the movie. Returns the file once it is complete.
    func stop() async throws -> URL {
        let stoppedAt = Recording.hostNow
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        if let audioStream {
            self.audioStream = nil
            try? await audioStream.stopCapture()
        }
        let endTime: CMTime? = await withCheckedContinuation { continuation in
            queue.async {
                self.finished = true
                self.highlightTimer?.cancel()
                self.highlightTimer = nil
                self.followTimer?.cancel()
                self.followTimer = nil
                self.lastSource = nil
                guard self.sessionStart != nil else { return continuation.resume(returning: nil) }
                // Stopping while paused ends the movie where the pause began.
                let openPause = self.pauses.last.flatMap { $0.end == nil ? $0.start : nil }
                let end = self.mediaTime(openPause ?? stoppedAt) ?? self.lastVideoTime
                continuation.resume(returning: max(end, self.lastVideoTime))
            }
        }
        guard let endTime else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw RecordingError.noFrames
        }
        // Ending the session after the last frame holds that frame, so a still screen keeps its length.
        writer.endSession(atSourceTime: endTime)
        videoInput.markAsFinished()
        systemInput?.markAsFinished()
        micInput?.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw RecordingError.writer(writer.error?.localizedDescription ?? "The movie could not be finished.")
        }
        return url
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stream === self.stream else { return }
        DispatchQueue.main.async {
            self.onStreamStopped?(error)
        }
    }
}

/// Builds a buffer of silence in the same format as a real audio buffer from the same source.
enum Silence {
    static func buffer(matching format: CMFormatDescription, duration: CMTime, at time: CMTime) -> CMSampleBuffer? {
        let audioFormat = AVAudioFormat(cmAudioFormatDescription: format)
        let frames = AVAudioFrameCount((duration.seconds * audioFormat.sampleRate).rounded())
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        for buffer in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(audioFormat.sampleRate)),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                                   refcon: nil, formatDescription: format, sampleCount: CMItemCount(frames),
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                                   sampleSizeArray: nil, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer,
              CMSampleBufferSetDataBufferFromAudioBufferList(sampleBuffer, blockBufferAllocator: kCFAllocatorDefault,
                                                            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
                                                            bufferList: pcm.mutableAudioBufferList) == noErr
        else { return nil }
        return sampleBuffer
    }
}

enum ContentFilters {
    static let dockBundleID = "com.apple.dock"

    /// What to give ScreenCaptureKit for one target.
    struct Plan {
        var filter: SCContentFilter
        /// Size of the captured content in points, and pixels per point.
        var contentSize: CGSize
        var scale: CGFloat
        var sourceRect: CGRect?
        var isWindow = false
        /// A separate display filter for system audio, when the video filter would only hear some apps.
        var audioFilter: SCContentFilter?
        /// The window a cropped display capture follows, and its display's frame in global points.
        var follows: (window: CGWindowID, display: CGRect)?
    }

    @MainActor static func plan(for target: CaptureTarget, options: CaptureOptions) async throws -> Plan {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        switch target {
        case .display(let id):
            let filter = try display(id, options: options, content: content)
            let info = SCShareableContent.info(for: filter)
            return Plan(filter: filter, contentSize: info.contentRect.size, scale: CGFloat(info.pointPixelScale))
        case .area(let area):
            let filter = try display(area.displayID, options: options, content: content)
            let info = SCShareableContent.info(for: filter)
            let bounds = CGRect(origin: .zero, size: info.contentRect.size)
            let rect = area.rect.intersection(bounds).integral
            guard rect.width >= 2, rect.height >= 2 else { throw RecordingError.noDisplay }
            return Plan(filter: filter, contentSize: rect.size, scale: CGFloat(info.pointPixelScale), sourceRect: rect)
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw RecordingError.noWindow }
            // The window with its app's other windows on top of it (Ableton Live's Video window, plugin windows,
            // popups), cropped from the display. A see-through recording needs the window on its own.
            if !options.alpha, let app = window.owningApplication,
               let display = content.displays.first(where: { $0.displayID == Displays.containing(window.frame) }) {
                let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                filter.includeMenuBar = false
                let info = SCShareableContent.info(for: filter)
                let rect = window.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                    .intersection(CGRect(origin: .zero, size: info.contentRect.size)).integral
                if rect.width >= 2, rect.height >= 2 {
                    let audio = try? self.display(display.displayID, options: options, content: content)
                    return Plan(filter: filter, contentSize: rect.size, scale: CGFloat(info.pointPixelScale), sourceRect: rect,
                                audioFilter: audio, follows: (id, display.frame))
                }
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let info = SCShareableContent.info(for: filter)
            let audio = try? display(Displays.containing(window.frame), options: options, content: content)
            return Plan(filter: filter, contentSize: info.contentRect.size, scale: CGFloat(info.pointPixelScale),
                        isWindow: true, audioFilter: audio)
        case .windows(let ids, let displayID):
            let chosen = content.windows.filter { ids.contains($0.windowID) }
            guard !chosen.isEmpty else { throw RecordingError.noWindow }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw RecordingError.noDisplay
            }
            // Only the chosen windows are drawn, over the wallpaper and Dock unless those are hidden.
            let background = content.windows.filter { window in
                guard window.owningApplication?.bundleIdentifier == dockBundleID else { return false }
                return isWallpaper(window) ? !options.hideWallpaper : !options.hideDock
            }
            let filter = SCContentFilter(display: display, including: background + chosen)
            filter.includeMenuBar = !options.hideMenuBar
            let info = SCShareableContent.info(for: filter)
            let audio = try? self.display(display.displayID, options: options, content: content)
            return Plan(filter: filter, contentSize: info.contentRect.size, scale: CGFloat(info.pointPixelScale), audioFilter: audio)
        case .app(let pid):
            guard let app = content.applications.first(where: { $0.processID == pid }) else { throw RecordingError.noApp }
            // Record the display showing the app's frontmost window.
            let front = WindowList.onScreen().first { $0.pid == pid }
            let displayID = front.map { Displays.containing($0.bounds) } ?? Displays.underPointer()
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw RecordingError.noDisplay
            }
            // An app filter renders on black unless the Dock, which owns the wallpaper, is part of it.
            var apps = [app]
            var excepted: [SCWindow] = []
            if !options.hideDock || !options.hideWallpaper,
               let dock = content.applications.first(where: { $0.bundleIdentifier == dockBundleID }) {
                apps.append(dock)
                excepted = content.windows.filter { window in
                    guard window.owningApplication?.bundleIdentifier == dockBundleID else { return false }
                    return isWallpaper(window) ? options.hideWallpaper : options.hideDock
                }
            }
            let filter = SCContentFilter(display: display, including: apps, exceptingWindows: excepted)
            filter.includeMenuBar = !options.hideMenuBar
            let info = SCShareableContent.info(for: filter)
            let audio = try? self.display(displayID, options: options, content: content)
            return Plan(filter: filter, contentSize: info.contentRect.size, scale: CGFloat(info.pointPixelScale), audioFilter: audio)
        }
    }

    /// A filter for one display that leaves out this app, plus the Dock and wallpaper when asked to.
    /// Excluding applications rather than windows also hides windows they open later, such as a HUD.
    static func display(_ displayID: CGDirectDisplayID, options: CaptureOptions, content: SCShareableContent) throws -> SCContentFilter {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw RecordingError.noDisplay
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        var excluded = content.applications.filter { $0.processID == pid }
        // The Dock process owns both the Dock and the wallpaper; keep whichever is still wanted.
        let dockWindows = content.windows.filter { $0.owningApplication?.bundleIdentifier == dockBundleID }
        let keptDockWindows = dockWindows.filter { isWallpaper($0) ? !options.hideWallpaper : !options.hideDock }
        let hidesDockWindows = options.hideDock || options.hideWallpaper
        let filter: SCContentFilter
        if !excluded.isEmpty {
            var excepted: [SCWindow] = []
            if hidesDockWindows, let dock = content.applications.first(where: { $0.bundleIdentifier == dockBundleID }) {
                excluded.append(dock)
                excepted = keptDockWindows
            }
            filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: excepted)
        } else {
            // This app is not listed (no windows yet); fall back to excluding windows one by one.
            var windows = content.windows.filter { $0.owningApplication?.processID == pid }
            if hidesDockWindows {
                let kept = Set(keptDockWindows.map(\.windowID))
                windows += dockWindows.filter { !kept.contains($0.windowID) }
            }
            filter = SCContentFilter(display: display, excludingWindows: windows)
        }
        filter.includeMenuBar = !options.hideMenuBar
        return filter
    }

    static func isWallpaper(_ window: SCWindow) -> Bool {
        let title = window.title ?? ""
        // macOS 26 adds a "Backstop" layer behind the wallpaper.
        return title.hasPrefix("Wallpaper-") || title.contains("Backstop")
    }
}
