import Foundation
import CoreGraphics

// MARK: - Recorded data (written once, never edited)

/// Cursor position at a moment in the recording. x/y are normalized to the
/// captured area with the origin at the top-left.
struct CursorSample: Codable {
    var t: Double
    var x: Double
    var y: Double
    var c: Int
}

struct ClickEvent: Codable {
    var t: Double
    var x: Double
    var y: Double
}

struct CursorImageInfo: Codable {
    var id: Int
    var file: String
    var hotX: Double
    var hotY: Double
    /// Size in points.
    var width: Double
    var height: Double
}

struct RecordingInfo: Codable {
    var version = 1
    var createdAt: Date
    var sourceWidth: Int
    var sourceHeight: Int
    var pixelScale: Double
    var duration: Double
    var samples: [CursorSample]
    var clicks: [ClickEvent]
    var cursors: [CursorImageInfo]
    /// The camera recording beside the screen ("camera.mov"), if the camera was on.
    var camera: String? = nil
    /// Keyboard shortcuts pressed while recording (only keys with ⌘ ⌃ ⌥ or special keys, never typing).
    var keys: [KeyPress]? = nil
}

// MARK: - Edit state (small, saved on every change)

struct ZoomSegment: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var scale: Double
    /// When true the camera follows the pointer; when false it stays on the spot
    /// where the pointer was as the zoom began.
    var follow = true
    /// Where a zoom that does not follow the pointer centres, if the user placed it by hand.
    var fixedX: Double?
    var fixedY: Double?

    init(start: Double, end: Double, scale: Double, follow: Bool = true) {
        self.start = start
        self.end = end
        self.scale = scale
        self.follow = follow
    }

    // Zooms saved by earlier versions have no `follow` value.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        scale = try c.decode(Double.self, forKey: .scale)
        follow = try c.decodeIfPresent(Bool.self, forKey: .follow) ?? true
        fixedX = try c.decodeIfPresent(Double.self, forKey: .fixedX)
        fixedY = try c.decodeIfPresent(Double.self, forKey: .fixedY)
    }
}

enum AspectChoice: String, Codable, CaseIterable, Identifiable {
    case auto, wide, classic, square, tall
    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .wide: return "16:9"
        case .classic: return "4:3"
        case .square: return "1:1"
        case .tall: return "9:16"
        }
    }

    func ratio(source: CGSize) -> Double {
        switch self {
        case .auto: return source.height > 0 ? source.width / source.height : 16.0 / 9.0
        case .wide: return 16.0 / 9.0
        case .classic: return 4.0 / 3.0
        case .square: return 1
        case .tall: return 9.0 / 16.0
        }
    }
}

