import AppKit
import CoreGraphics
import CoreImage

struct BackgroundBlob {
    let x: Double
    let y: Double
    let r: Double
    let color: UInt32
    let alpha: Double
}

struct BackgroundPreset: Identifiable {
    let id: String
    let name: String
    let base: [UInt32]
    let angle: Double
    let blobs: [BackgroundBlob]

    static let all: [BackgroundPreset] = [
        .init(id: "aurora", name: "Aurora", base: [0x1B1F5E, 0x0E7C86], angle: 35, blobs: [
            .init(x: 0.2, y: 0.8, r: 0.6, color: 0x7C3AED, alpha: 0.8),
            .init(x: 0.85, y: 0.25, r: 0.55, color: 0x22D3EE, alpha: 0.6),
            .init(x: 0.6, y: 0.95, r: 0.4, color: 0xF472B6, alpha: 0.45)]),
        .init(id: "sunset", name: "Sunset", base: [0xFF7A59, 0x8E2DE2], angle: 50, blobs: [
            .init(x: 0.15, y: 0.85, r: 0.6, color: 0xFFD166, alpha: 0.7),
            .init(x: 0.9, y: 0.2, r: 0.6, color: 0xFF3D81, alpha: 0.6)]),
        .init(id: "ocean", name: "Ocean", base: [0x0052D4, 0x65C7F7], angle: 30, blobs: [
            .init(x: 0.8, y: 0.8, r: 0.6, color: 0x9CECFB, alpha: 0.6),
            .init(x: 0.1, y: 0.1, r: 0.5, color: 0x1E3A8A, alpha: 0.6)]),
        .init(id: "meadow", name: "Meadow", base: [0x0BA360, 0x3CBA92], angle: 40, blobs: [
            .init(x: 0.85, y: 0.15, r: 0.6, color: 0xFDE68A, alpha: 0.55),
            .init(x: 0.1, y: 0.8, r: 0.5, color: 0x065F46, alpha: 0.6)]),
        .init(id: "candy", name: "Candy", base: [0xFF9A9E, 0xFAD0C4], angle: 45, blobs: [
            .init(x: 0.9, y: 0.9, r: 0.6, color: 0xA18CD1, alpha: 0.6),
            .init(x: 0.1, y: 0.1, r: 0.5, color: 0xFBC2EB, alpha: 0.7)]),
        .init(id: "lavender", name: "Lavender", base: [0x8E9EFC, 0xE0C3FC], angle: 60, blobs: [
            .init(x: 0.2, y: 0.2, r: 0.55, color: 0x6366F1, alpha: 0.5),
            .init(x: 0.85, y: 0.8, r: 0.5, color: 0xFDF2F8, alpha: 0.6)]),
        .init(id: "ember", name: "Ember", base: [0x200122, 0x6F0000], angle: 35, blobs: [
            .init(x: 0.8, y: 0.8, r: 0.55, color: 0xFF512F, alpha: 0.55),
            .init(x: 0.15, y: 0.2, r: 0.45, color: 0x7C2D12, alpha: 0.5)]),
        .init(id: "midnight", name: "Midnight", base: [0x0F172A, 0x1E293B], angle: 30, blobs: [
            .init(x: 0.8, y: 0.85, r: 0.6, color: 0x3B82F6, alpha: 0.35),
            .init(x: 0.15, y: 0.1, r: 0.5, color: 0x7C3AED, alpha: 0.3)]),
        .init(id: "graphite", name: "Graphite", base: [0x2B2D31, 0x16171A], angle: 60, blobs: [
            .init(x: 0.3, y: 0.8, r: 0.6, color: 0x4B5563, alpha: 0.4)]),
        .init(id: "paper", name: "Paper", base: [0xF5F1EA, 0xE7E0D4], angle: 45, blobs: [
            .init(x: 0.8, y: 0.8, r: 0.5, color: 0xFFFFFF, alpha: 0.6)]),
    ]
}

func rgbComponents(_ hex: UInt32) -> (CGFloat, CGFloat, CGFloat) {
    (CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255)
}

func parseHex(_ s: String) -> UInt32 {
    UInt32(s.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), radix: 16) ?? 0x20222B
}

/// Reads "#RRGGBB" or "#RRGGBBAA" (alpha 0…1). Returns nil for an empty or malformed string.
func parseHexColor(_ s: String) -> (rgb: UInt32, alpha: Double)? {
    let t = s.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).uppercased()
    guard t.count == 6 || t.count == 8, let v = UInt32(t, radix: 16) else { return nil }
    if t.count == 6 { return (v, 1) }
    return (v >> 8, Double(v & 0xFF) / 255)
}

/// "#RRGGBB", or "#RRGGBBAA" when the colour is see-through.
func hexString(rgb: UInt32, alpha: Double = 1) -> String {
    let a = UInt32((min(max(alpha, 0), 1) * 255).rounded())
    return a >= 255 ? String(format: "#%06X", rgb & 0xFFFFFF) : String(format: "#%06X%02X", rgb & 0xFFFFFF, a)
}

enum Backdrop {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static var cache: [String: CIImage] = [:]
    private static var order: [String] = []
    private static let lock = NSLock()

