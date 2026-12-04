import AVFoundation
import AppKit
import CoreImage
import Foundation

// MARK: - Cursor track

/// Cursor path resampled to a fixed rate and smoothed without lag
/// (filtered forwards and backwards), plus a slower path the camera follows.
final class CursorTrack {
    static let dt = 1.0 / 120.0
    let hasData: Bool
    private let xs: [Double]
    private let ys: [Double]
    private let camXs: [Double]
    private let camYs: [Double]
    private let ids: [Int]
    /// 0…1 pointer opacity for "hide when not moving".
    private let idleAlpha: [Double]

    init(samples: [CursorSample], duration: Double, smoothing: Double) {
        guard !samples.isEmpty, duration > 0 else {
            hasData = false
            xs = []; ys = []; camXs = []; camYs = []; ids = []; idleAlpha = []
            return
        }
        let n = Int((duration / Self.dt).rounded(.up)) + 2
        var x = [Double](repeating: 0, count: n)
        var y = [Double](repeating: 0, count: n)
        var id = [Int](repeating: 0, count: n)
        var j = 0
        for i in 0..<n {
            let t = Double(i) * Self.dt
            while j + 1 < samples.count && samples[j + 1].t <= t { j += 1 }
            let a = samples[j]
            if t <= a.t || j + 1 >= samples.count {
                x[i] = a.x; y[i] = a.y; id[i] = a.c
            } else {
                let b = samples[j + 1]
                let span = b.t - a.t
                let f = span > 0 ? (t - a.t) / span : 0
                x[i] = a.x + (b.x - a.x) * f
                y[i] = a.y + (b.y - a.y) * f
                id[i] = f < 0.5 ? a.c : b.c
            }
        }
        var sx = x, sy = y
        Self.smooth(&sx, tau: smoothing * 0.07)
        Self.smooth(&sy, tau: smoothing * 0.07)
        var cx = x.map { min(max($0, 0), 1) }
        var cy = y.map { min(max($0, 0), 1) }
        Self.smooth(&cx, tau: 0.5)
        Self.smooth(&cy, tau: 0.5)
        xs = sx; ys = sy; camXs = cx; camYs = cy; ids = id
        // How long since the pointer last moved, and how soon it moves again.
        let hold = 1.2, fadeOut = 0.35, fadeIn = 0.15
        var since = [Double](repeating: 0, count: n)
        var until = [Double](repeating: 1e9, count: n)
        var last = -1e9
        for i in 0..<n {
            if i > 0, abs(x[i] - x[i - 1]) + abs(y[i] - y[i - 1]) > 0.0004 { last = Double(i) * Self.dt }
            since[i] = Double(i) * Self.dt - last
        }
        var next = 1e9
        for i in stride(from: n - 1, through: 0, by: -1) {
            if i > 0, abs(x[i] - x[i - 1]) + abs(y[i] - y[i - 1]) > 0.0004 { next = Double(i) * Self.dt }
            until[i] = next - Double(i) * Self.dt
        }
        var alpha = [Double](repeating: 1, count: n)
        for i in 0..<n {
            let out = 1 - min(max((since[i] - hold) / fadeOut, 0), 1)
            let back = 1 - min(max(until[i] / fadeIn, 0), 1)
            alpha[i] = max(out, back)
        }
        idleAlpha = alpha
        hasData = true
    }

    private static func smooth(_ a: inout [Double], tau: Double) {
        guard tau > 0.001, a.count > 2 else { return }
        let alpha = 1 - exp(-dt / (tau / 1.414))
        for _ in 0..<2 {
            var v = a[0]
            for i in 0..<a.count {
                v += alpha * (a[i] - v)
                a[i] = v
            }
            v = a[a.count - 1]
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                v += alpha * (a[i] - v)
                a[i] = v
            }
        }
    }

    private func value(_ arr: [Double], _ t: Double) -> Double {
        let f = max(0, t) / Self.dt
        let i = Int(f)
        if i >= arr.count - 1 { return arr[arr.count - 1] }
        return arr[i] + (arr[i + 1] - arr[i]) * (f - Double(i))
    }

    func position(at t: Double) -> (x: Double, y: Double) { (value(xs, t), value(ys, t)) }
    func camera(at t: Double) -> (x: Double, y: Double) { (value(camXs, t), value(camYs, t)) }

    func idleOpacity(at t: Double) -> Double {
        guard !idleAlpha.isEmpty else { return 1 }
        return idleAlpha[min(max(0, Int((t / Self.dt).rounded())), idleAlpha.count - 1)]
    }

    func cursorID(at t: Double) -> Int {
        let i = min(max(0, Int((t / Self.dt).rounded())), ids.count - 1)
        return ids[i]
    }
}

// MARK: - Scene

struct CursorSprite {
    let image: CIImage
    let hotX: Double
    let hotY: Double
    let pointWidth: Double
    /// For recorded pointers: what the pointer was (arrow, hand, text).
    var kind: CursorKind = .arrow
}

/// Immutable description of everything needed to render any frame at a given output size.
final class RenderScene {
    let sourceSize: CGSize
    let pixelScale: Double
    let canvas: CGSize
    let style: StyleSettings
    let zooms: [ZoomSegment]
    /// The edit, used to place zooms on the finished video's clock.
    let editLayout: EditState
    let clickTimes: [Double]
    let clicks: [ClickEvent]
    /// Added videos: no pointer, no camera bubble and no crop while they play.
    let clipRanges: [ClipRange]
    /// Boxes hiding private information.
    let blurs: [BlurRegion]
    /// Parts where the camera looks different.
    let cameraSegments: [CameraSegment]
    /// Text, arrows and boxes.
    let notes: [Note]
    /// Subtitle lines and keyboard shortcuts (recording time).
    let captions: [CaptionLine]
    let keys: [KeyPress]
    /// The pointer pictures used instead of the recorded ones, one per shape (arrow, hand, text),
    /// when a style other than macOS is chosen. Empty = show the recorded pointer.
    let styleSprites: [CursorKind: CursorSprite]
    /// First and last moments of the recording that are in the finished video.
    let firstKept: Double
    let lastKept: Double
    static let loopLength = 1.0
    let track: CursorTrack
    let cursors: [Int: CursorSprite]
    let frameRect: CGRect
    /// The shown part of the recording, in pixels measured from the bottom-left.
    let crop: CGRect
    let backdrop: CIImage
    let mask: CIImage
    /// When pieces are cut out for export, maps output time back to recording time.
    let timeMap: [TimeMapEntry]
    /// Places where a removed stretch was closed up: the recording jumps from `from` to `to`.
    let joins: [(from: Double, to: Double)]
    /// Length of the glide across a cut: half of it before the cut, half after.
    static let joinBlend = 0.8