enum ClickEffect: String, Codable, CaseIterable, Identifiable {
    case none, circle, ripple
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum ClickSound: String, Codable, CaseIterable, Identifiable {
    case none, soft, sharp
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum CursorStyle: String, Codable, CaseIterable, Identifiable {
    /// `system` is the pointer exactly as it was recorded (arrow, text cursor, hand…).
    /// `white` is the classic arrow (kept under its old name so saved projects still open).
    case system, white, pixel, pixel3d, hand3d
    var id: String { rawValue }

    /// Projects saved with a style that no longer exists (Triangle, Rounded, Dart, Outline, Dot, Hand) open with the Arrow.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CursorStyle(rawValue: raw) ?? .white
    }
    var label: String {
        switch self {
        case .system: return "macOS"
        case .white: return "Arrow"
        case .pixel: return "Pixel"
        case .pixel3d: return "3D Pixel"
        case .hand3d: return "3D Hand"
        }
    }
    /// Styles drawn by the app come in a light and a dark version.
    var hasVariants: Bool { self != .system }
}

enum CursorVariant: String, Codable, CaseIterable, Identifiable {
    case light, dark, pink, blue
    /// Unknown names (from newer versions) fall back to white.
    init(from decoder: Decoder) throws {
        self = CursorVariant(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .light
    }
    var id: String { rawValue }
    var label: String { self == .light ? "White" : rawValue.capitalized }
}

enum CursorAnimation: String, Codable, CaseIterable, Identifiable {
    case smooth, medium, rapid, none
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    /// How much the pointer path is smoothed.
    var smoothing: Double {
        switch self {
        case .smooth: return 0.85
        case .medium: return 0.5
        case .rapid: return 0.22
        case .none: return 0
        }
    }
}

enum ZoomAnimation: String, Codable, CaseIterable, Identifiable {
    case focused, smooth
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    /// Seconds the camera takes to zoom in or out.
    var transition: Double { self == .focused ? 0.55 : 0.95 }
}

struct StyleSettings: Codable, Equatable {
    var background = "aurora"
    var solidHex = "#20222B"
    /// Fraction of the canvas' short side.
    var padding = 0.07
    /// In points on a 1080-tall canvas.
    var cornerRadius = 18.0
    var shadow = 0.6
    var showCursor = true
    var cursorSize = 1.6
    var cursorSmoothing = 0.5
    var aspect = AspectChoice.auto
    var zoomScale = 1.5
    /// Fade the pointer out while it is not moving.
    var hideIdleCursor = false
    /// Near the end of the video the pointer glides back to where it started.
    var loopCursor = false
    var clickEffect = ClickEffect.none
    var clickSound = ClickSound.none
    var clickVolume = 0.6
    /// Path of the picture used when `background` is "image".
    var backgroundImage = ""
    /// 0…1
    var backgroundBlur = 0.0
    var cursorStyle = CursorStyle.system
    var cursorVariant = CursorVariant.light
    /// A colour picked for the pointer ("#RRGGBBAA"); empty = use `cursorVariant`.
    var cursorColor = ""
    /// A colour picked for the pointer's outline ("#RRGGBB"); empty = worked out from the fill.
    var cursorStroke = ""
    // Camera (face cam) bubble.
    var cameraVisible = true
    var cameraShape = CameraShape.circle
    /// Height as a share of the canvas's short side.
    var cameraSize = 0.26
    /// Centre, as a share of the canvas (top-left origin).
    var cameraX = 0.86
    var cameraY = 0.8
    var cameraMirror = true
    /// Border width as a share of the canvas's short side (0 = none).
    var cameraBorder = 0.006
    var cameraBorderHex = "#FFFFFF"
    var cameraShadow = 0.6
    /// Subtitles made from the microphone.
    var captionsVisible = true
    var captionSize = 0.045
    /// Keyboard shortcuts pressed while recording, shown as a badge.
    var keysVisible = true
    var keysSize = 0.05
    /// Show the arrow even where the recording had a text cursor, hand, etc. (every style).
    var alwaysPointer = false
    /// Degrees.
    var cursorRotation = 0.0
    /// Lean the pointer as it moves sideways.
    var tiltWhileMoving = false
    var tiltAmount = 0.6
    /// Seconds before the end of the video when the pointer stops moving.
    var stopCursorAtEnd = 0.0
    var cursorAnimation = CursorAnimation.medium
    var zoomAnimation = ZoomAnimation.smooth
    /// The part of the recording that is shown (share of the recording, top-left origin).
    /// 0, 0, 1, 1 = the whole recording.
    var cropX = 0.0
    var cropY = 0.0
    var cropW = 1.0
    var cropH = 1.0

    init() {}

    /// The shown part of the recording (share, top-left origin), kept inside the recording.
    var cropRect: CGRect {
        let w = min(max(cropW, 0.05), 1), h = min(max(cropH, 0.05), 1)
        return CGRect(x: min(max(cropX, 0), 1 - w), y: min(max(cropY, 0), 1 - h), width: w, height: h)
    }
    var isCropped: Bool { cropRect != CGRect(x: 0, y: 0, width: 1, height: 1) }
    mutating func setCrop(_ r: CGRect) {
        cropX = r.minX; cropY = r.minY; cropW = r.width; cropH = r.height
    }
    /// The recording's size after cropping.
    func croppedSize(_ source: CGSize) -> CGSize {
        CGSize(width: source.width * cropRect.width, height: source.height * cropRect.height)
    }

