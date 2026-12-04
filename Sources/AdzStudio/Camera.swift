import AppKit
import AVFoundation
import CoreImage

// MARK: - Camera capture

/// The Mac's camera (built in, iPhone through Continuity Camera, or USB), opened for recording.
/// Frames go to `onFrame`; a preview layer can show the same picture on screen.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
    }

    static var devices: [Device] {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.map { Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "adzstudio.camera", qos: .userInitiated)
    /// Called on the camera's own queue for every frame.
    var onFrame: ((CMSampleBuffer) -> Void)?
    private(set) var size = CGSize(width: 1280, height: 720)

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Asks for camera permission if needed. Returns false if it was refused.
    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    func start(deviceID: String?) throws {
        let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.default(for: .video)
        guard let device else { throw Failure(message: "No camera was found.") }
        session.beginConfiguration()
        session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw Failure(message: "The camera can't be used right now.") }
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw Failure(message: "The camera can't be recorded right now.") }
        session.addOutput(output)
        session.commitConfiguration()
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        size = CGSize(width: Int(dims.width), height: Int(dims.height))
        session.startRunning()
    }

    func stop() {
        onFrame = nil
        if session.isRunning { session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onFrame?(sampleBuffer)
    }

    /// The camera clock may differ from the screen's (host) clock; converts a frame time to host time.
    func hostTime(_ t: CMTime) -> CMTime {
        guard let clock = session.synchronizationClock else { return t }
        return CMSyncConvertTime(t, from: clock, to: CMClockGetHostTimeClock())
    }
}

// MARK: - Bubble shown while recording

/// A round live picture of the camera, floating on screen while recording so you can check how
/// you look. It belongs to this app, so it is never part of the screen recording. Drag it anywhere.
@MainActor
final class CameraBubble {
    private var panel: NSPanel?
    private var moveObserver: NSObjectProtocol?

    func show(session: AVCaptureSession) {
        hide()
        let size: CGFloat = 170
        let p = NSPanel(contentRect: CGRect(x: 0, y: 0, width: size, height: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.sharingType = .none                                     // never part of a recording or screenshot
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = BubbleView(frame: CGRect(x: 0, y: 0, width: size, height: size))
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        if let c = preview.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true                               // like a mirror, as people expect
        }
        view.attach(preview)
        p.contentView = view
        // Where it was last dragged to, else the bottom-left of the screen.
        let saved = UserDefaults.standard.string(forKey: "cameraBubbleOrigin").map(NSPointFromString)
        if let saved, NSScreen.screens.contains(where: { $0.visibleFrame.contains(CGRect(origin: saved, size: CGSize(width: size, height: size))) }) {
            p.setFrameOrigin(saved)
        } else if let f = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(CGPoint(x: f.minX + 32, y: f.minY + 32))
        }
        moveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { n in
            guard let w = n.object as? NSWindow else { return }
            UserDefaults.standard.set(NSStringFromPoint(w.frame.origin), forKey: "cameraBubbleOrigin")
        }
        p.orderFrontRegardless()
        panel = p
    }

    func hide() {
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        moveObserver = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private final class BubbleView: NSView {
        private var preview: AVCaptureVideoPreviewLayer?
        override var mouseDownCanMoveWindow: Bool { true }
        func attach(_ layer: AVCaptureVideoPreviewLayer) {
            wantsLayer = true
            self.layer?.cornerRadius = bounds.width / 2
            self.layer?.masksToBounds = true
            self.layer?.borderWidth = 3
            self.layer?.borderColor = NSColor.white.cgColor
            layer.frame = bounds
            self.layer?.addSublayer(layer)
            preview = layer
        }
        override func layout() {
            super.layout()
            preview?.frame = bounds
        }
    }
}

// MARK: - Drawing the camera on the video

enum CameraShape: String, Codable, CaseIterable, Identifiable {
    case circle, rounded, rectangle
    var id: String { rawValue }
    var label: String {
        switch self {
        case .circle: return "Circle"
        case .rounded: return "Rounded"
        case .rectangle: return "Wide"
        }
    }
}

/// A stretch of the recording where the camera looks different: another shape, size or place,
/// or hidden. Outside these parts it uses the Camera tab's settings. Times are recording times.
struct CameraSegment: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var visible = true
    var shape = CameraShape.circle
    var size = 0.26
    var x = 0.86
    var y = 0.8
}