    init(
        rec: RecordingInfo, edit: EditState, sprites: [Int: CursorSprite], track: CursorTrack,
        canvas: CGSize, timeMap: [TimeMapEntry] = []
    ) {
        self.timeMap = timeMap
        var joins: [(from: Double, to: Double)] = []
        let slices = edit.layout
        let ranges = edit.clipRanges
        for i in 1..<max(slices.count, 1) where slices[i].piece.start - slices[i - 1].piece.end > 0.02 {
            // No gliding between the recording and an added video.
            let a = slices[i - 1].piece.mid, b = slices[i].piece.mid
            if ranges.contains(where: { $0.contains(a) || $0.contains(b) }) { continue }
            joins.append((slices[i - 1].piece.end, slices[i].piece.start))
        }
        self.joins = joins
        clipRanges = ranges
        sourceSize = CGSize(width: rec.sourceWidth, height: rec.sourceHeight)
        pixelScale = rec.pixelScale
        self.canvas = canvas
        style = edit.style
        zooms = edit.zooms
        editLayout = edit
        clickTimes = rec.clicks.map(\.t)
        clicks = rec.clicks
        blurs = edit.blurs
        cameraSegments = edit.cameraSegments
        notes = edit.notes
        captions = edit.captions.sorted { $0.start < $1.start }
        keys = (rec.keys ?? []).sorted { $0.t < $1.t }
        var styled: [CursorKind: CursorSprite] = [:]
        if SceneBuilder.styleSprite(for: edit.style) != nil {
            for kind in CursorKind.allCases { styled[kind] = SceneBuilder.styleSprite(for: edit.style, kind: kind) }
        }
        styleSprites = styled
        firstKept = edit.layout.first?.piece.start ?? 0
        lastKept = edit.layout.last?.piece.end ?? rec.duration
        self.track = track
        cursors = sprites

        let minSide = min(canvas.width, canvas.height)
        let pad = CGFloat(edit.style.padding) * minSide
        let avail = CGRect(origin: .zero, size: canvas).insetBy(dx: pad, dy: pad)
        let cr = edit.style.cropRect
        crop = CGRect(x: cr.minX * sourceSize.width, y: (1 - cr.maxY) * sourceSize.height,
                      width: cr.width * sourceSize.width, height: cr.height * sourceSize.height)
        let aspect = crop.width / max(crop.height, 1)
        var fw = avail.width
        var fh = fw / aspect
        if fh > avail.height {
            fh = avail.height
            fw = fh * aspect
        }
        fw = fw.rounded()
        fh = fh.rounded()
        frameRect = CGRect(
            x: ((canvas.width - fw) / 2).rounded(), y: ((canvas.height - fh) / 2).rounded(),
            width: fw, height: fh)
        let radius = min(CGFloat(edit.style.cornerRadius) * minSide / 1080, min(fw, fh) / 2)
        backdrop = Backdrop.backdrop(style: edit.style, canvas: canvas, frame: frameRect, radius: radius)
        mask = Backdrop.mask(canvas: canvas, frame: frameRect, radius: radius)
    }

    /// The pointer picture at a moment: the recorded one, or the chosen style's version of the same shape.
    func pointerSprite(at t: Double) -> CursorSprite? {
        let recorded = cursors[track.cursorID(at: t)] ?? cursors[0]
        guard !styleSprites.isEmpty else { return recorded }
        return styleSprites[recorded?.kind ?? .arrow] ?? styleSprites[.arrow]
    }

    func isClip(_ t: Double) -> Bool { clipRanges.contains { $0.contains(t) } }

    /// The part of the picture shown without zoom: the crop, or all of an added video.
    func shownRegion(at t: Double) -> CGRect {
        guard isClip(t), style.isCropped else { return crop }
        let W = sourceSize.width, H = sourceSize.height, a = crop.width / max(crop.height, 1)
        let w = max(W, H * a), h = w / a
        return CGRect(x: (W - w) / 2, y: (H - h) / 2, width: w, height: h)
    }

    /// Where a point of the recording (pixels, measured from the bottom-left) lands on the canvas
    /// at recording time `t`, after zoom and padding.
    func canvasTransform(at t: Double) -> CGAffineTransform {
        let W = sourceSize.width, H = sourceSize.height
        let cam = camera(at: t)
        // Only the cropped part is shown; zooms look around inside it.
        let C = shownRegion(at: t)
        let vw = C.width / CGFloat(cam.scale), vh = C.height / CGFloat(cam.scale)
        let cx = min(max(CGFloat(cam.cx) * W, C.minX + vw / 2), C.maxX - vw / 2)
        let cy = min(max(CGFloat(1 - cam.cy) * H, C.minY + vh / 2), C.maxY - vh / 2)
        let F = frameRect
        let sx = F.width / vw, sy = F.height / vh
        return CGAffineTransform(translationX: F.minX - (cx - vw / 2) * sx, y: F.minY - (cy - vh / 2) * sy).scaledBy(x: sx, y: sy)
    }

    /// A box on the recording (share of the picture, top-left origin) as a share of the canvas.
    func canvasRect(forSource r: CGRect, at t: Double) -> CGRect {
        let W = sourceSize.width, H = sourceSize.height
        let px = CGRect(x: r.minX * W, y: (1 - r.maxY) * H, width: r.width * W, height: r.height * H)
        let c = px.applying(canvasTransform(at: t))
        return CGRect(x: c.minX / canvas.width, y: 1 - c.maxY / canvas.height,
                      width: c.width / canvas.width, height: c.height / canvas.height)
    }