    // Settings saved by earlier versions lack the newer fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StyleSettings()
        background = try c.decodeIfPresent(String.self, forKey: .background) ?? d.background
        solidHex = try c.decodeIfPresent(String.self, forKey: .solidHex) ?? d.solidHex
        padding = try c.decodeIfPresent(Double.self, forKey: .padding) ?? d.padding
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? d.cornerRadius
        shadow = try c.decodeIfPresent(Double.self, forKey: .shadow) ?? d.shadow
        showCursor = try c.decodeIfPresent(Bool.self, forKey: .showCursor) ?? d.showCursor
        cursorSize = try c.decodeIfPresent(Double.self, forKey: .cursorSize) ?? d.cursorSize
        cursorSmoothing = try c.decodeIfPresent(Double.self, forKey: .cursorSmoothing) ?? d.cursorSmoothing
        aspect = try c.decodeIfPresent(AspectChoice.self, forKey: .aspect) ?? d.aspect
        zoomScale = try c.decodeIfPresent(Double.self, forKey: .zoomScale) ?? d.zoomScale
        hideIdleCursor = try c.decodeIfPresent(Bool.self, forKey: .hideIdleCursor) ?? false
        loopCursor = try c.decodeIfPresent(Bool.self, forKey: .loopCursor) ?? false
        clickEffect = try c.decodeIfPresent(ClickEffect.self, forKey: .clickEffect) ?? .none
        clickSound = try c.decodeIfPresent(ClickSound.self, forKey: .clickSound) ?? .none
        clickVolume = try c.decodeIfPresent(Double.self, forKey: .clickVolume) ?? d.clickVolume
        backgroundImage = try c.decodeIfPresent(String.self, forKey: .backgroundImage) ?? ""
        backgroundBlur = try c.decodeIfPresent(Double.self, forKey: .backgroundBlur) ?? 0
        cursorStyle = try c.decodeIfPresent(CursorStyle.self, forKey: .cursorStyle) ?? .system
        cursorVariant = try c.decodeIfPresent(CursorVariant.self, forKey: .cursorVariant) ?? .light
        cursorColor = try c.decodeIfPresent(String.self, forKey: .cursorColor) ?? ""
        cursorStroke = try c.decodeIfPresent(String.self, forKey: .cursorStroke) ?? ""
        cameraVisible = try c.decodeIfPresent(Bool.self, forKey: .cameraVisible) ?? d.cameraVisible
        cameraShape = (try? c.decodeIfPresent(CameraShape.self, forKey: .cameraShape)) ?? d.cameraShape
        cameraSize = try c.decodeIfPresent(Double.self, forKey: .cameraSize) ?? d.cameraSize
        cameraX = try c.decodeIfPresent(Double.self, forKey: .cameraX) ?? d.cameraX
        cameraY = try c.decodeIfPresent(Double.self, forKey: .cameraY) ?? d.cameraY
        cameraMirror = try c.decodeIfPresent(Bool.self, forKey: .cameraMirror) ?? d.cameraMirror
        cameraBorder = try c.decodeIfPresent(Double.self, forKey: .cameraBorder) ?? d.cameraBorder
        cameraBorderHex = try c.decodeIfPresent(String.self, forKey: .cameraBorderHex) ?? d.cameraBorderHex
        cameraShadow = try c.decodeIfPresent(Double.self, forKey: .cameraShadow) ?? d.cameraShadow
        captionsVisible = try c.decodeIfPresent(Bool.self, forKey: .captionsVisible) ?? d.captionsVisible
        captionSize = try c.decodeIfPresent(Double.self, forKey: .captionSize) ?? d.captionSize
        keysVisible = try c.decodeIfPresent(Bool.self, forKey: .keysVisible) ?? d.keysVisible
        keysSize = try c.decodeIfPresent(Double.self, forKey: .keysSize) ?? d.keysSize
        alwaysPointer = try c.decodeIfPresent(Bool.self, forKey: .alwaysPointer) ?? false
        cursorRotation = try c.decodeIfPresent(Double.self, forKey: .cursorRotation) ?? 0
        tiltWhileMoving = try c.decodeIfPresent(Bool.self, forKey: .tiltWhileMoving) ?? false
        tiltAmount = try c.decodeIfPresent(Double.self, forKey: .tiltAmount) ?? d.tiltAmount
        stopCursorAtEnd = try c.decodeIfPresent(Double.self, forKey: .stopCursorAtEnd) ?? 0
        zoomAnimation = try c.decodeIfPresent(ZoomAnimation.self, forKey: .zoomAnimation) ?? .smooth
        cropX = try c.decodeIfPresent(Double.self, forKey: .cropX) ?? 0
        cropY = try c.decodeIfPresent(Double.self, forKey: .cropY) ?? 0
        cropW = try c.decodeIfPresent(Double.self, forKey: .cropW) ?? 1
        cropH = try c.decodeIfPresent(Double.self, forKey: .cropH) ?? 1
        if let a = try c.decodeIfPresent(CursorAnimation.self, forKey: .cursorAnimation) {
            cursorAnimation = a
        } else {
            // Older settings only had the smoothing number: pick the closest style.
            cursorAnimation = CursorAnimation.allCases.min { abs($0.smoothing - cursorSmoothing) < abs($1.smoothing - cursorSmoothing) } ?? .medium
        }
    }
}

/// A stretch of the recording that has been cut out (in recording time).
struct CutRange: Codable, Equatable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
}