/// How the camera looks at one moment (in between two looks while it changes).
struct CameraLook: Equatable {
    var alpha: Double            // 1 shown, 0 hidden
    var aspect: Double           // width ÷ height
    var radius: Double           // corner roundness, as a share of the short side
    var size: Double
    var x: Double
    var y: Double

    init(visible: Bool, shape: CameraShape, size: Double, x: Double, y: Double) {
        alpha = visible ? 1 : 0
        aspect = shape == .rectangle ? 16.0 / 9 : 1
        radius = shape == .circle ? 0.5 : shape == .rounded ? 0.2 : 0.08
        self.size = size; self.x = x; self.y = y
    }

    static func mix(_ a: CameraLook, _ b: CameraLook, _ f: Double) -> CameraLook {
        var o = a
        func m(_ p: Double, _ q: Double) -> Double { p + (q - p) * f }
        // Hidden → shown: appear in place (don't slide in from where it was hidden).
        let from = a.alpha < 0.01 ? CameraLook(b, alpha: 0) : a, to = b.alpha < 0.01 ? CameraLook(a, alpha: 0) : b
        o.alpha = m(from.alpha, to.alpha); o.aspect = m(from.aspect, to.aspect); o.radius = m(from.radius, to.radius)
        o.size = m(from.size, to.size); o.x = m(from.x, to.x); o.y = m(from.y, to.y)
        return o
    }

    private init(_ l: CameraLook, alpha: Double) { self = l; self.alpha = alpha }
}

enum CameraOverlay {
    private static var masks: [String: CIImage] = [:]
    private static let lock = NSLock()
    /// How long the camera takes to move or change shape between parts.
    static let change = 0.4

    static func base(_ style: StyleSettings) -> CameraLook {
        CameraLook(visible: style.cameraVisible, shape: style.cameraShape, size: style.cameraSize, x: style.cameraX, y: style.cameraY)
    }

    /// The camera's look at recording time `t`, easing between parts.
    static func look(style: StyleSettings, segments: [CameraSegment], at t: Double) -> CameraLook {
        func target(_ t: Double) -> CameraLook {
            guard let s = segments.first(where: { t >= $0.start && t < $0.end }) else { return base(style) }
            return CameraLook(visible: s.visible, shape: s.shape, size: s.size, x: s.x, y: s.y)
        }
        let half = change / 2
        var nearest: Double?
        for s in segments {
            for b in [s.start, s.end] where abs(t - b) < half {
                if nearest.map({ abs(t - b) < abs(t - $0) }) ?? true { nearest = b }
            }
        }
        guard let b = nearest else { return target(t) }
        let before = target(b - 1e-4), after = target(b + 1e-4)
        if before == after { return after }
        let x = min(max((t - (b - half)) / change, 0), 1)
        return CameraLook.mix(before, after, x * x * (3 - 2 * x))
    }

    /// Where the camera sits on the canvas (pixels, bottom-left origin) for these settings.
    static func frame(style: StyleSettings, canvas: CGSize) -> CGRect {
        frame(look: base(style), canvas: canvas)
    }

    static func frame(look: CameraLook, canvas: CGSize) -> CGRect {
        let unit = min(canvas.width, canvas.height)
        let h = (CGFloat(look.size) * unit).rounded()
        let w = (h * CGFloat(look.aspect)).rounded()
        var cx = CGFloat(look.x) * canvas.width, cy = (1 - CGFloat(look.y)) * canvas.height
        // Keep it fully on the canvas.
        cx = min(max(cx, w / 2), canvas.width - w / 2)
        cy = min(max(cy, h / 2), canvas.height - h / 2)
        return CGRect(x: (cx - w / 2).rounded(), y: (cy - h / 2).rounded(), width: w, height: h)
    }

