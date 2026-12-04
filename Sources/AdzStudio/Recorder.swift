import AppKit
import AVFoundation
import ScreenCaptureKit

enum CaptureTarget {
    case display(SCDisplay)
    case window(SCWindow)
}

struct CaptureOptions {
    var microphone = false
    var systemAudio = false
    /// A running camera to record beside the screen (nil = no camera).
    var camera: CameraCapture?
    /// Note keyboard shortcuts pressed while recording.
    var keys = false
}

enum RecorderError: LocalizedError {
    case noFrames
    case writer(String)

    var errorDescription: String? {
        switch self {
        case .noFrames:
            return "No video frames were captured. Check that Adz Studio is allowed under System Settings › Privacy & Security › Screen & System Audio Recording."
        case .writer(let m):
            return "The recording could not be saved: \(m)"
        }
    }
}

/// Captures a display or window without the system cursor, writes it to a
/// movie file, and records pointer movement alongside it.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "adzstudio.capture", qos: .userInitiated)
    private var stream: SCStream?
    /// The display being recorded (nil when recording one window).
    private var displayID: CGDirectDisplayID?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?
    private var sessionStart: CMTime?
    // Camera, written to its own file on the same clock as the screen.
    private var camera: CameraCapture?
    private var camWriter: AVAssetWriter?
    private var camInput: AVAssetWriterInput?
    private var camStarted = false
    private let tracker = CursorTracker()
    private var dir: URL?
    private var pixelWidth = 0
    private var pixelHeight = 0
    private var pixelScale = 2.0
    private var startedAt = Date()
    // Pausing: frames are dropped while paused and later ones are shifted back so the video has no gap.
    private var paused = false
    private var pauseStart = CMTime.zero
    private var pausedTotal = CMTime.zero
    private var pauseIntervals: [(start: Double, end: Double)] = []
    private(set) var isPaused = false

    var onStreamError: ((Error) -> Void)?

    @MainActor
    func start(
        target: CaptureTarget, options: CaptureOptions, content: SCShareableContent, dir: URL,
        region: CGRect? = nil
    ) async throws {
        self.dir = dir
        let filter: SCContentFilter
        let rect: CGRect
        var windowID: CGWindowID?
        switch target {
        case .display(let d):
            // Leave this app's own windows (the recording bar, the red outline, the editor) out of
            // the video. Ask for a fresh list now: one fetched earlier may not include this app,
            // and then nothing would be left out.
            let fresh = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let pool = fresh ?? content
            let display = fresh?.displays.first { $0.displayID == d.displayID } ?? d
            filter = Self.filterHidingThisApp(display: display, content: pool)
            displayID = display.displayID
            rect = display.frame
        case .window(let w):
            filter = SCContentFilter(desktopIndependentWindow: w)
            rect = w.frame
            windowID = w.windowID
        }

        let scale = max(1.0, Double(filter.pointPixelScale))
        var size = filter.contentRect.size
        if size.width < 1 || size.height < 1 { size = rect.size }
        var trackedRect = rect
        if let region, windowID == nil {
            // Record only part of the display. `region` is in the display's own coordinates.
            size = region.size
            trackedRect = region.offsetBy(dx: rect.minX, dy: rect.minY)
        }
        pixelScale = scale
        pixelWidth = evenInt(Double(size.width) * scale)
        pixelHeight = evenInt(Double(size.height) * scale)

        let cfg = SCStreamConfiguration()
        cfg.width = pixelWidth
        cfg.height = pixelHeight
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.queueDepth = 6
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.capturesAudio = options.systemAudio
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.captureMicrophone = options.microphone
        if windowID != nil { cfg.ignoreShadowsSingleWindow = true }
        if let region, windowID == nil { cfg.sourceRect = region }

        let url = ProjectStore.movieURL(dir)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Write a playable index every 2 seconds, so a recording survives a crash or Force Quit
        // (losing at most the last 2 seconds) instead of being left unreadable.
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

        let pixels = Double(pixelWidth * pixelHeight)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: pixelWidth,
            AVVideoHeightKey: pixelHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(max(8_000_000, pixels * 4.5)),
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalDurationKey: 1.0,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true
        guard writer.canAdd(vIn) else { throw RecorderError.writer("video settings not supported") }
        writer.add(vIn)
        videoInput = vIn

        func audioInput(channels: Int) -> AVAssetWriterInput? {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? 96_000 : 160_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            return input
        }
        if options.systemAudio { systemInput = audioInput(channels: 2) }
        if options.microphone { micInput = audioInput(channels: 1) }

        guard writer.startWriting() else {
            throw RecorderError.writer(writer.error?.localizedDescription ?? "could not start")
        }
        self.writer = writer

        if let cam = options.camera {
            // The camera goes to its own file, so it can be placed, shaped or hidden later.
            let camURL = dir.appendingPathComponent("camera.mov")
            try? FileManager.default.removeItem(at: camURL)
            let cw = try AVAssetWriter(outputURL: camURL, fileType: .mov)
            cw.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
            let ci = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: Int(cam.size.width), AVVideoHeightKey: Int(cam.size.height),
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000] as [String: Any],
            ])
            ci.expectsMediaDataInRealTime = true
            if cw.canAdd(ci), (cw.add(ci), cw.startWriting()).1 {
                camWriter = cw
                camInput = ci
                camera = cam
                cam.onFrame = { [weak self] sb in
                    guard let self else { return }
                    self.queue.async { self.appendCamera(sb) }
                }
            }
        }

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if options.systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        if options.microphone { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        self.stream = stream
        startedAt = Date()
        do {
            try await stream.startCapture()
        } catch {
            writer.cancelWriting()
            self.stream = nil
            throw error
        }
        tracker.start(rect: trackedRect, windowID: windowID, keys: options.keys)
    }

    private static func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// A whole-display filter that leaves out every window of this app, including ones it opens later.
    static func filterHidingThisApp(display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        let pid = ProcessInfo.processInfo.processIdentifier
        let own = content.applications.filter {
            $0.processID == pid || $0.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        if !own.isEmpty {
            return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        }
        // Not listed as an app: leave out its windows one by one instead.
        let windows = content.windows.filter { $0.owningApplication?.processID == pid }
        return SCContentFilter(display: display, excludingWindows: windows)
    }

    /// Checks again once recording is under way (new windows may have appeared), keeping the app out.
    func refreshExclusions() async {
        guard let stream, let displayID = displayID,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
        try? await stream.updateContentFilter(Self.filterHidingThisApp(display: display, content: content))
    }

    @MainActor
    func pause() {
        guard !isPaused else { return }
        isPaused = true
        queue.sync {
            paused = true
            pauseStart = Self.hostNow()
        }
    }

    @MainActor
    func resume() {
        guard isPaused else { return }
        isPaused = false
        queue.sync {
            let now = Self.hostNow()
            pausedTotal = pausedTotal + (now - pauseStart)
            pauseIntervals.append((pauseStart.seconds, now.seconds))
            paused = false
        }
    }

    /// Seconds into the finished video for a host-clock time, or nil if it fell inside a pause.
    private func videoTime(forHost host: Double, start: Double) -> Double? {
        var removed = 0.0
        for p in pauseIntervals {
            if host >= p.start && host < p.end { return nil }
            if host >= p.end { removed += p.end - p.start }
        }
        return host - start - removed
    }

    private func retimed(_ sb: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        guard offset > .zero else { return sb }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return sb }
        var info = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &info, entriesNeededOut: &count)
        for i in 0..<count {
            info[i].presentationTimeStamp = info[i].presentationTimeStamp - offset
            if info[i].decodeTimeStamp.isValid { info[i].decodeTimeStamp = info[i].decodeTimeStamp - offset }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: count,
            sampleTimingArray: &info, sampleBufferOut: &out)
        return out
    }

    @MainActor
    func stop() async throws -> (RecordingInfo, EditState) {
        resume()
        tracker.stop()
        if let stream { try? await stream.stopCapture() }
        stream = nil
        let end = Self.hostNow() - queue.sync { pausedTotal }
        let start: CMTime? = queue.sync { sessionStart }
        guard let writer, let dir else { throw RecorderError.noFrames }
        guard let start else {
            writer.cancelWriting()
            throw RecorderError.noFrames
        }
        camera?.onFrame = nil
        queue.sync {
            videoInput?.markAsFinished()
            systemInput?.markAsFinished()
            micInput?.markAsFinished()
            writer.endSession(atSourceTime: end)
        }
        await writer.finishWriting()
        if let cw = camWriter {
            if camStarted {
                queue.sync {
                    camInput?.markAsFinished()
                    cw.endSession(atSourceTime: end)
                }
                await cw.finishWriting()
            } else {
                cw.cancelWriting()
            }
            if cw.status != .completed { try? FileManager.default.removeItem(at: cw.outputURL); camWriter = nil }
        }
        guard writer.status == .completed else {
            throw RecorderError.writer(writer.error?.localizedDescription ?? "unknown error")
        }

        var duration = max(0.1, (end - start).seconds)
        if let d = try? await AVURLAsset(url: ProjectStore.movieURL(dir)).load(.duration), d.seconds > 0 {
            duration = d.seconds
        }
        let (rec, edit) = buildProject(start: start, duration: duration, dir: dir, ignoreStopClick: true)
        try ProjectStore.saveRecording(rec, dir: dir)
        try ProjectStore.saveEdit(edit, dir: dir)
        return (rec, edit)
    }

    /// Saves the project as it is so far, while recording. If the app stops unexpectedly
    /// (crash, Force Quit, power loss), the recording still opens, with the cursor up to here.
    @MainActor
    func saveProgress() {
        guard let dir, stream != nil else { return }
        let start: CMTime? = queue.sync { sessionStart }
        guard let start else { return }
        let end = Self.hostNow() - queue.sync { pausedTotal }
        let duration = max(0.1, (end - start).seconds)
        let (rec, edit) = buildProject(start: start, duration: duration, dir: dir, ignoreStopClick: false)
        try? ProjectStore.saveRecording(rec, dir: dir)
        // The edit is written once; the real one replaces it when recording stops.
        if !FileManager.default.fileExists(atPath: ProjectStore.editURL(dir).path) {
            try? ProjectStore.saveEdit(edit, dir: dir)
        }
    }

    /// The recording's data (cursor path, clicks, pointer pictures) and a starting edit.
    private func buildProject(start: CMTime, duration: Double, dir: URL, ignoreStopClick: Bool) -> (RecordingInfo, EditState) {
        let t0 = start.seconds
        var samples: [CursorSample] = []
        var lastBefore: CursorSample?
        for s in tracker.samples {
            guard let t = videoTime(forHost: s.host, start: t0) else { continue }
            let cs = CursorSample(t: t, x: s.x, y: s.y, c: s.c)
            if cs.t < 0 {
                lastBefore = CursorSample(t: 0, x: cs.x, y: cs.y, c: cs.c)
            } else {
                if samples.isEmpty, let lb = lastBefore { samples.append(lb) }
                samples.append(cs)
            }
        }
        if samples.isEmpty, let lb = lastBefore { samples.append(lb) }

        // Ignore the click that pressed Stop.
        let clicks = tracker.clicks
            .compactMap { c in videoTime(forHost: c.host, start: t0).map { ClickEvent(t: $0, x: c.x, y: c.y) } }
            .filter { $0.t >= 0 && $0.t < duration - (ignoreStopClick ? 0.6 : 0) }

        var infos: [CursorImageInfo] = []
        for c in tracker.cursors {
            let name = "\(c.id).png"
            try? c.png.write(to: dir.appendingPathComponent("cursors").appendingPathComponent(name))
            infos.append(CursorImageInfo(
                id: c.id, file: name, hotX: c.hotX, hotY: c.hotY, width: c.width, height: c.height))
        }

        var rec = RecordingInfo(
            createdAt: startedAt, sourceWidth: pixelWidth, sourceHeight: pixelHeight,
            pixelScale: pixelScale, duration: duration,
            samples: samples, clicks: clicks, cursors: infos)
        if camWriter != nil, camStarted { rec.camera = "camera.mov" }
        if tracker.keysOn {
            rec.keys = tracker.keys
                .compactMap { k in videoTime(forHost: k.host, start: t0).map { KeyPress(t: $0, label: k.label) } }
                .filter { $0.t >= 0 && $0.t < duration }
        }
        var edit = EditState(
            name: ProjectStore.defaultName(for: startedAt), createdAt: startedAt,
            duration: duration, trimEnd: duration)
        if var style = PresetStore.defaultStyle ?? PresetStore.lastStyle {
            style.clickEffect = .none
            style.clickSound = .none
            style.setCrop(CGRect(x: 0, y: 0, width: 1, height: 1))   // crop belongs to one recording
            edit.style = style
        }
        edit.zooms = AutoZoom.generate(clicks: clicks, duration: duration, scale: edit.style.zoomScale)
        return (rec, edit)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid, CMSampleBufferDataIsReady(sb), let writer, writer.status == .writing, !paused else { return }
        let rawPTS = sb.presentationTimeStamp
        // A frame stamped before the pause ended belongs to the paused stretch.
        if let last = pauseIntervals.last, rawPTS.seconds < last.end { return }
        let pts = rawPTS - pausedTotal
        switch type {
        case .screen:
            guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let raw = arr.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete,
                  sb.imageBuffer != nil,
                  let input = videoInput else { return }
            if sessionStart == nil {
                writer.startSession(atSourceTime: pts)
                sessionStart = pts
            }
            if input.isReadyForMoreMediaData, let out = retimed(sb, by: pausedTotal) { input.append(out) }
        case .audio:
            appendAudio(sb, to: systemInput, pts: pts)
        case .microphone:
            appendAudio(sb, to: micInput, pts: pts)
        @unknown default:
            break
        }
    }

    /// A camera frame: on the screen's clock, dropped while paused, shifted back like the screen.
    private func appendCamera(_ sb: CMSampleBuffer) {
        guard let cam = camera, let cw = camWriter, cw.status == .writing, let input = camInput,
              let start = sessionStart, !paused, sb.isValid else { return }
        let host = cam.hostTime(sb.presentationTimeStamp)
        if let last = pauseIntervals.last, host.seconds < last.end { return }
        let pts = host - pausedTotal
        guard pts >= start else { return }
        if !camStarted {
            cw.startSession(atSourceTime: start)          // the same start as the screen, so both line up
            camStarted = true
        }
        guard input.isReadyForMoreMediaData else { return }
        var timing = CMSampleTimingInfo(duration: sb.duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        if let out { input.append(out) }
    }

    private func appendAudio(_ sb: CMSampleBuffer, to input: AVAssetWriterInput?, pts: CMTime) {
        guard let input, let start = sessionStart, pts >= start, input.isReadyForMoreMediaData,
              let out = retimed(sb, by: pausedTotal) else { return }
        input.append(out)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStreamError?(error) }
    }
}