/// A stretch of the recording that plays faster than normal.
struct SpeedRange: Codable, Equatable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var speed: Double
}

/// One piece ("slice") of the clip between two split points, in recording time.
struct ClipPiece: Equatable, Identifiable {
    var start: Double
    var end: Double
    var removed: Bool
    var speed: Double = 1
    var id: String { "\(start)-\(end)" }
    var mid: Double { (start + end) / 2 }
}

/// Where a kept slice sits in the finished video.
struct SliceLayout: Identifiable {
    var piece: ClipPiece
    var outStart: Double
    var outEnd: Double
    var id: String { piece.id }
}

struct EditState: Codable, Equatable {
    var name: String
    var createdAt: Date
    var duration: Double
    var style = StyleSettings()
    var zooms: [ZoomSegment] = []
    var trimStart = 0.0
    var trimEnd: Double
    /// Places where the clip has been split into slices.
    var splits: [Double] = []
    /// Slices that have been removed.
    var cuts: [CutRange] = []
    /// Slices that play faster.
    var speeds: [SpeedRange] = []
    /// Boxes that blur or pixelate private information.
    var blurs: [BlurRegion] = []
    /// Parts where the camera bubble looks different (shape, size, place) or is hidden.
    var cameraSegments: [CameraSegment] = []
    /// Text, arrows and boxes drawn on the video.
    var notes: [Note] = []
    /// Subtitle lines (recording time).
    var captions: [CaptionLine] = []
    /// Added videos and the pieces of the recording around them; empty = just the recording.
    var parts: [MediaPart] = []
    /// Music and voice-overs.
    var sounds: [SoundClip] = []
    /// How loud the video's own sound is (0…1).
    var recordingVolume = 1.0
    /// 2 = the canvas follows the recording's shape unless a shape was picked on purpose.
    var layoutVersion = 2

    init(name: String, createdAt: Date, duration: Double, trimEnd: Double) {
        self.name = name
        self.createdAt = createdAt
        self.duration = duration
        self.trimEnd = trimEnd
    }

