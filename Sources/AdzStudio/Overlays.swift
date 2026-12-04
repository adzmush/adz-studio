import AppKit
import CoreImage
import CoreText
import Foundation

// MARK: - Models

enum NoteKind: String, Codable, CaseIterable, Identifiable {
    case text, arrow, box
    var id: String { rawValue }
    var label: String {
        switch self {
        case .text: return "Text"
        case .arrow: return "Arrow"
        case .box: return "Box"
        }
    }
    var icon: String {
        switch self {
        case .text: return "textformat"
        case .arrow: return "arrow.up.right"
        case .box: return "square.dashed"
        }
    }
}

/// Text, an arrow or a box drawn on the video for a stretch of time.
/// Text sits on the finished picture (it never zooms); arrows and boxes sit on the recording, so they
/// keep pointing at the same thing while the video zooms.
struct Note: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var kind = NoteKind.text
    var text = "Your text here"
    /// Text: its centre, as a share of the picture (top-left origin).
    /// Box: its top-left corner on the recording. Arrow: where it starts on the recording.
    var x = 0.5
    var y = 0.14
    /// Box size on the recording.
    var w = 0.24
    var h = 0.14
    /// Arrow: where its point is, on the recording.
    var x2 = 0.6
    var y2 = 0.45
    var colorHex = "#FF3D9A"
    /// Text: letter height as a share of the picture's height. Arrow and box: line thickness
    /// as a share of the recording's height.
    var size = 0.05
    /// Text: on a coloured label (true) or as plain white text with a shadow (false).
    var filled = true

    init(start: Double, end: Double, kind: NoteKind) {
        self.start = start
        self.end = end
        self.kind = kind
        if kind != .text { size = 0.006 }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        kind = try c.decodeIfPresent(NoteKind.self, forKey: .kind) ?? .text
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        x = try c.decodeIfPresent(Double.self, forKey: .x) ?? 0.5
        y = try c.decodeIfPresent(Double.self, forKey: .y) ?? 0.14
        w = try c.decodeIfPresent(Double.self, forKey: .w) ?? 0.24
        h = try c.decodeIfPresent(Double.self, forKey: .h) ?? 0.14
        x2 = try c.decodeIfPresent(Double.self, forKey: .x2) ?? 0.6
        y2 = try c.decodeIfPresent(Double.self, forKey: .y2) ?? 0.45
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex) ?? "#FF3D9A"
        size = try c.decodeIfPresent(Double.self, forKey: .size) ?? (kind == .text ? 0.05 : 0.006)
        filled = try c.decodeIfPresent(Bool.self, forKey: .filled) ?? true
    }

    func isActive(at t: Double) -> Bool { t >= start - 1e-4 && t <= end + 1e-4 }
}

/// One subtitle line, in recording time.
struct CaptionLine: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
}

/// A keyboard shortcut pressed while recording.
struct KeyPress: Codable, Equatable {
    var t: Double
    var label: String
}

// MARK: - Drawing

