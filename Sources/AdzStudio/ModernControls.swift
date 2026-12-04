import AppKit
import SwiftUI

// Controls used in the side panel: pill sliders, pill tabs, soft buttons and the cursor colour picker.

private func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }

// MARK: - Slider

/// A labelled slider: the name and value on top, a thin track with a round handle below.
/// Click anywhere on the track to jump there, or drag the handle. The circular arrow
/// (shown only after a change) puts the default back.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var reset: Double? = nil
    let format: (Double) -> String
    @Local private var hovering = false
    @Local private var dragging = false

    private let knob: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if let reset, abs(value - reset) > 0.0001 {
                    Button { value = reset } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 20, height: 20)
                            .foregroundStyle(Theme.dim)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Reset to \(format(reset))")
                }
                Text(format(value))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(dragging || hovering ? Color.white : Color.white.opacity(0.85))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 20)
                    .background(Capsule().fill(dragging ? AnyShapeStyle(Theme.brandGradient) : AnyShapeStyle(Theme.raised)))
            }
            .frame(height: 20)
            GeometryReader { geo in
                let w = max(geo.size.width, knob + 1)
                let span = range.upperBound - range.lowerBound
                let f = CGFloat(clamp01((value - range.lowerBound) / max(span, 1e-9)))
                let x = knob / 2 + (w - knob) * f
                let active = hovering || dragging
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.raised)
                        .overlay(Capsule().strokeBorder(Theme.stroke))
                        .frame(height: 6)
                    Capsule()
                        .fill(Theme.brandGradient)
                        .frame(width: max(x, 6), height: 6)
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(active ? Theme.accent : Color.black.opacity(0.15), lineWidth: active ? 2 : 1))
                        .frame(width: active ? knob + 2 : knob, height: active ? knob + 2 : knob)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .position(x: x, y: geo.size.height / 2)
                }
                .frame(height: geo.size.height)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        dragging = true
                        let t = clamp01(Double((v.location.x - knob / 2) / (w - knob)))
                        value = range.lowerBound + t * span
                    }
                    .onEnded { _ in dragging = false })
                .animation(.easeOut(duration: 0.12), value: active)
            }
            .frame(height: 20)
        }
    }
}

// MARK: - Pill tabs

struct PillSegments<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    let label: (T) -> String

    var body: some View {
        HStack(spacing: 1) {
            ForEach(items, id: \.self) { item in
                let on = item == selection
                Button { selection = item } label: {
                    Text(label(item))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(Capsule().fill(on ? AnyShapeStyle(Theme.brandGradient) : AnyShapeStyle(Color.clear)))
                        .foregroundStyle(on ? Color.white : Theme.dim)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Theme.raised))
        .animation(.easeOut(duration: 0.15), value: selection)
    }
}

// MARK: - Soft buttons