    /// A white shape on a see-through background, the size of `rect`, placed at `rect`.
    /// `roundness` is the corner radius as a share of the short side (0.5 = circle).
    private static func mask(_ roundness: Double, _ rect: CGRect) -> CIImage {
        let key = "\(Int(roundness * 200))-\(Int(rect.width))x\(Int(rect.height))"
        lock.lock()
        defer { lock.unlock() }
        var img = masks[key]
        if img == nil, let ctx = Backdrop.makeContext(rect.size) {
            let r = min(rect.width, rect.height) * CGFloat(min(roundness, 0.5))
            ctx.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: rect.size), cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.setFillColor(Backdrop.color(0xFFFFFF))
            ctx.fillPath()
            img = ctx.makeImage().map { CIImage(cgImage: $0) }
            if masks.count > 120 { masks.removeAll() }
            masks[key] = img
        }
        return (img ?? CIImage.empty()).transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }

    /// The camera bubble (with border and shadow) drawn over `base`, looking like `look`.
    static func draw(_ camera: CIImage, over base: CIImage, style: StyleSettings, look: CameraLook, canvas: CGSize) -> CIImage {
        let f = frame(look: look, canvas: canvas)
        guard look.alpha > 0.01, f.width >= 8, f.height >= 8, camera.extent.width > 0, camera.extent.height > 0 else { return base }
        func faded(_ img: CIImage) -> CIImage {
            look.alpha > 0.99 ? img : img.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(look.alpha)),
            ])
        }
        // Crop the camera to the bubble's shape (from the middle), scale it, mirror it if wanted.
        let ce = camera.extent
        let aspect = f.width / f.height
        var crop = ce
        if ce.width / ce.height > aspect {
            let w = ce.height * aspect
            crop = CGRect(x: ce.midX - w / 2, y: ce.minY, width: w, height: ce.height)
        } else {
            let h = ce.width / aspect
            crop = CGRect(x: ce.minX, y: ce.midY - h / 2, width: ce.width, height: h)
        }
        let s = f.width / crop.width
        var tf = CGAffineTransform(translationX: -crop.minX, y: -crop.minY).concatenating(CGAffineTransform(scaleX: s, y: s))
        if style.cameraMirror {
            tf = tf.concatenating(CGAffineTransform(scaleX: -1, y: 1)).concatenating(CGAffineTransform(translationX: f.width, y: 0))
        }
        tf = tf.concatenating(CGAffineTransform(translationX: f.minX, y: f.minY))
        let picture = camera.cropped(to: crop).transformed(by: tf, highQualityDownsample: true).cropped(to: f)
        let shape = mask(look.radius, f)
        let clear = CIImage(color: .clear).cropped(to: f)
        let bubble = picture.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: shape,
        ])
        var out = base
        let unit = min(canvas.width, canvas.height)
        // Soft shadow under it.
        if style.cameraShadow > 0.01 {
            let shadow = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(0.55 * style.cameraShadow)))
                .cropped(to: f)
                .applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: f), kCIInputMaskImageKey: shape,
                ])
                .transformed(by: CGAffineTransform(translationX: 0, y: -unit * 0.012))
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: unit * 0.02])
            out = faded(shadow).composited(over: out)
        }
        // Border: the same shape a little bigger, in the border colour, under the picture.
        let b = CGFloat(style.cameraBorder) * unit
        if b >= 0.5 {
            let fb = f.insetBy(dx: -b, dy: -b).integral
            let ring = CIImage(color: CIColor(cgColor: Backdrop.color(parseHex(style.cameraBorderHex)))).cropped(to: fb)
                .applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: fb), kCIInputMaskImageKey: mask(look.radius, fb),
                ])
            out = faded(ring).composited(over: out)
        }
        return faded(bubble).composited(over: out)
    }
}