enum OverlayRenderer {
    static let fade = 0.22
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CIImage] = [:]

    static func color(_ hex: String, alpha: CGFloat = 1) -> CGColor {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        let v = UInt32(s, radix: 16) ?? 0xFF3D9A
        return CGColor(colorSpace: space, components: [
            CGFloat((v >> 16) & 0xFF) / 255, CGFloat((v >> 8) & 0xFF) / 255, CGFloat(v & 0xFF) / 255, alpha,
        ])!
    }

    /// How visible something that shows from `a` to `b` is at `t` (fades in and out).
    static func presence(_ t: Double, _ a: Double, _ b: Double, fade f: Double = fade) -> Double {
        guard t >= a, t <= b else { return 0 }
        let len = max(b - a, 0.01)
        let ff = min(f, len / 3)
        return min(1, (t - a) / ff, (b - t) / ff)
    }

    static func ease(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return 1 - pow(1 - x, 3)
    }

    /// A block of text drawn as a picture: on a rounded label (`fill`) or plain with a shadow.
    /// Cached, since the same text is drawn on many frames.
    static func label(_ text: String, fontPx: CGFloat, weight: NSFont.Weight = .bold, ink: CGColor,
                      fill: CGColor?, maxWidth: CGFloat, radius: CGFloat? = nil) -> CIImage {
        let key = "\(text)|\(Int(fontPx * 10))|\(weight.rawValue)|\(ink.components ?? [])|\(fill?.components ?? [])|\(Int(maxWidth))"
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()

        let font = NSFont.systemFont(ofSize: fontPx, weight: weight)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        let str = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [
            .font: font, .foregroundColor: NSColor(cgColor: ink) ?? .white, .paragraphStyle: para,
        ])
        let setter = CTFramesetterCreateWithAttributedString(str)
        let padX = fill != nil ? fontPx * 0.6 : fontPx * 0.25
        let padY = fill != nil ? fontPx * 0.32 : fontPx * 0.25
        let limit = max(maxWidth - 2 * padX, fontPx * 2)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil,
                                                               CGSize(width: limit, height: .greatestFiniteMagnitude), nil)
        let tw = ceil(fit.width) + 2, th = ceil(fit.height)
        let shadowPad: CGFloat = fill == nil ? fontPx * 0.3 : 0
        let W = Int(tw + 2 * padX + 2 * shadowPad), H = Int(th + 2 * padY + 2 * shadowPad)
        guard W > 0, H > 0, let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return CIImage.empty() }
        let box = CGRect(x: shadowPad, y: shadowPad, width: tw + 2 * padX, height: th + 2 * padY)
        if let fill {
            let r = radius ?? min(box.height / 2, fontPx * 0.55)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.setFillColor(fill)
            ctx.fillPath()
        } else {
            ctx.setShadow(offset: CGSize(width: 0, height: -fontPx * 0.04), blur: fontPx * 0.18,
                          color: CGColor(colorSpace: space, components: [0, 0, 0, 0.75])!)
        }
        let path = CGPath(rect: CGRect(x: box.minX + padX - 1, y: box.minY + padY, width: tw, height: th), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        guard let cg = ctx.makeImage() else { return CIImage.empty() }
        let img = CIImage(cgImage: cg)
        lock.lock()
        if cache.count > 200 { cache.removeAll() }
        cache[key] = img
        lock.unlock()
        return img
    }

    private static func withAlpha(_ img: CIImage, _ a: Double) -> CIImage {
        guard a < 0.999 else { return img }
        return img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(a, 0)))])
    }

    /// Size of a text note on a picture of this height (in pixels), for placing handles on the preview.
    static func textSize(_ n: Note, canvas: CGSize) -> CGSize {
        textImage(n, canvas: canvas).extent.size
    }

    private static func textImage(_ n: Note, canvas: CGSize) -> CIImage {
        let fontPx = max(CGFloat(n.size) * canvas.height, 6)
        let c = color(n.colorHex)
        return label(n.text, fontPx: fontPx, ink: n.filled ? CGColor(gray: 1, alpha: 1) : c,
                     fill: n.filled ? c : nil, maxWidth: canvas.width * 0.9)
    }

    // MARK: On the recording (arrows and boxes)

    /// Draws the arrows and boxes showing at recording time `t` onto the recording picture (W×H pixels).
    static func drawOnRecording(_ img: CIImage, notes: [Note], t: Double, width W: CGFloat, height H: CGFloat) -> CIImage {
        var out = img
        for n in notes where n.kind != .text && n.isActive(at: t) {
            let a = presence(t, n.start, n.end)
            guard a > 0.001 else { continue }
            let thick = max(CGFloat(n.size) * H, 2)
            let col = color(n.colorHex)
            // Bounding box in pixels (bottom-left origin).
            let p1 = CGPoint(x: n.x * W, y: (1 - n.y) * H)
            let p2: CGPoint
            let rect: CGRect
            if n.kind == .arrow {
                p2 = CGPoint(x: n.x2 * W, y: (1 - n.y2) * H)
                rect = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
            } else {
                p2 = .zero
                rect = CGRect(x: n.x * W, y: (1 - n.y - n.h) * H, width: n.w * W, height: n.h * H)
            }
            let pad = thick * 8
            let area = rect.insetBy(dx: -pad, dy: -pad).integral
            guard area.width > 1, area.height > 1, area.width < 20000, area.height < 20000,
                  let ctx = CGContext(data: nil, width: Int(area.width), height: Int(area.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            ctx.translateBy(x: -area.minX, y: -area.minY)
            ctx.setShadow(offset: CGSize(width: 0, height: -thick * 0.4), blur: thick * 1.6,
                          color: CGColor(colorSpace: space, components: [0, 0, 0, 0.45])!)
            ctx.setStrokeColor(col)
            ctx.setFillColor(col)
            ctx.setLineWidth(thick)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            if n.kind == .arrow {
                // The arrow draws itself from its tail to its point.
                let grow = ease((t - n.start) / 0.35)
                let tip = CGPoint(x: p1.x + (p2.x - p1.x) * grow, y: p1.y + (p2.y - p1.y) * grow)
                let dx = tip.x - p1.x, dy = tip.y - p1.y
                let len = max(hypot(dx, dy), 0.001)
                let ux = dx / len, uy = dy / len
                let headL = min(thick * 4.2, len * 0.6), headW = thick * 3.4
                let base = CGPoint(x: tip.x - ux * headL, y: tip.y - uy * headL)
                ctx.move(to: p1)
                ctx.addLine(to: CGPoint(x: base.x + ux * thick * 0.5, y: base.y + uy * thick * 0.5))
                ctx.strokePath()
                ctx.move(to: tip)
                ctx.addLine(to: CGPoint(x: base.x - uy * headW, y: base.y + ux * headW))
                ctx.addLine(to: CGPoint(x: base.x + uy * headW, y: base.y - ux * headW))
                ctx.closePath()
                ctx.fillPath()
            } else {
                let r = min(thick * 2.5, rect.width / 2, rect.height / 2)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
                ctx.strokePath()
            }
            guard let cg = ctx.makeImage() else { continue }
            var mark = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: area.minX, y: area.minY))
            mark = withAlpha(mark, a)
            out = mark.composited(over: out)
        }
        return out
    }

    // MARK: On the finished picture (text, captions, keys)

    static func drawOnCanvas(_ img: CIImage, scene: RenderScene, t: Double) -> CIImage {
        let canvas = scene.canvas
        var out = img
        // Text notes.
        for n in scene.notes where n.kind == .text && n.isActive(at: t) {
            let a = presence(t, n.start, n.end)
            guard a > 0.001 else { continue }
            let label = textImage(n, canvas: canvas)
            let s = label.extent.size
            let rise = CGFloat(1 - ease((t - n.start) / fade)) * canvas.height * 0.012
            let cx = CGFloat(n.x) * canvas.width, cy = CGFloat(1 - n.y) * canvas.height
            out = withAlpha(label.transformed(by: CGAffineTransform(translationX: cx - s.width / 2, y: cy - s.height / 2 - rise)), a)
                .composited(over: out)
        }
        // Captions at the bottom.
        var bottom = canvas.height * 0.055
        if scene.style.captionsVisible, let line = scene.captions.first(where: { t >= $0.start && t <= $0.end }) {
            let a = presence(t, line.start, line.end, fade: 0.1)
            let fontPx = max(CGFloat(scene.style.captionSize) * canvas.height, 8)
            let img = label(line.text, fontPx: fontPx, weight: .semibold, ink: CGColor(gray: 1, alpha: 1),
                            fill: CGColor(gray: 0.05, alpha: 0.72), maxWidth: canvas.width * 0.78, radius: fontPx * 0.4)
            let s = img.extent.size
            out = withAlpha(img.transformed(by: CGAffineTransform(translationX: (canvas.width - s.width) / 2, y: bottom)), a)
                .composited(over: out)
            bottom += s.height + canvas.height * 0.015
        }
        // The last keyboard shortcut pressed.
        if scene.style.keysVisible, !scene.keys.isEmpty {
            let hold = 1.3
            if let i = scene.keys.lastIndex(where: { $0.t <= t }) {
                let k = scene.keys[i]
                let next = i + 1 < scene.keys.count ? scene.keys[i + 1].t : .infinity
                let end = min(k.t + hold, next)
                if t < end {
                    let a = min(1, (end - t) / 0.18, next == end ? 1 : 1)
                    let pop = 0.88 + 0.12 * ease((t - k.t) / 0.12)
                    let fontPx = max(CGFloat(scene.style.keysSize) * canvas.height, 8)
                    let img = label(k.label, fontPx: fontPx, weight: .semibold, ink: CGColor(gray: 1, alpha: 1),
                                    fill: CGColor(gray: 0.08, alpha: 0.82), maxWidth: canvas.width * 0.6, radius: fontPx * 0.45)
                    let s = img.extent.size
                    let tf = CGAffineTransform(translationX: -s.width / 2, y: -s.height / 2)
                        .concatenating(CGAffineTransform(scaleX: CGFloat(pop), y: CGFloat(pop)))
                        .concatenating(CGAffineTransform(translationX: canvas.width / 2, y: bottom + s.height / 2))
                    out = withAlpha(img.transformed(by: tf), a).composited(over: out)
                }
            }
        }
        return out
    }
}