    /// A point on the canvas (share, top-left origin) as a point on the recording (share, top-left origin).
    func sourcePoint(forCanvas p: CGPoint, at t: Double) -> CGPoint {
        let c = CGPoint(x: p.x * canvas.width, y: (1 - p.y) * canvas.height)
        let s = c.applying(canvasTransform(at: t).inverted())
        return CGPoint(x: s.x / sourceSize.width, y: 1 - s.y / sourceSize.height)
    }

    func sourceTime(_ t: Double) -> Double {
        guard !timeMap.isEmpty else { return t }
        for e in timeMap where t < e.out + e.length {
            return e.source + max(0, t - e.out) * e.speed
        }
        let last = timeMap[timeMap.count - 1]
        return last.source + last.length * last.speed
    }

    /// Right after a cut the pointer (and camera) glide from where they were before
    /// the cut to where they are after it, instead of jumping.
    private func blended(_ t: Double, _ value: (Double) -> (x: Double, y: Double)) -> (x: Double, y: Double) {
        let now = value(t)
        let half = Self.joinBlend / 2
        for j in joins {
            // The glide starts before the cut and finishes after it, with one smooth curve
            // across both sides, so the pointer is already on its way when the cut happens.
            let a = value(j.from), b = value(j.to)
            let dx = b.x - a.x, dy = b.y - a.y
            if t > j.from - half && t <= j.from {
                let s = Self.ease((t - (j.from - half)) / Self.joinBlend)
                return (now.x + dx * s, now.y + dy * s)
            }
            if t >= j.to && t < j.to + half {
                let s = Self.ease(0.5 + (t - j.to) / Self.joinBlend)
                return (now.x - dx * (1 - s), now.y - dy * (1 - s))
            }
        }
        return now
    }

    func cursorPosition(at t: Double) -> (x: Double, y: Double) {
        // "Stop cursor movement at the end": hold still for the last few seconds.
        let t = style.stopCursorAtEnd > 0.01 ? min(t, max(firstKept, lastKept - style.stopCursorAtEnd)) : t
        let p = blended(t) { self.track.position(at: $0) }
        // "Loop pointer position": glide back to where the pointer started as the video ends.
        guard style.loopCursor, t > lastKept - Self.loopLength else { return p }
        let home = track.position(at: firstKept)
        let f = Self.ease((t - (lastKept - Self.loopLength)) / Self.loopLength)
        return (p.x + (home.x - p.x) * f, p.y + (home.y - p.y) * f)
    }

    /// Pointer angle in degrees (counter-clockwise), including the lean while moving.
    func cursorAngle(at t: Double) -> Double {
        var angle = style.cursorRotation
        if style.tiltWhileMoving {
            let a = cursorPosition(at: t - 0.04), b = cursorPosition(at: t + 0.04)
            let vx = (b.x - a.x) / 0.08                    // screen widths per second
            // Moving right leans the pointer to the right (clockwise).
            angle -= max(-28, min(28, vx * 40 * style.tiltAmount))
        }
        return angle
    }

    /// Pointer opacity: fades out while idle when that option is on (never during a click).
    func cursorOpacity(at t: Double) -> Double {
        if isClip(t) { return 0 }
        guard style.hideIdleCursor else { return 1 }
        if clickTimes.contains(where: { abs(t - $0) < 0.6 }) { return 1 }
        return track.idleOpacity(at: t)
    }
    func cameraTarget(at t: Double) -> (x: Double, y: Double) { blended(t) { self.track.camera(at: $0) } }

    private static func ease(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return x * x * x * (x * (6 * x - 15) + 10)
    }

    /// Zoom level and the normalized point the camera centers on.
    func camera(at t: Double) -> (scale: Double, cx: Double, cy: Double) {
        var weight = 0.0
        var scale = 1.0
        var active: ZoomSegment?
        // Zooms are timed on the finished video's clock, so a zoom that starts or ends inside
        // a removed part still eases in and out smoothly instead of snapping at the cut.
        let o = editLayout.outputTime(forSource: t)
        for z in zooms {
            let zs = editLayout.outputTime(forSource: z.start), ze = editLayout.outputTime(forSource: z.end)
            let len = ze - zs
            guard len > 0.05 else { continue }
            let d = min(style.zoomAnimation.transition, len / 2)
            let w = Self.ease(min((o - zs) / d, (ze - o) / d))
            scale = max(scale, 1 + (z.scale - 1) * w)
            if w > weight {
                weight = w
                active = z
            }
        }
        guard weight > 0, track.hasData else { return (1, 0.5, 0.5) }
        // A zoom that does not follow stays on where the pointer was as it zoomed in.
        let c: (x: Double, y: Double)
        if let z = active, !z.follow {
            let anchor = track.position(at: min(z.start + 0.5, z.end))
            c = (min(max(z.fixedX ?? anchor.x, 0), 1), min(max(z.fixedY ?? anchor.y, 0), 1))
        } else {
            c = cameraTarget(at: t)
        }
        return (scale, 0.5 + (c.x - 0.5) * weight, 0.5 + (c.y - 0.5) * weight)
    }

    /// 0…1 while the mouse button is going down and coming back up.
    func pressAmount(at t: Double) -> Double {
        var m = 0.0
        for c in clickTimes {
            let d = t - c
            if d > -0.06 && d < 0.24 {
                m = max(m, d < 0 ? (d + 0.06) / 0.06 : 1 - d / 0.24)
            }
        }
        return m
    }
}

struct TimeMapEntry {
    /// Start in the finished video, start in the recording, length in the finished video.
    let out: Double
    let source: Double
    let length: Double
    let speed: Double
}

final class SceneBox {
    private let lock = NSLock()
    private var _scene: RenderScene
    init(_ scene: RenderScene) { _scene = scene }
    var scene: RenderScene {
        get { lock.lock(); defer { lock.unlock() }; return _scene }
        set { lock.lock(); _scene = newValue; lock.unlock() }
    }
}