    // Older recordings were saved without some of these fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        duration = try c.decode(Double.self, forKey: .duration)
        style = try c.decodeIfPresent(StyleSettings.self, forKey: .style) ?? StyleSettings()
        zooms = try c.decodeIfPresent([ZoomSegment].self, forKey: .zooms) ?? []
        trimStart = try c.decodeIfPresent(Double.self, forKey: .trimStart) ?? 0
        trimEnd = try c.decodeIfPresent(Double.self, forKey: .trimEnd) ?? duration
        splits = try c.decodeIfPresent([Double].self, forKey: .splits) ?? []
        cuts = try c.decodeIfPresent([CutRange].self, forKey: .cuts) ?? []
        speeds = try c.decodeIfPresent([SpeedRange].self, forKey: .speeds) ?? []
        blurs = try c.decodeIfPresent([BlurRegion].self, forKey: .blurs) ?? []
        cameraSegments = try c.decodeIfPresent([CameraSegment].self, forKey: .cameraSegments) ?? []
        notes = try c.decodeIfPresent([Note].self, forKey: .notes) ?? []
        captions = try c.decodeIfPresent([CaptionLine].self, forKey: .captions) ?? []
        parts = try c.decodeIfPresent([MediaPart].self, forKey: .parts) ?? []
        sounds = try c.decodeIfPresent([SoundClip].self, forKey: .sounds) ?? []
        recordingVolume = try c.decodeIfPresent(Double.self, forKey: .recordingVolume) ?? 1
        layoutVersion = try c.decodeIfPresent(Int.self, forKey: .layoutVersion) ?? 1
        if layoutVersion < 2 {
            // Earlier versions defaulted to 16:9, which left bars beside the recording at zero padding.
            if style.aspect == .wide { style.aspect = .auto }
            layoutVersion = 2
        }
    }

    /// The clip divided at split points and at the edges of removed or sped-up stretches.
    var pieces: [ClipPiece] {
        var bounds: [Double] = [trimStart, trimEnd]
        func add(_ e: Double) { if e > trimStart + 0.01 && e < trimEnd - 0.01 { bounds.append(e) } }
        splits.forEach(add)
        for c in cuts { add(c.start); add(c.end) }
        for r in speeds { add(r.start); add(r.end) }
        bounds.sort()
        var unique: [Double] = []
        for b in bounds where unique.last.map({ b - $0 > 0.01 }) ?? true { unique.append(b) }
        var out: [ClipPiece] = []
        for i in 0..<max(0, unique.count - 1) {
            let a = unique[i], b = unique[i + 1]
            let mid = (a + b) / 2
            out.append(ClipPiece(
                start: a, end: b,
                removed: cuts.contains { mid >= $0.start && mid < $0.end },
                speed: speeds.first { mid >= $0.start && mid < $0.end }?.speed ?? 1))
        }
        return out
    }

    /// The kept slices laid end to end, as they appear in the finished video.
    var layout: [SliceLayout] {
        var out: [SliceLayout] = []
        var cursor = 0.0
        for p in pieces where !p.removed {
            let len = (p.end - p.start) / max(p.speed, 0.1)
            out.append(SliceLayout(piece: p, outStart: cursor, outEnd: cursor + len))
            cursor += len
        }
        return out
    }

    var finalDuration: Double { layout.last?.outEnd ?? 0 }
    var hasRemovedParts: Bool { !cuts.isEmpty || trimStart > 0.01 || trimEnd < duration - 0.01 }

    /// Older projects stored a trimmed start and end separately; fold them into the removed ranges.
    mutating func normalize() {
        if trimStart > 0.01 { addCut(from: 0, to: trimStart) }
        if trimEnd < duration - 0.01 { addCut(from: trimEnd, to: duration) }
        trimStart = 0
        trimEnd = duration
    }

    /// Marks a stretch as removed, merging it with removed stretches it touches.
    mutating func addCut(from a: Double, to b: Double) {
        guard b - a > 0.005 else { return }
        var ranges = cuts.map { ($0.start, $0.end) } + [(a, b)]
        ranges.sort { $0.0 < $1.0 }
        var merged: [(Double, Double)] = []
        for r in ranges {
            if let last = merged.last, r.0 <= last.1 + 0.001 {
                merged[merged.count - 1].1 = max(last.1, r.1)
            } else {
                merged.append(r)
            }
        }
        cuts = merged.map { CutRange(start: $0.0, end: $0.1) }
    }

    /// Brings a stretch back.
    mutating func removeCut(from a: Double, to b: Double) {
        var next: [CutRange] = []
        for c in cuts {
            if c.end <= a + 0.001 || c.start >= b - 0.001 {
                next.append(c)
                continue
            }
            if c.start < a - 0.005 { next.append(CutRange(start: c.start, end: a)) }
            if c.end > b + 0.005 { next.append(CutRange(start: b, end: c.end)) }
        }
        cuts = next
    }

    /// Position in the finished video for a moment of the recording. Moments
    /// inside a removed slice map to where the video resumes.
    func outputTime(forSource t: Double) -> Double {
        let slices = layout
        for s in slices {
            if t < s.piece.start { return s.outStart }
            if t < s.piece.end { return s.outStart + (t - s.piece.start) / max(s.piece.speed, 0.1) }
        }
        return slices.last?.outEnd ?? 0
    }

    /// The moment of the recording shown at a position in the finished video.
    func sourceTime(forOutput o: Double) -> Double {
        let slices = layout
        guard let first = slices.first, let last = slices.last else { return trimStart }
        if o <= 0 { return first.piece.start }
        for s in slices where o < s.outEnd {
            return s.piece.start + (o - s.outStart) * s.piece.speed
        }
        return last.piece.end
    }

    func isKept(_ t: Double) -> Bool {
        pieces.contains { !$0.removed && t >= $0.start - 0.001 && t <= $0.end + 0.001 }
    }

    func speed(at t: Double) -> Double {
        speeds.first { t >= $0.start && t < $0.end }?.speed ?? 1
    }

    /// Sets the playback speed of a stretch, replacing whatever was set there before.
    mutating func setSpeed(_ value: Double, from a: Double, to b: Double) {
        var next: [SpeedRange] = []
        for r in speeds {
            if r.end <= a + 0.001 || r.start >= b - 0.001 {
                next.append(r)
                continue
            }
            if r.start < a - 0.001 { next.append(SpeedRange(start: r.start, end: a, speed: r.speed)) }
            if r.end > b + 0.001 { next.append(SpeedRange(start: b, end: r.end, speed: r.speed)) }
        }
        if abs(value - 1) > 0.001 { next.append(SpeedRange(start: a, end: b, speed: value)) }
        speeds = next.sorted { $0.start < $1.start }
    }

    /// If `t` falls inside a removed slice, the time where the video resumes.
    func skipTarget(from t: Double) -> Double? {
        var target = t
        var moved = false
        for p in pieces where p.removed && target >= p.start - 0.001 && target < p.end - 0.001 {
            target = p.end
            moved = true
        }
        return moved ? target : nil
    }
}

