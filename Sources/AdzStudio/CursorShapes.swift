import AppKit
import CoreImage

/// What a recorded pointer was showing, so drawn styles can show the same thing in their own look.
enum CursorKind: String, CaseIterable {
    /// The arrow, and anything without a drawn version (resize arrows, zoom glass…).
    case arrow
    /// Over a link or button (also the open and closed grabbing hand).
    case hand
    /// Over text you can type in or select.
    case text
}

enum CursorShapes {
    // MARK: Telling recorded pointers apart

    /// A recorded pointer is compared with the Mac's own pointers, shrunk to a small
    /// silhouette; the closest one wins. Pointers are recorded at whatever size the Mac
    /// draws them, so the silhouettes are stretched to the same grid before comparing.
    private static let grid = 20

    private static func silhouette(_ cg: CGImage) -> [Float]? {
        let n = grid
        guard let ctx = CGContext(
            data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        let p = data.bindMemory(to: UInt8.self, capacity: n * n * 4)
        return (0..<(n * n)).map { Float(p[$0 * 4 + 3]) / 255 }
    }

    private static func cgImage(fromPNG data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static let references: [(CursorKind, [Float])] = {
        let list: [(CursorKind, NSCursor)] = [
            (.arrow, .arrow), (.hand, .pointingHand), (.hand, .openHand), (.hand, .closedHand),
            (.text, .iBeam), (.text, .iBeamCursorForVerticalLayout),
            // Look-alikes that must stay arrows, so they don't get mistaken for a hand or text.
            (.arrow, .crosshair), (.arrow, .operationNotAllowed), (.arrow, .dragCopy), (.arrow, .contextualMenu),
            (.arrow, .resizeLeftRight), (.arrow, .resizeUpDown), (.arrow, .resizeLeft), (.arrow, .resizeRight),
            (.arrow, .resizeUp), (.arrow, .resizeDown),
        ]
        return list.compactMap { kind, cursor in
            guard let c = CursorTracker.render(cursor: cursor, id: -1),
                  let cg = cgImage(fromPNG: c.png), let s = silhouette(cg) else { return nil }
            return (kind, s)
        }
    }()

    static var debug = false

    static func classify(_ cg: CGImage) -> CursorKind {
        guard let s = silhouette(cg) else { return .arrow }
        var best: (CursorKind, Float) = (.arrow, .infinity)
        for (kind, ref) in references {
            var d: Float = 0
            for i in 0..<s.count { d += abs(s[i] - ref[i]) }
            d /= Float(s.count)
            if debug { print(String(format: "   %@ %.3f", kind.rawValue, d)) }
            if d < best.1 { best = (kind, d) }
        }
        // Nothing close (an app's own pointer): treat it as an arrow.
        return best.1 < 0.05 ? best.0 : .arrow
    }

    static func classify(fileAt url: URL) -> CursorKind {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return .arrow }
        return classify(cg)
    }

    // MARK: Recolouring the Mac's own hand and text pointers

    /// The Mac's pointer in the chosen colours: its outline ring takes the stroke colour and
    /// its body the fill colour. With `outlineOnly`, only the ring is kept, in the fill colour,
    /// with a soft halo in the stroke colour (matching the Outline style).
    static func recolored(_ cursor: NSCursor, fill: UInt32, edge: UInt32, outlineOnly: Bool) -> CursorSprite? {
        guard let c = CursorTracker.render(cursor: cursor, id: -1), let cg = cgImage(fromPNG: c.png) else { return nil }
        let w = cg.width, h = cg.height
        // Room around the pointer for the halo.
        let pad = outlineOnly ? max(w, h) / 12 : 0
        let W = w + pad * 2, H = h + pad * 2
        guard let src = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: Backdrop.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let sdata = src.data else { return nil }
        src.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = sdata.bindMemory(to: UInt8.self, capacity: w * h * 4)

        func alpha(_ x: Int, _ y: Int) -> Float {
            guard x >= 0, y >= 0, x < w, y < h else { return 0 }
            return Float(p[(y * w + x) * 4 + 3]) / 255
        }
        func lum(_ i: Int) -> Float {
            let a = Float(p[i * 4 + 3]) / 255
            guard a > 0.01 else { return 0 }
            let r = Float(p[i * 4]) / 255 / a, g = Float(p[i * 4 + 1]) / 255 / a, b = Float(p[i * 4 + 2]) / 255 / a
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        // Find the brightness of the outer ring and of the body, whichever way round they are.
        let reach = max(2, w / 24)
        var ringSum: Float = 0, ringN: Float = 0, bodySum: Float = 0, bodyN: Float = 0
        for y in 0..<h {
            for x in 0..<w where alpha(x, y) > 0.7 {
                let edgeNear = alpha(x - 1, y) < 0.2 || alpha(x + 1, y) < 0.2 || alpha(x, y - 1) < 0.2 || alpha(x, y + 1) < 0.2
                if edgeNear { ringSum += lum(y * w + x); ringN += 1; continue }
                let deep = alpha(x - reach, y) > 0.7 && alpha(x + reach, y) > 0.7
                    && alpha(x, y - reach) > 0.7 && alpha(x, y + reach) > 0.7
                    && alpha(x - reach * 2, y) > 0.7 && alpha(x + reach * 2, y) > 0.7
                if deep { bodySum += lum(y * w + x); bodyN += 1 }
            }
        }
        var ringL = ringN > 0 ? ringSum / ringN : 1
        var bodyL = bodyN > 0 ? bodySum / bodyN : 0
        if abs(ringL - bodyL) < 0.25 { ringL = 1; bodyL = 0 }

        let (fr, fg, fb) = rgbComponents(fill), (er, eg, eb) = rgbComponents(edge)
        guard let out = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: Backdrop.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let odata = out.data else { return nil }
        let o = odata.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in 0..<(w * h) {
            var a = Float(p[i * 4 + 3]) / 255
            guard a > 0.002 else { o[i * 4] = 0; o[i * 4 + 1] = 0; o[i * 4 + 2] = 0; o[i * 4 + 3] = 0; continue }
            // 0 at the ring, 1 inside the body.
            let t = min(max((lum(i) - ringL) / (bodyL - ringL), 0), 1)
            var r: Float, g: Float, b: Float
            if outlineOnly {
                (r, g, b) = (Float(fr), Float(fg), Float(fb))
                // Keep only the ring (dropping the body and the faint finger lines).
                a *= min(max((0.55 - t) / 0.25, 0), 1)
            } else {
                r = Float(er) + (Float(fr) - Float(er)) * t
                g = Float(eg) + (Float(fg) - Float(eg)) * t
                b = Float(eb) + (Float(fb) - Float(eb)) * t
            }
            o[i * 4] = UInt8(min(r * a * 255, 255)); o[i * 4 + 1] = UInt8(min(g * a * 255, 255))
            o[i * 4 + 2] = UInt8(min(b * a * 255, 255)); o[i * 4 + 3] = UInt8(min(a * 255, 255))
        }
        guard let tinted = out.makeImage() else { return nil }

        // Final picture, with a soft shadow (and for the outline look, a halo in the stroke colour).
        guard let fin = Backdrop.makeContext(CGSize(width: W, height: H)) else { return nil }
        let unit = CGFloat(w) / CGFloat(max(c.width, 1))
        fin.saveGState()
        if outlineOnly {
            // A crisp halo in the stroke colour: the line stamped in a small circle around itself.
            guard let halo = Backdrop.makeContext(CGSize(width: w, height: h)) else { return nil }
            halo.draw(tinted, in: CGRect(x: 0, y: 0, width: w, height: h))
            halo.setBlendMode(.sourceIn)
            halo.setFillColor(Backdrop.color(edge))
            halo.fill(CGRect(x: 0, y: 0, width: w, height: h))
            guard let haloImg = halo.makeImage() else { return nil }
            let radius = 0.9 * unit
            fin.setShadow(offset: CGSize(width: 0, height: -0.6 * unit), blur: 1.5 * unit, color: Backdrop.color(0x000000, 0.45))
            fin.beginTransparencyLayer(auxiliaryInfo: nil)
            for k in 0..<16 {
                let ang = Double(k) / 16 * 2 * .pi
                fin.draw(haloImg, in: CGRect(x: CGFloat(pad) + radius * CGFloat(cos(ang)), y: CGFloat(pad) + radius * CGFloat(sin(ang)), width: CGFloat(w), height: CGFloat(h)))
            }
            fin.endTransparencyLayer()
            fin.setShadow(offset: .zero, blur: 0, color: nil)
            fin.draw(tinted, in: CGRect(x: pad, y: pad, width: w, height: h))
        } else {
            fin.setShadow(offset: CGSize(width: 0, height: -0.8 * unit), blur: 2 * unit, color: Backdrop.color(0x000000, 0.4))
            fin.draw(tinted, in: CGRect(x: pad, y: pad, width: w, height: h))
        }
        fin.restoreGState()
        guard let img = fin.makeImage() else { return nil }
        let scale = Double(W) / Double(w)
        return CursorSprite(
            image: CIImage(cgImage: img),
            hotX: (c.hotX * Double(w) + Double(pad)) / Double(W),
            hotY: (c.hotY * Double(h) + Double(pad)) / Double(H),
            pointWidth: c.width * scale)
    }

    static func system(_ kind: CursorKind) -> NSCursor {
        switch kind {
        case .arrow: return .arrow
        case .hand: return .pointingHand
        case .text: return .iBeam
        }
    }
}