enum SceneBuilder {
    private static var styleCache: [String: CursorSprite] = [:]
    private static let styleLock = NSLock()

    /// Pointer artwork for the chosen style (nil = use the recorded pointer).
    static func styleSprite(for style: StyleSettings, kind wanted: CursorKind = .arrow) -> CursorSprite? {
        let key: String
        // "Always use pointer cursor": the arrow everywhere, whatever the recording showed.
        let kind = style.alwaysPointer ? .arrow : wanted
        switch style.cursorStyle {
        case .system: key = style.alwaysPointer ? "arrow" : ""
        default:
            key = style.cursorStyle.rawValue + "-" + kind.rawValue + "-" + style.cursorVariant.rawValue
                + (parseHexColor(style.cursorColor).map { "-\(hexString(rgb: $0.rgb, alpha: $0.alpha))" } ?? "")
                + (parseHexColor(style.cursorStroke).map { "-s\(hexString(rgb: $0.rgb))" } ?? "")
        }
        guard !key.isEmpty else { return nil }
        styleLock.lock()
        defer { styleLock.unlock() }
        if let hit = styleCache[key] { return hit }
        // Dragging through the colour picker makes many one-off pictures; don't keep them all.
        if styleCache.count > 80 { styleCache.removeAll() }
        guard var sprite = makeSprite(key, style: style.cursorStyle, kind: kind, colors: colors(for: style)) else { return nil }
        // A see-through colour: fade the finished pointer as a whole (so 3D sides don't show through the face).
        if let picked = parseHexColor(style.cursorColor), picked.alpha < 0.999, style.cursorStyle.hasVariants {
            sprite = CursorSprite(
                image: sprite.image.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(picked.alpha))
                ]),
                hotX: sprite.hotX, hotY: sprite.hotY, pointWidth: sprite.pointWidth, kind: kind)
        }
        sprite.kind = kind
        styleCache[key] = sprite
        return sprite
    }

    private static func sprite(fromPNG data: Data, hotX: Double, hotY: Double, pointWidth: Double) -> CursorSprite? {
        guard let img = CIImage(data: data) else { return nil }
        return CursorSprite(image: img, hotX: hotX, hotY: hotY, pointWidth: pointWidth)
    }

    private static func polygon(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: pts)
        path.closeSubpath()
        return path
    }

    // Shapes are drawn in a 20 × 28 point box with y running upward; the tip is the hot spot.
    private static let box = CGSize(width: 20, height: 28)
    private static let arrowPts: [CGPoint] = [
        CGPoint(x: 2, y: 26), CGPoint(x: 2, y: 7), CGPoint(x: 7, y: 12), CGPoint(x: 10.5, y: 4.5),
        CGPoint(x: 13.5, y: 6), CGPoint(x: 10, y: 13.5), CGPoint(x: 16.5, y: 13.5),
    ]
    /// A classic pixel arrow: X = outline, . = fill.
    private static let pixelRows = [
        "X           ", "XX          ", "X.X         ", "X..X        ", "X...X       ", "X....X      ",
        "X.....X     ", "X......X    ", "X.......X   ", "X........X  ", "X.........X ", "X......XXXXX",
        "X...X..X    ", "X..XX..X    ", "X.X  X..X   ", "XX   X..X   ", "X     X..X  ", "      X..X  ",
        "       XX   ",
    ]

    /// A pointing hand made of pixels: X = outline, . = fill.
    private static let handRows = [
        "    XX          ", "   X..X         ", "   X..X         ", "   X..X         ",
        "   X..XXX       ", "   X..X..XXX    ", "   X..X..X..XX  ", "XX X..X..X..X.X ",
        "X..X..........X ", "X...X.........X ", " X............X ", "  X...........X ",
        "  X...........X ", "   X.........X  ", "   X.........X  ", "    X.......X   ",
        "    X.......X   ", "    XXXXXXXXX   ",
    ]

    /// A text cursor (I-beam) made of pixels: X = outline, . = fill.
    private static let ibeamRows = [
        "XXX XXX", "X..X..X", "XXX.XXX", "  X.X  ", "  X.X  ", "  X.X  ", "  X.X  ", "  X.X  ",
        "  X.X  ", "  X.X  ", "  X.X  ", "  X.X  ", "  X.X  ", "  X.X  ", "XXX.XXX", "X..X..X",
        "XXX XXX",
    ]

    /// Colours for the drawn styles: face, outline, the extruded sides of 3D styles, and grid lines.
    struct CursorColors {
        var fill: UInt32, edge: UInt32, side: UInt32, grid: UInt32
        /// The face of the flat styles (the dark variant uses a deeper black there).
        var flatFill: UInt32
        /// A dark face needs a light ring on the Dot style.
        var isDark: Bool
        var isWhite: Bool
        /// A stroke colour was picked (used as is, also for the Dot's ring).
        var customEdge = false
    }

    private static func palette(_ v: CursorVariant) -> CursorColors {
        switch v {
        case .light: return CursorColors(fill: 0xFFFFFF, edge: 0x1F2330, side: 0x262A36, grid: 0xC9CDD6, flatFill: 0xFFFFFF, isDark: false, isWhite: true)
        case .dark: return CursorColors(fill: 0x2B2E36, edge: 0xF2F3F5, side: 0x0B0C0F, grid: 0x41454F, flatFill: 0x111214, isDark: true, isWhite: false)
        case .pink: return CursorColors(fill: 0xF8B3EF, edge: 0xC2259F, side: 0xD43DC6, grid: 0xE47FDA, flatFill: 0xF8B3EF, isDark: false, isWhite: false)
        case .blue: return CursorColors(fill: 0xA9CDFF, edge: 0x1E4FB0, side: 0x2E6BDB, grid: 0x76A3EC, flatFill: 0xA9CDFF, isDark: false, isWhite: false)
        }
    }

    /// The pointer's colours: a picked colour if there is one, otherwise the chosen variant.
    /// From one picked colour the outline, 3D sides and grid are worked out so it always reads well.
    static func colors(for style: StyleSettings) -> CursorColors {
        var c = fillColors(for: style)
        if let stroke = parseHexColor(style.cursorStroke) {
            c.edge = stroke.rgb
            c.customEdge = true
            let (r1, g1, b1) = rgbComponents(c.fill), (r2, g2, b2) = rgbComponents(stroke.rgb)
            c.grid = packRGB(r1 + (r2 - r1) * 0.35, g1 + (g2 - g1) * 0.35, b1 + (b2 - b1) * 0.35)
        }
        return c
    }

    private static func fillColors(for style: StyleSettings) -> CursorColors {
        guard let picked = parseHexColor(style.cursorColor) else { return palette(style.cursorVariant) }
        let c = picked.rgb
        let (r, g, b) = rgbComponents(c)
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        func scale(_ hex: UInt32, _ f: CGFloat) -> UInt32 {
            let (r, g, b) = rgbComponents(hex)
            return packRGB(r * f, g * f, b * f)
        }
        func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> UInt32 {
            let (r1, g1, b1) = rgbComponents(a), (r2, g2, b2) = rgbComponents(b)
            return packRGB(r1 + (r2 - r1) * t, g1 + (g2 - g1) * t, b1 + (b2 - b1) * t)
        }
        let dark = lum < 0.25
        let edge: UInt32 = dark ? 0xF2F3F5 : (lum > 0.85 ? 0x1F2330 : scale(c, 0.45))
        let side: UInt32 = dark ? scale(c, 0.45) : scale(c, 0.78)
        return CursorColors(fill: c, edge: edge, side: side, grid: mix(c, dark ? 0x000000 : edge, 0.28),
                            flatFill: c, isDark: dark, isWhite: lum > 0.97)
    }

    private static func packRGB(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UInt32 {
        func q(_ v: CGFloat) -> UInt32 { UInt32(min(max(v, 0), 1) * 255 + 0.5) }
        return (q(r) << 16) | (q(g) << 8) | q(b)
    }

    /// Pixel art drawn flat (the Pixel style's hand and text pointers).
    private static func makeFlatPixel(rows: [String], cell: CGFloat, colors c: CursorColors, hot: (col: CGFloat, row: CGFloat)) -> CursorSprite? {
        let cols = CGFloat(rows.map(\.count).max() ?? 0), lines = CGFloat(rows.count)
        let size = CGSize(width: cols * cell + 2, height: lines * cell + 2)
        let scale: CGFloat = 4
        guard let ctx = Backdrop.makeContext(CGSize(width: size.width * scale, height: size.height * scale)) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setShouldAntialias(false)
        let left: CGFloat = 1, top = size.height - 1
        for (r, row) in rows.enumerated() {
            for (col, ch) in row.enumerated() where ch != " " {
                ctx.setFillColor(Backdrop.color(ch == "X" ? c.edge : c.flatFill))
                ctx.fill(CGRect(x: left + CGFloat(col) * cell, y: top - CGFloat(r + 1) * cell, width: cell, height: cell))
            }
        }
        guard let cg = ctx.makeImage() else { return nil }
        let hx = left + hot.col * cell, hy = top - hot.row * cell
        return CursorSprite(
            image: CIImage(cgImage: cg),
            hotX: Double(hx / size.width), hotY: Double((size.height - hy) / size.height),
            pointWidth: Double(size.width))
    }

    /// Pixel art pushed out into a block: the side walls are drawn first, stepping back
    /// toward the lower right, then the face on top with a fine grid between the pixels.
    private static func make3D(rows: [String], cell: CGFloat, colors c: CursorColors, hot: (col: CGFloat, row: CGFloat)) -> CursorSprite? {
        let cols = CGFloat(rows.map(\.count).max() ?? 0), lines = CGFloat(rows.count)
        let depth = cell * 2.4
        let size = CGSize(width: cols * cell + depth + 3, height: lines * cell + depth + 3)
        let scale: CGFloat = 4
        guard let ctx = Backdrop.makeContext(CGSize(width: size.width * scale, height: size.height * scale)) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        let left: CGFloat = 1, top = size.height - 1
        func rect(_ r: Int, _ col: Int, dx: CGFloat = 0, dy: CGFloat = 0) -> CGRect {
            CGRect(x: left + CGFloat(col) * cell + dx, y: top - CGFloat(r + 1) * cell - dy, width: cell, height: cell)
        }
        var cells: [(Int, Int, Character)] = []
        for (r, row) in rows.enumerated() {
            for (col, ch) in row.enumerated() where ch != " " { cells.append((r, col, ch)) }
        }
        // Soft shadow under the block.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: depth * 0.6, height: -depth * 0.8), blur: 3, color: Backdrop.color(0x000000, 0.35))
        ctx.setFillColor(Backdrop.color(c.side))
        for (r, col, _) in cells { ctx.fill(rect(r, col, dx: depth, dy: depth)) }
        ctx.restoreGState()
        // Side walls: deepest layer darkest.
        let steps = Int(depth / 0.2)
        for i in stride(from: steps, through: 1, by: -1) {
            let d = CGFloat(i) * 0.2
            let shade = 0.55 + 0.45 * (1 - CGFloat(i) / CGFloat(steps))
            let (sr, sg, sb) = rgbComponents(c.side)
            ctx.setFillColor(CGColor(colorSpace: Backdrop.sRGB, components: [sr * shade, sg * shade, sb * shade, 1])!)
            for (r, col, _) in cells { ctx.fill(rect(r, col, dx: d, dy: d)) }
        }
        // Face.
        for (r, col, ch) in cells {
            ctx.setFillColor(Backdrop.color(ch == "X" ? c.edge : c.fill))
            ctx.fill(rect(r, col))
        }
        ctx.setStrokeColor(Backdrop.color(c.grid, 0.9))
        ctx.setLineWidth(0.12)
        for (r, col, ch) in cells where ch != "X" { ctx.stroke(rect(r, col).insetBy(dx: 0.06, dy: 0.06)) }
        guard let cg = ctx.makeImage() else { return nil }
        let hx = left + hot.col * cell, hy = top - hot.row * cell
        return CursorSprite(
            image: CIImage(cgImage: cg),
            hotX: Double(hx / size.width), hotY: Double((size.height - hy) / size.height),
            pointWidth: Double(size.width))
    }

    private static func makeSprite(_ key: String, style: CursorStyle, kind: CursorKind, colors: CursorColors) -> CursorSprite? {
        // Pixel shapes for each kind of pointer, with the hot spot (column, row).
        let pixelArrow = (rows: pixelRows, hot: (col: CGFloat(0.2), row: CGFloat(0.2)))
        let pixelHand = (rows: handRows, hot: (col: CGFloat(5), row: CGFloat(0.2)))
        let pixelText = (rows: ibeamRows, hot: (col: CGFloat(3.5), row: CGFloat(8.5)))
        if style == .pixel3d {
            let shape = kind == .hand ? pixelHand : kind == .text ? pixelText : pixelArrow
            return make3D(rows: shape.rows, cell: kind == .hand ? 1.3 : 1.45, colors: colors, hot: shape.hot)
        }
        if style == .hand3d {
            let shape = kind == .text ? pixelText : pixelHand
            return make3D(rows: shape.rows, cell: kind == .text ? 1.45 : 1.3, colors: colors, hot: shape.hot)
        }
        if style == .pixel && kind != .arrow {
            let shape = kind == .hand ? pixelHand : pixelText
            return makeFlatPixel(rows: shape.rows, cell: kind == .hand ? 1.3 : 1.45, colors: colors, hot: shape.hot)
        }
        if style == .white && kind != .arrow {
            return CursorShapes.recolored(CursorShapes.system(kind), fill: colors.flatFill, edge: colors.edge, outlineOnly: false)
        }
        if key == "arrow" {
            guard let c = CursorTracker.render(cursor: .arrow, id: -1) else { return nil }
            return sprite(fromPNG: c.png, hotX: c.hotX, hotY: c.hotY, pointWidth: c.width)
        }
        let fill = Backdrop.color(colors.flatFill)
        let edge = Backdrop.color(colors.edge)
        let scale: CGFloat = 4
        guard let ctx = Backdrop.makeContext(CGSize(width: box.width * scale, height: box.height * scale)) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        let shadow = Backdrop.color(0x000000, 0.45)
        var hot = CGPoint(x: 2, y: 26)

        func fillAndEdge(_ path: CGPath, width: CGFloat) {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -0.8), blur: 2, color: shadow)
            ctx.addPath(path)
            ctx.setFillColor(fill)
            ctx.fillPath()
            ctx.restoreGState()
            ctx.addPath(path)
            ctx.setStrokeColor(edge)
            ctx.setLineWidth(width)
            ctx.strokePath()
        }

        switch style {
        case .white: fillAndEdge(polygon(arrowPts), width: 1.3)
        case .pixel:
            let cell: CGFloat = 1.45
            let top = box.height - 1
            ctx.setShouldAntialias(false)
            for (r, row) in pixelRows.enumerated() {
                for (c, ch) in row.enumerated() where ch != " " {
                    ctx.setFillColor(ch == "X" ? edge : fill)
                    ctx.fill(CGRect(x: 1 + CGFloat(c) * cell, y: top - CGFloat(r + 1) * cell, width: cell, height: cell))
                }
            }
            hot = CGPoint(x: 1, y: top)
        default:
            return nil
        }
        guard let cg = ctx.makeImage() else { return nil }
        return CursorSprite(
            image: CIImage(cgImage: cg),
            hotX: Double(hot.x / box.width), hotY: Double((box.height - hot.y) / box.height),
            pointWidth: Double(box.width))
    }

    static func loadSprites(dir: URL, rec: RecordingInfo) -> [Int: CursorSprite] {
        var out: [Int: CursorSprite] = [:]
        for c in rec.cursors {
            let url = dir.appendingPathComponent("cursors").appendingPathComponent(c.file)
            guard let img = CIImage(contentsOf: url), img.extent.width > 0 else { continue }
            out[c.id] = CursorSprite(image: img, hotX: c.hotX, hotY: c.hotY, pointWidth: c.width,
                                     kind: CursorShapes.classify(fileAt: url))
        }
        return out
    }
}