// MARK: - Helpers

func evenInt(_ v: Double) -> Int {
    let i = Int(v.rounded())
    return max(2, i - (i % 2))
}

/// Canvas size in pixels for an aspect ratio, where `shortSide` is the smaller dimension.
func canvasSize(aspect: Double, shortSide: Int) -> CGSize {
    if aspect >= 1 {
        return CGSize(width: evenInt(Double(shortSide) * aspect), height: evenInt(Double(shortSide)))
    }
    return CGSize(width: evenInt(Double(shortSide)), height: evenInt(Double(shortSide) / aspect))
}

func formatTime(_ t: Double, tenths: Bool = true) -> String {
    let t = max(0, t)
    let m = Int(t) / 60
    let s = t - Double(m * 60)
    return tenths ? String(format: "%d:%04.1f", m, s) : String(format: "%d:%02d", m, Int(s))
}

enum AutoZoom {
    /// Builds zoom segments around clicks. Clicks close together share one segment.
    static func generate(clicks: [ClickEvent], duration: Double, scale: Double) -> [ZoomSegment] {
        let lead = 0.5, tail = 1.7, mergeGap = 2.5
        var segs: [ZoomSegment] = []
        for c in clicks.sorted(by: { $0.t < $1.t }) {
            guard (0...1).contains(c.x), (0...1).contains(c.y) else { continue }
            let s = max(0, c.t - lead)
            let e = min(duration, c.t + tail)
            if let last = segs.last, s - last.end < mergeGap {
                segs[segs.count - 1].end = max(last.end, e)
            } else {
                segs.append(ZoomSegment(start: s, end: e, scale: scale))
            }
        }
        return segs.filter { $0.end - $0.start > 0.6 }
    }
}