/// The panel's standard button: a soft rounded tile that lightens on hover.
struct SoftButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { SoftButtonBody(configuration: configuration) }

    private struct SoftButtonBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @Local private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(configuration.role == .destructive ? Color(hex: 0xFF6B81) : Color.white)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(RoundedRectangle(cornerRadius: 10)
                    .fill(configuration.isPressed ? Color(hex: 0x1A1B20) : (hovering ? Color(hex: 0x2A2C34) : Theme.raised)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
                .contentShape(RoundedRectangle(cornerRadius: 10))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Cursor colour

/// Ready-made pointer colours. For the fill, the first four are the original variants (with
/// their own outlines); for the stroke, "Auto" works the outline out from the fill.
struct CursorSwatch: Identifiable {
    let name: String
    let variant: CursorVariant?
    let hex: String?
    let display: UInt32
    var id: String { name }
    var isAuto: Bool { variant == nil && hex == nil }

    static let all: [CursorSwatch] = [
        CursorSwatch(name: "White", variant: .light, hex: nil, display: 0xFFFFFF),
        CursorSwatch(name: "Black", variant: .dark, hex: nil, display: 0x1C1D21),
        CursorSwatch(name: "Pink", variant: .pink, hex: nil, display: 0xF8B3EF),
        CursorSwatch(name: "Sky", variant: .blue, hex: nil, display: 0xA9CDFF),
        CursorSwatch(name: "Red", variant: nil, hex: "#FF453A", display: 0xFF453A),
        CursorSwatch(name: "Orange", variant: nil, hex: "#FF9F0A", display: 0xFF9F0A),
        CursorSwatch(name: "Yellow", variant: nil, hex: "#FFD60A", display: 0xFFD60A),
        CursorSwatch(name: "Green", variant: nil, hex: "#30D158", display: 0x30D158),
        CursorSwatch(name: "Purple", variant: nil, hex: "#7C5CFF", display: 0x7C5CFF),
    ]

    static let strokes: [CursorSwatch] = [
        CursorSwatch(name: "Auto", variant: nil, hex: nil, display: 0x2A2C34),
        CursorSwatch(name: "White", variant: nil, hex: "#FFFFFF", display: 0xFFFFFF),
        CursorSwatch(name: "Black", variant: nil, hex: "#111214", display: 0x111214),
        CursorSwatch(name: "Red", variant: nil, hex: "#FF453A", display: 0xFF453A),
        CursorSwatch(name: "Orange", variant: nil, hex: "#FF9F0A", display: 0xFF9F0A),
        CursorSwatch(name: "Yellow", variant: nil, hex: "#FFD60A", display: 0xFFD60A),
        CursorSwatch(name: "Green", variant: nil, hex: "#30D158", display: 0x30D158),
        CursorSwatch(name: "Blue", variant: nil, hex: "#0A84FF", display: 0x0A84FF),
        CursorSwatch(name: "Purple", variant: nil, hex: "#7C5CFF", display: 0x7C5CFF),
    ]
}

/// Fill and stroke (outline) colours for the pointer: pick which one to change, then a
/// ready-made colour or "+" for the full picker (shade square, hue, transparency, colour code).
struct CursorColorPicker: View {
    @Binding var style: StyleSettings

    enum Part: String, CaseIterable { case fill = "Fill", stroke = "Stroke" }

    @Local private var part = Part.fill
    @Local private var expanded = false
    @Local private var h = 0.7
    @Local private var s = 0.6
    @Local private var v = 1.0
    @Local private var a = 1.0
    @Local private var hexText = ""
    /// The last value this picker wrote, so outside changes (undo, presets) can be told apart.
    @Local private var written = ""

    /// The colour being changed ("" = the variant for the fill, automatic for the stroke).
    private var value: String { part == .fill ? style.cursorColor : style.cursorStroke }
    private var swatches: [CursorSwatch] { part == .fill ? CursorSwatch.all : CursorSwatch.strokes }

    private var isCustom: Bool {
        guard let picked = parseHexColor(value) else { return false }
        return !swatches.contains { $0.hex.flatMap(parseHexColor).map { $0.rgb == picked.rgb && picked.alpha > 0.999 } ?? false }
    }

    private func isSelected(_ sw: CursorSwatch) -> Bool {
        if let hex = sw.hex {
            guard let p = parseHexColor(value), let q = parseHexColor(hex) else { return false }
            return p.rgb == q.rgb && p.alpha > 0.999
        }
        if sw.isAuto { return value.isEmpty }
        return value.isEmpty && style.cursorVariant == sw.variant
    }

    /// The colours showing now, as the renderer works them out.
    private var shownFill: UInt32 { SceneBuilder.colors(for: style).flatFill }
    private var shownStroke: UInt32 { SceneBuilder.colors(for: style).edge }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            partPicker
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                ForEach(swatches) { sw in
                    swatchButton(sw)
                }
                customButton
            }
            if expanded {
                customPicker
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.18), value: expanded)
        .onAppear { loadFromColor() }
        .onChange(of: value) { _, new in
            if new != written { loadFromColor() }
        }
        .onChange(of: part) { _, _ in
            written = value
            loadFromColor()
        }
        .onChange(of: style.cursorVariant) { _, _ in if value.isEmpty { loadFromColor() } }
    }

    /// "Fill" and "Stroke" tabs, each with a dot of the colour it has now.
    private var partPicker: some View {
        HStack(spacing: 1) {
            ForEach(Part.allCases, id: \.self) { p in
                let on = p == part
                Button { part = p } label: {
                    HStack(spacing: 7) {
                        ZStack {
                            if p == .fill {
                                Circle().fill(Color(hex: shownFill))
                            } else {
                                Circle().strokeBorder(Color(hex: shownStroke), lineWidth: 3.5)
                            }
                        }
                        .frame(width: 14, height: 14)
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
                        Text(p.rawValue).font(.system(size: 11.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .background(Capsule().fill(on ? AnyShapeStyle(Theme.brandGradient) : AnyShapeStyle(Color.clear)))
                    .foregroundStyle(on ? Color.white : Theme.dim)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(p == .fill ? "The inside of the pointer" : "The pointer's outline")
            }
        }
        .padding(3)
        .background(Capsule().fill(Theme.raised))
        .animation(.easeOut(duration: 0.15), value: part)
    }

    private func swatchButton(_ sw: CursorSwatch) -> some View {
        let on = isSelected(sw)
        let (r, g, b) = rgbComponents(sw.display)
        let light = 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.6
        return Button {
            if let hex = sw.hex {
                set(hex)
            } else if let vv = sw.variant {
                style.cursorVariant = vv
                set("")
            } else {
                set("")
            }
            loadFromColor()
        } label: {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(hex: sw.display))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                .overlay {
                    if sw.isAuto {
                        Text("Auto")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(on ? 1 : 0.7))
                    } else if on {
                        Circle().fill(light ? Color.black : Color.white).frame(width: 7, height: 7)
                    }
                }
                .padding(3)
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(on ? Color.white : .clear, lineWidth: 2))
                .frame(height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(sw.isAuto ? "Outline worked out from the fill colour" : sw.name)
    }

    private var customButton: some View {
        Button {
            expanded.toggle()
            if expanded { loadFromColor() }
        } label: {
            RoundedRectangle(cornerRadius: 8)
                .fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                .overlay {
                    if isCustom, let p = parseHexColor(value) {
                        RoundedRectangle(cornerRadius: 5).fill(Color(hex: p.rgb, alpha: p.alpha)).padding(6)
                    } else {
                        Image(systemName: expanded ? "chevron.up" : "plus")
                            .font(.system(size: 12, weight: .heavy))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 1.5)
                    }
                }
                .padding(3)
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(isCustom || expanded ? Color.white : .clear, lineWidth: 2))
                .frame(height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Pick any colour")
    }

    private var currentRGB: UInt32 {
        let ns = NSColor(colorSpace: .sRGB, hue: h, saturation: s, brightness: v, alpha: 1)
        return (UInt32((ns.redComponent * 255).rounded()) << 16)
            | (UInt32((ns.greenComponent * 255).rounded()) << 8)
            | UInt32((ns.blueComponent * 255).rounded())
    }

    private var customPicker: some View {
        VStack(spacing: 12) {
            // Shade square: left to right more colour, top to bottom darker.
            GeometryReader { geo in
                let w = geo.size.width, ht = geo.size.height
                ZStack {
                    Color(hue: h, saturation: 1, brightness: 1)
                    LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                    LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    Circle()
                        .strokeBorder(.white, lineWidth: 2.5)
                        .background(Circle().fill(Color(hex: currentRGB)))
                        .frame(width: 18, height: 18)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .position(x: CGFloat(s) * w, y: CGFloat(1 - v) * ht)
                        .allowsHitTesting(false)
                )
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    s = clamp01(Double(g.location.x / w))
                    v = 1 - clamp01(Double(g.location.y / ht))
                    write()
                })
            }
            .frame(height: 150)

            HStack(spacing: 10) {
                VStack(spacing: 10) {
                    bar(value: $h) {
                        LinearGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 6).map { Color(hue: $0, saturation: 1, brightness: 1) },
                                       startPoint: .leading, endPoint: .trailing)
                    }
                    // See-through applies to the whole pointer, so only the fill has it.
                    if part == .fill {
                        bar(value: $a) {
                            ZStack {
                                Checkerboard()
                                LinearGradient(colors: [Color(hex: currentRGB, alpha: 0), Color(hex: currentRGB)],
                                               startPoint: .leading, endPoint: .trailing)
                            }
                        }
                    }
                }
                TextField("#RRGGBB", text: $hexText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .semibold).monospaced())
                    .multilineTextAlignment(.center)
                    .frame(width: 98, height: part == .fill ? 40 : 30)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.raised))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.stroke))
                    .onSubmit {
                        if let p = parseHexColor(hexText) {
                            set(hexString(rgb: p.rgb, alpha: part == .fill ? p.alpha : 1))
                            loadFromColor()
                        } else {
                            hexText = hexString(rgb: currentRGB, alpha: part == .fill ? a : 1)
                        }
                    }
                    .help(part == .fill ? "Type a colour code like #FF453A, or #FF453A80 for see-through"
                                        : "Type a colour code like #FF453A")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.22)))
    }

    /// A rounded bar with a round knob, used for hue and transparency.
    private func bar<Fill: View>(value: Binding<Double>, @ViewBuilder fill: () -> Fill) -> some View {
        let content = fill()
        return GeometryReader { geo in
            let w = geo.size.width
            content
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(Theme.stroke))
                .overlay(
                    Circle()
                        .strokeBorder(.white, lineWidth: 3)
                        .frame(width: 18, height: 18)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .position(x: 9 + CGFloat(value.wrappedValue) * (w - 18), y: 7)
                        .allowsHitTesting(false)
                )
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    value.wrappedValue = clamp01(Double((g.location.x - 9) / (w - 18)))
                    write()
                })
        }
        .frame(height: 14)
    }

    private func set(_ hex: String) {
        written = hex
        if part == .fill { style.cursorColor = hex } else { style.cursorStroke = hex }
    }

    private func write() {
        let hex = hexString(rgb: currentRGB, alpha: part == .fill ? a : 1)
        hexText = hex
        set(hex)
    }

    /// Fills the picker from the colour in use (a picked one, or the one worked out automatically).
    private func loadFromColor() {
        let rgb: UInt32
        if let p = parseHexColor(value) {
            rgb = p.rgb
            a = part == .fill ? p.alpha : 1
        } else {
            rgb = part == .fill ? shownFill : shownStroke
            a = 1
        }
        let (r, g, b) = rgbComponents(rgb)
        let ns = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        // Keep the hue when the colour is grey (it has none of its own).
        if ns.saturationComponent > 0.01 && ns.brightnessComponent > 0.01 { h = Double(ns.hueComponent) }
        s = Double(ns.saturationComponent)
        v = Double(ns.brightnessComponent)
        hexText = hexString(rgb: rgb, alpha: a)
    }
}

/// The grey-and-white squares behind see-through colours.
struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 5
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(hex: 0x9A9CA3)))
            var y: CGFloat = 0, row = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : cell
                while x < size.width {
                    ctx.fill(Path(CGRect(x: x, y: y, width: cell, height: cell)), with: .color(Color(hex: 0x5E6068)))
                    x += cell * 2
                }
                y += cell
                row += 1
            }
        }
    }
}