// MARK: - Renderer

final class FrameRenderer {
    static let shared = FrameRenderer()
    private let context: CIContext
    private let outputSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    init() {
        context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            .cacheIntermediates: false,
        ])
    }

    func compose(source: CIImage, camera: CIImage? = nil, time outputTime: Double, scene: RenderScene) -> CIImage {
        let t = scene.sourceTime(outputTime)
        let W = scene.sourceSize.width, H = scene.sourceSize.height
        var img = source
        if abs(source.extent.width - W) > 1 || abs(source.extent.height - H) > 1,
           source.extent.width > 0, source.extent.height > 0 {
            img = source.transformed(by: CGAffineTransform(
                scaleX: W / source.extent.width, y: H / source.extent.height))
        }

        // Hide private information first, so the blur sits on the recording itself (and zooms with it).
        if !scene.blurs.isEmpty {
            img = BlurRenderer.apply(img.cropped(to: CGRect(x: 0, y: 0, width: W, height: H)),
                                     regions: scene.blurs, t: t, width: W, height: H)
        }
        // Arrows and boxes sit on the recording too, so they point at the same thing while zoomed.
        if scene.notes.contains(where: { $0.kind != .text }) {
            img = OverlayRenderer.drawOnRecording(img.cropped(to: CGRect(x: 0, y: 0, width: W, height: H)),
                                                  notes: scene.notes, t: t, width: W, height: H)
        }

        // Click effect: a disc or ring that grows and fades where the click happened.
        if scene.style.clickEffect != .none {
            for c in scene.clicks where t >= c.t && t < c.t + 0.45 {
                let f = (t - c.t) / 0.45
                let unit = CGFloat(scene.pixelScale * max(scene.style.cursorSize, 1))
                let radius = unit * CGFloat(10 + 26 * (1 - pow(1 - f, 2)))
                let center = CGPoint(x: CGFloat(c.x) * W, y: CGFloat(1 - c.y) * H)
                let alpha = CGFloat((1 - f) * 0.55)
                func disc(_ r: CGFloat, _ a: CGFloat) -> CIImage {
                    CIFilter(name: "CIRadialGradient", parameters: [
                        "inputCenter": CIVector(cgPoint: center),
                        "inputRadius0": max(r - 1.5, 0), "inputRadius1": r,
                        "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: a),
                        "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 0),
                    ])!.outputImage!.cropped(to: CGRect(
                        x: center.x - r - 2, y: center.y - r - 2, width: 2 * r + 4, height: 2 * r + 4))
                }
                var mark = disc(radius, alpha)
                if scene.style.clickEffect == .ripple {
                    // A ring: the disc with a smaller disc punched out of it.
                    mark = disc(radius, min(alpha * 1.6, 1))
                        .applyingFilter("CISourceOutCompositing", parameters: [
                            kCIInputBackgroundImageKey: disc(max(radius - unit * 3, 1), 1)
                        ])
                }
                img = mark.composited(over: img)
            }
        }

        let opacity = scene.cursorOpacity(at: t)
        if scene.style.showCursor, scene.track.hasData, opacity > 0.01 {
            let p = scene.cursorPosition(at: t)
            if p.x > -0.1, p.x < 1.1, p.y > -0.1, p.y < 1.1,
               let sprite = scene.pointerSprite(at: t) {
                let press = scene.pressAmount(at: t)
                let k = CGFloat(
                    scene.pixelScale * scene.style.cursorSize * (1 - 0.16 * press) * sprite.pointWidth)
                    / sprite.image.extent.width
                let hx = CGFloat(sprite.hotX) * sprite.image.extent.width * k
                let hy = CGFloat(1 - sprite.hotY) * sprite.image.extent.height * k
                let angle = scene.cursorAngle(at: t)
                // Scale, then turn around the hot spot, then move into place.
                var tf = CGAffineTransform(scaleX: k, y: k).translatedBy(x: 0, y: 0)
                tf = tf.concatenating(CGAffineTransform(translationX: -hx, y: -hy))
                if abs(angle) > 0.05 { tf = tf.concatenating(CGAffineTransform(rotationAngle: CGFloat(angle * .pi / 180))) }
                tf = tf.concatenating(CGAffineTransform(translationX: CGFloat(p.x) * W, y: CGFloat(1 - p.y) * H))
                var pointer = sprite.image.transformed(by: tf, highQualityDownsample: true)
                if opacity < 0.99 {
                    pointer = pointer.applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity))
                    ])
                }
                img = pointer.composited(over: img)
            }
        }
        img = img.cropped(to: CGRect(x: 0, y: 0, width: W, height: H))

        let shown = scene.shownRegion(at: t)
        if !img.extent.insetBy(dx: -1, dy: -1).contains(shown) {
            // An added video of another shape than the crop: soft edges instead of empty ones.
            img = img.composited(over: img.clampedToExtent().applyingGaussianBlur(sigma: Double(H) / 30).cropped(to: shown))
        }
        let F = scene.frameRect
        let tf = scene.canvasTransform(at: t)
        let video = img.transformed(by: tf, highQualityDownsample: true).cropped(to: F)

        let framed = video.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: scene.backdrop,
            kCIInputMaskImageKey: scene.mask,
        ]).cropped(to: CGRect(origin: .zero, size: scene.canvas))
        // The camera sits on top of the video, so zooms and padding never change it.
        var result = framed
        if let camera, !scene.isClip(t) {
            let look = CameraOverlay.look(style: scene.style, segments: scene.cameraSegments, at: t)
            result = CameraOverlay.draw(camera, over: framed, style: scene.style, look: look, canvas: scene.canvas)
        }
        // Text, captions and keys go on top of everything.
        result = OverlayRenderer.drawOnCanvas(result, scene: scene, t: t)
        return result.cropped(to: CGRect(origin: .zero, size: scene.canvas))
    }

    func render(source: CVPixelBuffer, camera: CVPixelBuffer? = nil, time: Double, scene: RenderScene, to output: CVPixelBuffer) {
        let image = compose(source: CIImage(cvPixelBuffer: source), camera: camera.map { CIImage(cvPixelBuffer: $0) },
                            time: time, scene: scene)
        context.render(
            image, to: output,
            bounds: CGRect(origin: .zero, size: scene.canvas), colorSpace: outputSpace)
    }
}