// MARK: - Storage

struct ProjectSummary: Identifiable {
    let dir: URL
    let name: String
    let createdAt: Date
    let duration: Double
    var id: URL { dir }
}

enum ProjectStore {
    static let ext = "adzstudio"
    private static let legacyExt = "reelcast"

    private static var moviesDir: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
    }

    static var root: URL {
        // Testing aid: ADZ_LIBRARY points the app at another folder (used for clean guide screenshots).
        if let custom = ProcessInfo.processInfo.environment["ADZ_LIBRARY"] {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return moviesDir.appendingPathComponent("Adz Studio", isDirectory: true)
    }

    /// Recordings made before the app was renamed lived in Movies/Reelcast.
    static func migrateLegacyFolder() {
        guard ProcessInfo.processInfo.environment["ADZ_LIBRARY"] == nil else { return }
        let fm = FileManager.default
        let old = moviesDir.appendingPathComponent("Reelcast", isDirectory: true)
        guard fm.fileExists(atPath: old.path) else { return }
        if !fm.fileExists(atPath: root.path) {
            try? fm.moveItem(at: old, to: root)
            return
        }
        for item in (try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)) ?? [] {
            let dest = root.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) { try? fm.moveItem(at: item, to: dest) }
        }
        if ((try? fm.contentsOfDirectory(atPath: old.path)) ?? ["x"]).isEmpty { try? fm.removeItem(at: old) }
    }

    static func newProjectDir(date: Date = Date()) throws -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let dir = root.appendingPathComponent("Recording \(f.string(from: date)).\(ext)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("cursors"), withIntermediateDirectories: true)
        return dir
    }

    static func movieURL(_ dir: URL) -> URL { dir.appendingPathComponent("recording.mov") }
    static func recordingURL(_ dir: URL) -> URL { dir.appendingPathComponent("recording.json") }
    static func editURL(_ dir: URL) -> URL { dir.appendingPathComponent("edit.json") }
    static func thumbURL(_ dir: URL) -> URL { dir.appendingPathComponent("thumb.jpg") }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    static func saveRecording(_ rec: RecordingInfo, dir: URL) throws {
        try encoder.encode(rec).write(to: recordingURL(dir), options: .atomic)
    }

    static func saveEdit(_ edit: EditState, dir: URL) throws {
        try encoder.encode(edit).write(to: editURL(dir), options: .atomic)
    }

    static func loadRecording(dir: URL) throws -> RecordingInfo {
        try decoder.decode(RecordingInfo.self, from: Data(contentsOf: recordingURL(dir)))
    }

    static func loadEdit(dir: URL) throws -> EditState {
        try decoder.decode(EditState.self, from: Data(contentsOf: editURL(dir)))
    }

    static func list() -> [ProjectSummary] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var out: [ProjectSummary] = []
        for dir in items where dir.pathExtension == ext || dir.pathExtension == legacyExt {
            guard let edit = try? loadEdit(dir: dir),
                  fm.fileExists(atPath: movieURL(dir).path) else { continue }
            out.append(ProjectSummary(dir: dir, name: edit.name, createdAt: edit.createdAt, duration: edit.duration))
        }
        return out.sorted { $0.createdAt > $1.createdAt }
    }

    static func defaultName(for date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return "Recording \(f.string(from: date))"
    }
}