    static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        let (r, g, b) = rgbComponents(hex)
        return CGColor(colorSpace: sRGB, components: [r, g, b, alpha])!
    }

    static func makeContext(_ size: CGSize) -> CGContext? {
        CGContext(
            data: nil, width: max(1, Int(size.width)), height: max(1, Int(size.height)),
            bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static let blurContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    /// Draws a picture so it covers the whole area, cropping the overflow.
    static func drawImageFill(_ ctx: CGContext, size: CGSize, path: String) -> Bool {
        guard let img = BackgroundLibrary.image(at: path, maxSide: Int(max(size.width, size.height) * 1.2)) else {
            return false
        }
        let iw = CGFloat(img.width), ih = CGFloat(img.height)
        let s = max(size.width / iw, size.height / ih)
        let w = iw * s, h = ih * s
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        return true
    }

    static func drawBackground(_ ctx: CGContext, size: CGSize, id: String, solidHex: String, imagePath: String = "") {
        let full = CGRect(origin: .zero, size: size)
        if id == "image" {
            if drawImageFill(ctx, size: size, path: imagePath) { return }
            ctx.setFillColor(color(parseHex(solidHex)))
            ctx.fill(full)
            return
        }
        guard id != "solid", let preset = BackgroundPreset.all.first(where: { $0.id == id }) else {
            ctx.setFillColor(color(parseHex(solidHex)))
            ctx.fill(full)
            return
        }
        let colors = preset.base.map { color($0) } as CFArray
        if let g = CGGradient(colorsSpace: sRGB, colors: colors, locations: nil) {
            let a = preset.angle * .pi / 180
            let half = hypot(size.width, size.height) / 2
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let d = CGPoint(x: cos(a) * half, y: sin(a) * half)
            ctx.drawLinearGradient(
                g, start: CGPoint(x: c.x - d.x, y: c.y - d.y), end: CGPoint(x: c.x + d.x, y: c.y + d.y),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        for blob in preset.blobs {
            let cs = [color(blob.color, blob.alpha), color(blob.color, 0)] as CFArray
            guard let g = CGGradient(colorsSpace: sRGB, colors: cs, locations: nil) else { continue }
            let center = CGPoint(x: blob.x * size.width, y: blob.y * size.height)
            ctx.drawRadialGradient(
                g, startCenter: center, startRadius: 0,
                endCenter: center, endRadius: blob.r * max(size.width, size.height), options: [])
        }
    }

    static func swatch(id: String, solidHex: String = "#20222B") -> NSImage {
        let size = CGSize(width: 96, height: 64)
        guard let ctx = makeContext(size) else { return NSImage(size: size) }
        drawBackground(ctx, size: size, id: id, solidHex: solidHex)
        guard let cg = ctx.makeImage() else { return NSImage(size: size) }
        return NSImage(cgImage: cg, size: CGSize(width: 48, height: 32))
    }

    private static func cached(_ key: String, make: () -> CIImage?) -> CIImage {
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        let img = make() ?? CIImage(color: .black)
        cache[key] = img
        order.append(key)
        if order.count > 12 { cache.removeValue(forKey: order.removeFirst()) }
        return img
    }

    /// Background, drop shadow and a black plate where the video sits.
    static func backdrop(style: StyleSettings, canvas: CGSize, frame: CGRect, radius: CGFloat) -> CIImage {
        let key = "bd|\(style.background)|\(style.solidHex)|\(style.backgroundImage)|\(style.backgroundBlur)|\(style.shadow)|\(canvas)|\(frame)|\(radius)"
        return cached(key) {
            guard let ctx = makeContext(canvas) else { return nil }
            let unit = min(canvas.width, canvas.height) / 1080
            if style.backgroundBlur > 0.01, style.background != "solid", let bctx = makeContext(canvas) {
                // Background blur: draw the background on its own, blur it, then use that.
                drawBackground(bctx, size: canvas, id: style.background, solidHex: style.solidHex, imagePath: style.backgroundImage)
                if let raw = bctx.makeImage() {
                    let blurred = CIImage(cgImage: raw).clampedToExtent()
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: style.backgroundBlur * 60 * unit])
                        .cropped(to: CGRect(origin: .zero, size: canvas))
                    if let out = blurContext.createCGImage(blurred, from: blurred.extent) {
                        ctx.draw(out, in: CGRect(origin: .zero, size: canvas))
                    }
                }
            } else {
                drawBackground(ctx, size: canvas, id: style.background, solidHex: style.solidHex, imagePath: style.backgroundImage)
            }
            let path = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
            if style.shadow > 0.01 {
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -18 * unit * style.shadow),
                    blur: 70 * unit * style.shadow,
                    color: color(0x000000, 0.25 + 0.45 * style.shadow))
                ctx.addPath(path)
                ctx.setFillColor(color(0x000000))
                ctx.fillPath()
                ctx.restoreGState()
            }
            ctx.addPath(path)
            ctx.setFillColor(color(0x000000))
            ctx.fillPath()
            return ctx.makeImage().map { CIImage(cgImage: $0) }
        }
    }

    /// White rounded rectangle on black: where the video shows through.
    static func mask(canvas: CGSize, frame: CGRect, radius: CGFloat) -> CIImage {
        cached("mask|\(canvas)|\(frame)|\(radius)") {
            guard let ctx = makeContext(canvas) else { return nil }
            ctx.setFillColor(color(0x000000))
            ctx.fill(CGRect(origin: .zero, size: canvas))
            ctx.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setFillColor(color(0xFFFFFF))
            ctx.fillPath()
            return ctx.makeImage().map { CIImage(cgImage: $0) }
        }
    }
}