// MARK: - AVFoundation compositor

final class ReelInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    /// The camera track, if the recording has one.
    let cameraTrackID: CMPersistentTrackID?
    let box: SceneBox

    init(timeRange: CMTimeRange, trackID: CMPersistentTrackID, cameraTrackID: CMPersistentTrackID? = nil, box: SceneBox) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.cameraTrackID = cameraTrackID
        self.box = box
        requiredSourceTrackIDs = [NSNumber(value: trackID)] + (cameraTrackID.map { [NSNumber(value: $0)] } ?? [])
    }
}

final class ReelCompositor: NSObject, AVVideoCompositing {
    private let queue = DispatchQueue(label: "adzstudio.compositor", qos: .userInteractive)

    private static let attrs: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    var sourcePixelBufferAttributes: [String: any Sendable]? { Self.attrs }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { Self.attrs }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let inst = request.videoCompositionInstruction as? ReelInstruction,
                  let src = request.sourceFrame(byTrackID: inst.trackID),
                  let out = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "AdzStudio", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not render a frame."
                ]))
                return
            }
            let cam = inst.cameraTrackID.flatMap { request.sourceFrame(byTrackID: $0) }
            FrameRenderer.shared.render(
                source: src, camera: cam, time: request.compositionTime.seconds, scene: inst.box.scene, to: out)
            request.finish(withComposedVideoFrame: out)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}
}

func makeVideoComposition(
    duration: CMTime, trackID: CMPersistentTrackID, box: SceneBox, fps: Int32, cameraTrackID: CMPersistentTrackID? = nil
) -> AVMutableVideoComposition {
    let c = AVMutableVideoComposition()
    c.customVideoCompositorClass = ReelCompositor.self
    c.renderSize = box.scene.canvas
    c.frameDuration = CMTime(value: 1, timescale: fps)
    c.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    c.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    c.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    let range = CMTimeRange(start: .zero, duration: duration + CMTime(seconds: 5, preferredTimescale: 600))
    c.instructions = [ReelInstruction(timeRange: range, trackID: trackID, cameraTrackID: cameraTrackID, box: box)]
    return c
}

// MARK: - Export

enum Exporter {
    /// Joins the kept stretches of the recording into one continuous asset.
    static func assemble(
        asset: AVAsset, slices: [SliceLayout], clickTimes: [Double] = [], clickSound: URL? = nil, clickVolume: Double = 1,
        camera: AVAsset? = nil, sounds: [PlacedSound] = []
    ) async throws -> (asset: AVAsset, trackID: CMPersistentTrackID, map: [TimeMapEntry], sound: AssembledSound, cameraTrackID: CMPersistentTrackID?) {
        func fail(_ message: String) -> NSError {
            NSError(domain: "AdzStudio", code: 4, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw fail("This recording has no video.")
        }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        // Crash-saved movies report only their first block as the length; use the video track's real end.
        let movieLength = try await asset.load(.duration)
        let trackEnd = (try? await video.load(.timeRange))?.end ?? .zero
        let total = CMTimeCompare(trackEnd, movieLength) > 0 ? trackEnd : movieLength
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw fail("Could not prepare the video for export.")
        }
        let aTracks = audio.map { _ in
            comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        }
        // The camera follows the same cuts and speed changes as the screen.
        let camSource = try? await camera?.loadTracks(withMediaType: .video).first
        let camEnd = (try? await camSource?.load(.timeRange))?.end ?? .zero
        let camTrack = camSource == nil ? nil : comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var map: [TimeMapEntry] = []
        for slice in slices {
            let start = CMTime(seconds: max(0, slice.piece.start), preferredTimescale: 600)
            let end = CMTimeMinimum(CMTime(seconds: slice.piece.end, preferredTimescale: 600), total)
            guard end > start else { continue }
            let range = CMTimeRange(start: start, end: end)
            try vTrack.insertTimeRange(range, of: video, at: cursor)
            if let camSource, let camTrack {
                let ce = CMTimeMinimum(end, camEnd)
                if ce > start { try? camTrack.insertTimeRange(CMTimeRange(start: start, end: ce), of: camSource, at: cursor) }
            }
            for (i, src) in audio.enumerated() {
                try? aTracks[i]?.insertTimeRange(range, of: src, at: cursor)
            }
            var outDuration = range.duration
            let speed = max(slice.piece.speed, 0.1)
            if abs(speed - 1) > 0.001 {
                outDuration = CMTime(seconds: range.duration.seconds / speed, preferredTimescale: 600)
                comp.scaleTimeRange(CMTimeRange(start: cursor, duration: range.duration), toDuration: outDuration)
            }
            map.append(TimeMapEntry(
                out: cursor.seconds, source: start.seconds, length: outDuration.seconds, speed: speed))
            cursor = cursor + outDuration
        }
        guard !map.isEmpty else { throw fail("Nothing is left to export — every piece has been removed.") }

        var sound = AssembledSound(recording: aTracks.compactMap { $0?.trackID })
        // Music and voice-overs: each on its own track, never longer than the video.
        for s in sounds {
            let asset = AVURLAsset(url: s.url)
            guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                  let whole = try? await source.load(.timeRange) else { continue }
            let at = CMTime(seconds: s.at, preferredTimescale: 600)
            let from = whole.start + CMTime(seconds: s.offset, preferredTimescale: 600)
            let length = CMTimeMinimum(CMTime(seconds: s.length, preferredTimescale: 600), CMTimeMinimum(cursor - at, whole.end - from))
            guard length.seconds > 0.02,
                  let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try track.insertTimeRange(CMTimeRange(start: from, duration: length), of: source, at: at)
            sound.added.append((s.id, track.trackID, at.seconds, length.seconds))
        }

        // Click sounds: one short sample placed at every click, on its own audio track.
        if let clickSound, !clickTimes.isEmpty {
            let sample = AVURLAsset(url: clickSound)
            if let source = try? await sample.loadTracks(withMediaType: .audio).first,
               let length = try? await sample.load(.duration),
               let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                var lastEnd = CMTime.zero
                for t in clickTimes.sorted() {
                    let at = CMTime(seconds: t, preferredTimescale: 600)
                    guard at >= lastEnd, at + length <= cursor else { continue }
                    try? track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: source, at: at)
                    lastEnd = at + length
                }
                sound.clicks = (track.trackID, clickVolume)
            }
        }
        return (comp, vTrack.trackID, map, sound, camTrack?.trackID)
    }

    static func export(
        asset: AVAsset, composition: AVVideoComposition, range: CMTimeRange, to url: URL,
        audioMix: AVAudioMix? = nil,
        onSession: (AVAssetExportSession) -> Void = { _ in }
    ) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "AdzStudio", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Export is not available for this recording."
            ])
        }
        try? FileManager.default.removeItem(at: url)
        session.videoComposition = composition
        if let audioMix { session.audioMix = audioMix }
        session.timeRange = range
        session.shouldOptimizeForNetworkUse = true
        session.audioTimePitchAlgorithm = .spectral
        onSession(session)
        // Cancelled before writing began: don't start at all.
        try Task.checkCancellation()
        // Cancelled while writing: stop the session straight away.
        try await withTaskCancellationHandler {
            try await session.export(to: url, as: .mp4)
        } onCancel: {
            session.cancelExport()
        }
        try Task.checkCancellation()
    }
}
