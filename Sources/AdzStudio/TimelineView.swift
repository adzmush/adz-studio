import SwiftUI

private let timelineSpace = "timeline"
private let baseTimelineHeight: CGFloat = 274
/// Taller when the recording has a camera (it gets its own row).
private func timelineHeight(_ camera: Bool) -> CGFloat { camera ? baseTimelineHeight + 44 : baseTimelineHeight }
/// Row sizes: the clip row and the zoom row (taller than before so they are easier to grab).
private let clipRowY: CGFloat = 26, clipRowH: CGFloat = 58
private let zoomRowY: CGFloat = 92, zoomRowH: CGFloat = 46
private let blurRowY: CGFloat = 142, blurRowH: CGFloat = 40
private let blurColor = Color(hex: 0x4B4F63), blurColorLight = Color(hex: 0x6B7090)
private let notesRowY: CGFloat = 186, notesRowH: CGFloat = 40
private let notesColor = Color(hex: 0x2F6FE0), notesColorLight = Color(hex: 0x4C8DFF)
private let soundRowY: CGFloat = 230, soundRowH: CGFloat = 40
private let soundColor = Color(hex: 0x3F9142), soundColorLight = Color(hex: 0x5DB761)
private let voiceColor = Color(hex: 0xB0477C), voiceColorLight = Color(hex: 0xD2649B)
private let cameraRowY: CGFloat = 274, cameraRowH: CGFloat = 40
private let cameraColor = Color(hex: 0x2B8F8A), cameraColorLight = Color(hex: 0x37B3A9)
private let cutColor = Color(hex: 0xFF4D6D)
private let hoverColor = Color(hex: 0xFFB020)
// Brand colours from the logo: golden yellow into orange for clips, hot pink for zooms.
let brandYellow = Color(hex: 0xFFB400)
let brandOrange = Color(hex: 0xFF8B42)
let brandPink = Color(hex: 0xFF33A5)
let brandRose = Color(hex: 0xFF5B7A)

/// Converts between positions on the timeline and moments of the recording.
/// The timeline shows the finished video: removed slices take no space and
/// sped-up slices are shorter.
struct TimelineScale {
    let edit: EditState
    let width: CGFloat
    var total: Double { max(edit.finalDuration, 0.1) }

    func x(_ source: Double) -> CGFloat { CGFloat(edit.outputTime(forSource: source) / total) * width }
    func xOut(_ output: Double) -> CGFloat { CGFloat(output / total) * width }
    func source(_ x: CGFloat) -> Double {
        edit.sourceTime(forOutput: Double(min(max(x, 0), width) / width) * total)
    }
}

struct TimelineView: View {
    @ObservedObject var model: EditorModel
    /// Where the zoomed-in timeline is scrolled to. It only moves when you scroll, when you zoom,
    /// or when playback reaches the edge of what is visible — never just because playback starts.
    @Local private var position = ScrollPosition(edge: .leading)
    /// Timeline zoom when a trackpad pinch began.
    @Local private var pinchBase: Double?

    var body: some View {
        GeometryReader { geo in
            let visible = max(geo.size.width, 1)
            // Zoomed in, the timeline is wider than the window and scrolls sideways.
            let scale = TimelineScale(edit: model.edit, width: visible * CGFloat(model.timelineZoom))
            ScrollView(.horizontal, showsIndicators: model.timelineZoom > 1.01) {
                ZStack(alignment: .topLeading) {
                    // Click (or drag) on an empty part of the timeline to place the playhead.
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                            .onChanged { v in model.seek(to: scale.source(v.location.x)) }
                            .onEnded { _ in
                                model.selectedPiece = nil
                                model.selectedZoom = nil
                                model.selectedBlur = nil
                                model.selectedCameraPart = nil
                                model.selectedNote = nil
                                model.selectedSound = nil
                            })
                    RulerView(duration: scale.total)
                        .frame(height: 22)
                        .allowsHitTesting(false)
                    ClipTrack(model: model, playhead: model.playhead, scale: scale)
                        .offset(y: clipRowY)
                    ZoomTrack(model: model, playhead: model.playhead, scale: scale)
                        .offset(y: zoomRowY)
                    BlurTrack(model: model, playhead: model.playhead, scale: scale)
                        .offset(y: blurRowY)
                    NotesTrack(model: model, playhead: model.playhead, scale: scale)
                        .offset(y: notesRowY)
                    SoundTrack(model: model, playhead: model.playhead, scale: scale)
                        .offset(y: soundRowY)
                    if model.hasCamera {
                        CameraTrack(model: model, playhead: model.playhead, scale: scale)
                            .offset(y: cameraRowY)
                    }
                    CutMarkers(model: model, scale: scale, height: timelineHeight(model.hasCamera))
                    PlayheadView(playhead: model.playhead, scale: scale, cutMode: model.cutMode, height: timelineHeight(model.hasCamera))
                        .allowsHitTesting(false)
                    PlaybackFollower(
                        model: model, playhead: model.playhead, scale: scale, visible: visible, position: $position)
                }
                .frame(width: scale.width, height: timelineHeight(model.hasCamera), alignment: .topLeading)
                .coordinateSpace(name: timelineSpace)
                // Drop a video, a recording or a sound where it should go.
                .dropDestination(for: URL.self) { urls, at in
                    model.add(files: urls, at: scale.source(at.x))
                    return true
                }
                // Pinch on the trackpad to zoom the timeline; the spot between the fingers stays put.
                .simultaneousGesture(MagnifyGesture(minimumScaleDelta: 0.01)
                    .onChanged { v in
                        if pinchBase == nil {
                            // Remember, once, which point of the timeline is between the fingers and
                            // where it is on screen. `startLocation` is measured on the timeline itself.
                            let base = model.timelineZoom
                            pinchBase = base
                            let x = Double(v.startLocation.x)
                            model.timelineZoomAnchor = (
                                fraction: min(max(x / (Double(visible) * base), 0), 1),
                                onScreen: x - model.timelineScrollX)
                        }
                        model.timelineZoom = min(max((pinchBase ?? 1) * Double(v.magnification), 1), 16)
                    }
                    .onEnded { _ in
                        pinchBase = nil
                        model.timelineZoomAnchor = nil
                    })
                // The preview follows the mouse while it moves over the timeline.
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let p):
                        let row: TimelineRow = (clipRowY...(clipRowY + clipRowH)).contains(p.y) ? .clip
                            : (zoomRowY...(zoomRowY + zoomRowH)).contains(p.y) ? .zoom
                            : (blurRowY...(blurRowY + blurRowH)).contains(p.y) ? .blur
                            : (notesRowY...(notesRowY + notesRowH)).contains(p.y) ? .notes
                            : (soundRowY...(soundRowY + soundRowH)).contains(p.y) ? .sound
                            : (model.hasCamera && (cameraRowY...(cameraRowY + cameraRowH)).contains(p.y)) ? .camera : .none
                        model.hover(scale.source(p.x), row: row)
                    case .ended:
                        model.hover(nil)
                    }
                }
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: Double.self, of: { Double($0.contentOffset.x) }) { _, x in
                model.timelineScrollX = x
                model.timelineVisibleWidth = Double(visible)
            }
            .onChange(of: model.timelineZoom) { old, new in
                // A pinch keeps the spot between the fingers in place; the buttons and keys keep
                // the playhead in place (if it was visible).
                let frac: Double
                var onScreen: Double
                if let anchor = model.timelineZoomAnchor {
                    frac = anchor.fraction
                    onScreen = anchor.onScreen
                } else {
                    frac = model.edit.outputTime(forSource: model.playhead.time) / max(model.edit.finalDuration, 0.1)
                    onScreen = frac * Double(visible) * old - model.timelineScrollX
                    if onScreen < 0 || onScreen > Double(visible) { onScreen = Double(visible) / 2 }
                }
                let newWidth = Double(visible) * new
                let target = min(max(frac * newWidth - onScreen, 0), max(newWidth - Double(visible), 0))
                if model.timelineZoomAnchor != nil {
                    position.scrollTo(x: target)          // follow the pinch without a delay
                } else {
                    DispatchQueue.main.async { position.scrollTo(x: target) }
                }
            }
        }
        .frame(height: timelineHeight(model.hasCamera) + 14)
    }
}

/// While playing zoomed in, turns the page when the playhead reaches the right edge
/// (or is off to the left), the way video editors do. It doesn't scroll otherwise.
struct PlaybackFollower: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    let visible: CGFloat
    @Binding var position: ScrollPosition

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: playhead.time) { _, t in
                guard model.isPlaying, model.timelineZoom > 1.01 else { return }
                let x = Double(scale.x(t))
                let left = model.timelineScrollX, right = left + Double(visible)
                if x > right - 30 || x < left {
                    let target = min(max(x - 40, 0), max(Double(scale.width - visible), 0))
                    position.scrollTo(x: target)
                }
            }
    }
}

struct RulerView: View {
    let duration: Double

    var body: some View {
        Canvas { ctx, size in
            let steps: [Double] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
            let step = steps.first { $0 / duration * size.width >= 64 } ?? 600
            var t = 0.0
            while t <= duration + 0.001 {
                let x = t / duration * size.width
                ctx.fill(Path(CGRect(x: x, y: 13, width: 1, height: 6)), with: .color(.white.opacity(0.25)))
                let label = Text(formatTime(t, tenths: step < 1))
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundColor(.white.opacity(0.45))
                ctx.draw(label, at: CGPoint(x: x + 3, y: 6), anchor: .leading)
                let half = (t + step / 2) / duration * size.width
                if half < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: half - 1.5, y: 14, width: 3, height: 3)), with: .color(.white.opacity(0.3)))
                }
                t += step
            }
        }
    }
}

/// The white playhead, plus a line that follows the mouse (red with scissors in cut mode).
struct PlayheadView: View {
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    let cutMode: Bool
    var height: CGFloat = baseTimelineHeight

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let hover = playhead.hover {
                let hx = scale.x(hover)
                let color = cutMode ? cutColor : Color.white.opacity(0.45)
                Rectangle()
                    .fill(color)
                    .frame(width: 1.5, height: height - 6)
                    .offset(x: hx - 0.75, y: 6)
                Circle()
                    .fill(cutMode ? cutColor : Color(hex: 0x6B6F7A))
                    .frame(width: 11, height: 11)
                    .offset(x: hx - 5.5, y: 0)
                // The time under the mouse, shown beside it (the readout above shows the playhead).
                Text(formatTime(scale.edit.outputTime(forSource: hover)))
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(cutMode ? cutColor : Color(hex: 0x3A3D45)))
                    .fixedSize()
                    .offset(x: min(hx + 8, scale.width - 46), y: -1)
            }
            let x = scale.x(playhead.time)
            ZStack(alignment: .top) {
                // White so it stands out over the yellow clips and pink zooms.
                Rectangle().fill(Color.white).frame(width: 2, height: height)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                Circle().fill(Color.white).frame(width: 12, height: 12)
                    .overlay(Circle().strokeBorder(brandPink, lineWidth: 2.5))
            }
            .frame(width: 12)
            .offset(x: x - 6)
        }
        .frame(width: scale.width, height: height, alignment: .topLeading)
    }
}

/// A small scissors pin above every place the clip has been cut. Click one to take that cut away.
struct CutMarkers: View {
    @ObservedObject var model: EditorModel
    let scale: TimelineScale
    var height: CGFloat = baseTimelineHeight
    @Local private var hovered: Int?

    var body: some View {
        let layout = model.edit.layout
        ZStack(alignment: .topLeading) {
            ForEach(Array(layout.enumerated()).dropFirst(), id: \.element.id) { i, slice in
                let joinable = model.canJoin(i)
                let hot = joinable && hovered == i
                Image(systemName: hot ? "xmark" : "scissors")
                    .font(.system(size: hot ? 9 : 8, weight: .bold))
                    .foregroundStyle(hot ? Color.white : Color.black)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(hot ? cutColor : Color(hex: 0xF5A623)))
                    .scaleEffect(hot ? 1.15 : 1)
                    .contentShape(Circle().inset(by: -4))
                    .onHover { hovered = $0 ? i : (hovered == i ? nil : hovered) }
                    .onTapGesture { if joinable { model.join(i) } }
                    .help(joinable ? "Remove this cut (join the two slices)" : "The edge of an added clip")
                    .offset(x: scale.xOut(slice.outStart) - 9, y: 5)
            }
        }
        .frame(width: scale.width, height: height, alignment: .topLeading)
    }
}

struct ClipTrack: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    @Local private var dragBase: EditState?

    private var hoveredPiece: ClipPiece? {
        guard playhead.hoverRow == .clip, let t = playhead.hover else { return nil }
        return model.piece(at: t)
    }

    var body: some View {
        let hovered = hoveredPiece
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10).fill(Theme.raised).frame(width: scale.width, height: clipRowH)
            ForEach(model.edit.layout) { slice in
                let selected = model.selectedPiece == slice.piece
                SliceView(slice: slice, selected: selected, added: model.edit.clip(at: slice.piece.mid)?.name)
                    .opacity(model.selectedPiece != nil && !selected ? 0.4 : 1)
                    .frame(width: max(scale.xOut(slice.outEnd) - scale.xOut(slice.outStart) - 2, 3), height: clipRowH)
                    .offset(x: scale.xOut(slice.outStart) + 1)
            }
            // Click markers
            ForEach(Array(model.rec.clicks.enumerated()), id: \.offset) { _, c in
                if model.edit.isKept(c.t) {
                    Circle().fill(.white.opacity(0.9)).frame(width: 5, height: 5)
                        .offset(x: scale.x(c.t) - 2.5, y: clipRowH - 9)
                }
            }
        }
        .frame(width: scale.width, height: clipRowH, alignment: .topLeading)
        .contentShape(Rectangle())
        // Click a slice to select it; with the scissors on, the click splits it instead.
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
            .onChanged { v in
                if !model.cutMode { model.seek(to: scale.source(v.location.x)) }
            }
            .onEnded { v in
                let t = scale.source(v.location.x)
                if model.cutMode {
                    model.split(at: t)
                } else {
                    model.selectPiece(at: t)
                }
            })
        .overlay(alignment: .topLeading) {
            // White handles on the slice under the mouse (or the selected one): drag to trim.
            if !model.cutMode, let slice = model.edit.layout.first(where: {
                $0.piece == (dragBase != nil ? model.selectedPiece : (hovered ?? model.selectedPiece))
            }) {
                handle(slice, leading: true)
                    .offset(x: scale.xOut(slice.outStart) + 3)
                handle(slice, leading: false)
                    .offset(x: scale.xOut(slice.outEnd) - 17)
            }
        }
    }

    private func handle(_ slice: SliceLayout, leading: Bool) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(.white)
            .frame(width: 4, height: 32)
            .frame(width: 14, height: clipRowH)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                .onChanged { v in
                    if dragBase == nil {
                        model.beginChange()
                        model.selectedPiece = slice.piece
                        dragBase = model.edit
                    }
                    guard let base = dragBase, let piece = model.selectedPiece ?? Optional(slice.piece) else { return }
                    _ = piece
                    // Measure the drag against the layout as it was when the drag began.
                    let perPoint = max(base.finalDuration, 0.1) / Double(scale.width)
                    model.trimSlice(
                        base: base, piece: slice.piece, leading: leading,
                        deltaOutput: Double(v.translation.width) * perPoint)
                }
                .onEnded { _ in dragBase = nil })
            .help("Drag to trim this slice")
    }
}

struct SliceView: View {
    let slice: SliceLayout
    let selected: Bool
    /// The name of an added video (nil for the recording itself).
    var added: String?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(LinearGradient(
                    colors: added == nil ? [brandYellow, brandOrange] : [Color(hex: 0xB9A5FF), Color(hex: 0x8F7BEA)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? Color.white : Color.white.opacity(0.18), lineWidth: selected ? 2.5 : 1)
            GeometryReader { geo in
                if geo.size.width > 70 {
                    VStack(spacing: 1) {
                        Text(added ?? "Clip")
                            .lineLimit(1)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(hex: 0x4A2600).opacity(0.65))
                        HStack(spacing: 4) {
                            Text(shortDuration(slice.outEnd - slice.outStart))
                            Image(systemName: "gauge.with.needle")
                            Text(speedLabel(slice.piece.speed))
                        }
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color(hex: 0x3A1D00))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// "4s", "0.8s", "1m 05s"
func shortDuration(_ t: Double) -> String {
    if t < 10 { return String(format: t < 1 ? "%.1fs" : "%.0fs", t) }
    if t < 60 { return "\(Int(t.rounded()))s" }
    return String(format: "%dm %02ds", Int(t) / 60, Int(t) % 60)
}

func speedLabel(_ speed: Double) -> String {
    speed == speed.rounded() ? "\(Int(speed))×" : String(format: "%.1f×", speed)
}

struct ZoomTrack: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    @Local private var dragRange: (start: Double, end: Double)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 9)
                .fill(Theme.raised)
                .frame(width: scale.width, height: zoomRowH)
                .overlay {
                    if model.edit.zooms.isEmpty && playhead.hoverRow != .zoom {
                        Text("Click or drag to add zoom on cursor")
                            .font(.system(size: 12)).foregroundStyle(Theme.dim)
                    }
                }
                .contentShape(Rectangle())
                // Click an empty part of this row to add a zoom there, or drag to set its length.
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                    .onChanged { v in
                        let a = scale.source(v.startLocation.x), b = scale.source(v.location.x)
                        // While dragging, the new zoom stays inside the empty stretch it started in.
                        dragRange = abs(v.translation.width) > 4 ? model.newZoomRange(at: a, to: b) : nil
                    }
                    .onEnded { v in
                        let start = scale.source(v.startLocation.x)
                        if let r = dragRange {
                            model.addZoom(at: r.start, to: r.end)
                        } else if abs(v.translation.width) <= 4 {
                            model.addZoom(at: start)
                        }
                        dragRange = nil
                        model.seek(to: start)
                    })
            ForEach(model.edit.zooms) { seg in
                ZoomBlock(model: model, seg: seg, scale: scale)
            }
            // Preview of the zoom a click would add.
            if let r = dragRange {
                ghost(from: r.start, to: r.end)
            } else if playhead.hoverRow == .zoom, let t = playhead.hover, let r = model.newZoomRange(at: t) {
                // Exactly the zoom a click here would add.
                ghost(from: r.start, to: r.end)
            }
        }
        .frame(width: scale.width, height: zoomRowH, alignment: .topLeading)
    }

    private func ghost(from a: Double, to b: Double) -> some View {
        let x0 = scale.x(a)
        return RoundedRectangle(cornerRadius: 8)
            .fill(brandPink.opacity(0.55))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
            .overlay(Image(systemName: "plus").font(.system(size: 12, weight: .bold)).foregroundStyle(.white))
            .frame(width: max(scale.x(b) - x0, 16), height: zoomRowH - 4)
            .offset(x: x0, y: 2)
            .allowsHitTesting(false)
    }
}

struct ZoomBlock: View {
    @ObservedObject var model: EditorModel
    let seg: ZoomSegment
    let scale: TimelineScale
    @Local private var grab: Double?
    @Local private var changing = false

    var body: some View {
        let x0 = scale.x(seg.start)
        let w = scale.x(seg.end) - x0
        let selected = model.selectedZoom == seg.id
        if w >= 2 {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(LinearGradient(
                        colors: [brandRose, brandPink],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    .opacity(selected ? 1 : 0.85)
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.white.opacity(selected ? 0.95 : 0.15), lineWidth: selected ? 2 : 1)
                if w > 64 {
                    VStack(spacing: 0) {
                        Text("Zoom")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                            Text(String(format: "%.1f×", seg.scale))
                            if w > 110 {
                                Image(systemName: seg.follow ? "cursorarrow" : "pin.fill")
                                Text(seg.follow ? "Auto" : "Manual")
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    }
                    .allowsHitTesting(false)
                }
                HStack(spacing: 0) {
                    edge.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            let lower = room.lower
                            model.updateZoom(seg.id) { $0.start = min(max(lower, scale.source(v.location.x)), $0.end - 0.4) }
                        }
                        .onEnded { _ in changing = false })
                    Spacer(minLength: 0)
                    edge.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            let upper = room.upper
                            model.updateZoom(seg.id) { $0.end = max(min(upper, scale.source(v.location.x)), $0.start + 0.4) }
                        }
                        .onEnded { _ in changing = false })
                }
            }
            .frame(width: max(w, 14), height: zoomRowH - 4)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                .onChanged { v in
                    select()
                    // A click only selects; moving it is one undo step.
                    guard abs(v.translation.width) > 1 || changing else { return }
                    begin()
                    let offset = grab ?? (scale.source(v.startLocation.x) - seg.start)
                    grab = offset
                    let len = seg.end - seg.start
                    // Stay between the neighbouring zooms instead of sliding on top of them.
                    let r = room
                    let start = min(max(r.lower, scale.source(v.location.x) - offset), max(r.upper - len, r.lower))
                    model.updateZoom(seg.id) {
                        $0.start = start
                        $0.end = start + len
                    }
                }
                .onEnded { _ in
                    grab = nil
                    changing = false
                })
            .offset(x: x0, y: 2)
        }
    }

    private func select() {
        model.selectedZoom = seg.id
        model.selectedPiece = nil
    }

    /// The first change of a drag records an undo step, so ⌘Z puts the zoom back.
    private func begin() {
        select()
        if !changing {
            changing = true
            model.beginChange()
        }
    }

    /// The free space around this zoom: from the end of the zoom before it to the start of the one after.
    private var room: (lower: Double, upper: Double) {
        let others = model.edit.zooms.filter { $0.id != seg.id }
        let lower = others.filter { $0.end <= seg.start + 0.01 }.map(\.end).max() ?? 0
        let upper = others.filter { $0.start >= seg.end - 0.01 }.map(\.start).min() ?? model.rec.duration
        return (lower, upper)
    }

    private var edge: some View {
        Capsule()
            .fill(.white.opacity(0.8))
            .frame(width: 3, height: 18)
            .frame(width: 12, height: zoomRowH - 4)
            .contentShape(Rectangle())
    }
}

// MARK: - Blur row

/// The row of blur boxes: one block per box, showing when it hides something. Click or drag on
/// an empty part to add one; drag a block to move it, its edges to change when it starts and ends.
/// Boxes may overlap in time (two things hidden at once), so overlapping blocks share the row in lanes.
struct BlurTrack: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    @Local private var dragRange: (start: Double, end: Double)?

    /// Which lane each box sits in, and how many lanes there are.
    private var lanes: (lane: [UUID: Int], count: Int) {
        var ends: [Double] = []
        var lane: [UUID: Int] = [:]
        for b in model.edit.blurs.sorted(by: { $0.start < $1.start }) {
            if let free = ends.firstIndex(where: { $0 <= b.start + 0.001 }) {
                lane[b.id] = free
                ends[free] = b.end
            } else {
                lane[b.id] = ends.count
                ends.append(b.end)
            }
        }
        return (lane, max(ends.count, 1))
    }

    var body: some View {
        let l = lanes
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 9)
                .fill(Theme.raised)
                .frame(width: scale.width, height: blurRowH)
                .overlay {
                    if model.edit.blurs.isEmpty && playhead.hoverRow != .blur {
                        Label("Click or drag to blur private info", systemImage: "eye.slash")
                            .font(.system(size: 12)).foregroundStyle(Theme.dim)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                    .onChanged { v in
                        let a = scale.source(v.startLocation.x), b = scale.source(v.location.x)
                        dragRange = abs(v.translation.width) > 4 ? (min(a, b), max(a, b)) : nil
                    }
                    .onEnded { v in
                        var start = scale.source(v.startLocation.x)
                        if let r = dragRange {
                            model.addBlur(from: r.start, to: r.end)
                            start = r.start
                        } else if abs(v.translation.width) <= 4 {
                            model.addBlur(from: start)
                        }
                        dragRange = nil
                        model.seek(to: start)
                    })
            ForEach(model.edit.blurs) { b in
                BlurBlock(model: model, region: b, scale: scale, lane: l.lane[b.id] ?? 0, lanes: l.count)
            }
            if let r = dragRange {
                ghost(from: r.start, to: r.end)
            } else if playhead.hoverRow == .blur, let t = playhead.hover,
                      !model.edit.blurs.contains(where: { $0.isActive(at: t) }) {
                ghost(from: t, to: min(t + 3, model.rec.duration))
            }
        }
        .frame(width: scale.width, height: blurRowH, alignment: .topLeading)
    }

    private func ghost(from a: Double, to b: Double) -> some View {
        let x0 = scale.x(a)
        return RoundedRectangle(cornerRadius: 7)
            .fill(blurColorLight.opacity(0.5))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
            .overlay(Image(systemName: "plus").font(.system(size: 11, weight: .bold)).foregroundStyle(.white))
            .frame(width: max(scale.x(b) - x0, 16), height: blurRowH - 4)
            .offset(x: x0, y: 2)
            .allowsHitTesting(false)
    }
}

struct BlurBlock: View {
    @ObservedObject var model: EditorModel
    let region: BlurRegion
    let scale: TimelineScale
    let lane: Int
    let lanes: Int
    @Local private var grab: Double?
    @Local private var changing = false

    var body: some View {
        let x0 = scale.x(region.start)
        let w = scale.x(region.end) - x0
        let selected = model.selectedBlur == region.id
        let laneH = (blurRowH - 4) / CGFloat(lanes)
        if w >= 2 {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(LinearGradient(colors: [blurColorLight, blurColor], startPoint: .top, endPoint: .bottom))
                    // A little chequer, like pixelated text.
                    .overlay(
                        Canvas { ctx, size in
                            let c: CGFloat = 5
                            var y: CGFloat = 0, row = 0
                            while y < size.height {
                                var x: CGFloat = row % 2 == 0 ? 0 : c
                                while x < size.width {
                                    ctx.fill(Path(CGRect(x: x, y: y, width: c, height: c)), with: .color(.white.opacity(0.07)))
                                    x += c * 2
                                }
                                y += c; row += 1
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .allowsHitTesting(false))
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? Theme.accent : Color.white.opacity(0.18), lineWidth: selected ? 2 : 1)
                if w > 60, laneH >= 22 {
                    HStack(spacing: 4) {
                        Image(systemName: region.track.isEmpty ? "eye.slash" : "scope")
                        Text(region.kind.label)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .allowsHitTesting(false)
                }
                HStack(spacing: 0) {
                    edge(height: laneH).gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            model.updateBlur(region.id) { $0.start = min(max(0, scale.source(v.location.x)), $0.end - 0.3) }
                        }
                        .onEnded { _ in changing = false })
                    Spacer(minLength: 0)
                    edge(height: laneH).gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            model.updateBlur(region.id) { $0.end = max(min(model.rec.duration, scale.source(v.location.x)), $0.start + 0.3) }
                        }
                        .onEnded { _ in changing = false })
                }
            }
            .frame(width: max(w, 14), height: laneH - (lanes > 1 ? 2 : 0))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                .onChanged { v in
                    select()
                    // A click only selects; moving it is one undo step.
                    guard abs(v.translation.width) > 1 || changing else { return }
                    begin()
                    let offset = grab ?? (scale.source(v.startLocation.x) - region.start)
                    grab = offset
                    let len = region.end - region.start
                    let start = min(max(0, scale.source(v.location.x) - offset), max(model.rec.duration - len, 0))
                    // A box that follows movement keeps its path in step with the video.
                    let shift = start - region.start
                    model.updateBlur(region.id) {
                        $0.start = start
                        $0.end = start + len
                        for i in $0.track.indices { $0.track[i].t += shift }
                    }
                }
                .onEnded { _ in
                    grab = nil
                    changing = false
                })
            .offset(x: x0, y: 2 + laneH * CGFloat(lane))
            .help(region.track.isEmpty ? "\(region.kind.label) box" : "\(region.kind.label) box (follows movement)")
        }
    }

    private func select() {
        model.selectedBlur = region.id
        model.selectedZoom = nil
        model.selectedPiece = nil
        model.inspectorTab = .blur
    }

    /// The first change of a drag records an undo step, so ⌘Z puts the box back.
    private func begin() {
        select()
        if !changing {
            changing = true
            model.beginChange()
        }
    }

    private func edge(height: CGFloat) -> some View {
        Capsule()
            .fill(.white.opacity(0.8))
            .frame(width: 3, height: min(16, height - 8))
            .frame(width: 12, height: height)
            .contentShape(Rectangle())
    }
}

// MARK: - Camera row

/// Parts of the video where the camera looks different (another shape, size or place) or is hidden.
/// Click or drag on an empty spot to add one; drag a part to move it, its edges to resize it.
struct CameraTrack: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    @Local private var dragRange: (start: Double, end: Double)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 9)
                .fill(Theme.raised)
                .frame(width: scale.width, height: cameraRowH)
                .overlay {
                    if model.edit.cameraSegments.isEmpty && playhead.hoverRow != .camera {
                        Label("Click or drag to change the camera's shape or place for a part", systemImage: "person.crop.circle")
                            .font(.system(size: 12)).foregroundStyle(Theme.dim)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                    .onChanged { v in
                        let a = scale.source(v.startLocation.x), b = scale.source(v.location.x)
                        if abs(v.translation.width) > 4, let gap = model.cameraGap(at: a) {
                            dragRange = (max(min(a, b), gap.lower), min(max(a, b), gap.upper))
                        } else {
                            dragRange = nil
                        }
                    }
                    .onEnded { v in
                        let start = scale.source(v.startLocation.x)
                        let before = model.edit.cameraSegments.count
                        if let r = dragRange {
                            model.addCameraPart(from: r.start, to: r.end)
                        } else if abs(v.translation.width) <= 4 {
                            model.addCameraPart(from: start)
                        }
                        dragRange = nil
                        // Adding a part moves the playhead into it; otherwise just go where you clicked.
                        if model.edit.cameraSegments.count == before { model.seek(to: start) }
                    })
            ForEach(model.edit.cameraSegments) { p in
                CameraBlock(model: model, part: p, scale: scale)
            }
            if let r = dragRange {
                ghost(from: r.start, to: r.end)
            } else if playhead.hoverRow == .camera, let t = playhead.hover, let gap = model.cameraGap(at: t) {
                ghost(from: t, to: min(t + 3, gap.upper))
            }
        }
        .frame(width: scale.width, height: cameraRowH, alignment: .topLeading)
    }

    private func ghost(from a: Double, to b: Double) -> some View {
        let x0 = scale.x(a)
        return RoundedRectangle(cornerRadius: 7)
            .fill(cameraColorLight.opacity(0.45))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
            .overlay(Image(systemName: "plus").font(.system(size: 11, weight: .bold)).foregroundStyle(.white))
            .frame(width: max(scale.x(b) - x0, 16), height: cameraRowH - 4)
            .offset(x: x0, y: 2)
            .allowsHitTesting(false)
    }
}

struct CameraBlock: View {
    @ObservedObject var model: EditorModel
    let part: CameraSegment
    let scale: TimelineScale
    @Local private var grab: Double?
    @Local private var changing = false

    var body: some View {
        let x0 = scale.x(part.start)
        let w = scale.x(part.end) - x0
        let selected = model.selectedCameraPart == part.id
        if w >= 2 {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(LinearGradient(colors: [cameraColorLight, cameraColor], startPoint: .top, endPoint: .bottom))
                    .opacity(part.visible ? 1 : 0.45)
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? Theme.accent : Color.white.opacity(0.2), lineWidth: selected ? 2 : 1)
                if w > 56 {
                    HStack(spacing: 4) {
                        Image(systemName: !part.visible ? "eye.slash" : part.shape == .circle ? "circle" : part.shape == .rounded ? "square" : "rectangle")
                        Text(!part.visible ? "Hidden" : part.shape.label)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .allowsHitTesting(false)
                }
                HStack(spacing: 0) {
                    edge.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            let lower = room.lower
                            model.updateCameraPart(part.id) { $0.start = min(max(lower, scale.source(v.location.x)), $0.end - 0.3) }
                        }
                        .onEnded { _ in changing = false })
                    Spacer(minLength: 0)
                    edge.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            let upper = room.upper
                            model.updateCameraPart(part.id) { $0.end = max(min(upper, scale.source(v.location.x)), $0.start + 0.3) }
                        }
                        .onEnded { _ in changing = false })
                }
            }
            .frame(width: max(w, 14), height: cameraRowH - 4)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                .onChanged { v in
                    select()
                    guard abs(v.translation.width) > 1 || changing else { return }
                    begin()
                    let offset = grab ?? (scale.source(v.startLocation.x) - part.start)
                    grab = offset
                    let len = part.end - part.start
                    let r = room
                    let start = min(max(r.lower, scale.source(v.location.x) - offset), max(r.upper - len, r.lower))
                    model.updateCameraPart(part.id) { $0.start = start; $0.end = start + len }
                }
                .onEnded { _ in
                    grab = nil
                    changing = false
                })
            .offset(x: x0, y: 2)
            .help("Camera for this part: \(part.visible ? part.shape.label : "hidden")")
        }
    }

    private func select() {
        model.selectedCameraPart = part.id
        model.selectedBlur = nil
        model.selectedZoom = nil
        model.selectedPiece = nil
        model.inspectorTab = .camera
        // Show the part's own look: inside it, past the glide at its start and end.
        let inset = min(0.25, (part.end - part.start) / 2)
        if !(model.playhead.time >= part.start + inset && model.playhead.time <= part.end - inset) {
            model.seek(to: part.start + inset)
        }
    }

    private func begin() {
        select()
        if !changing {
            changing = true
            model.beginChange()
        }
    }

    /// The free space around this part: parts don't overlap.
    private var room: (lower: Double, upper: Double) {
        let others = model.edit.cameraSegments.filter { $0.id != part.id }
        let lower = others.filter { $0.end <= part.start + 0.01 }.map(\.end).max() ?? 0
        let upper = others.filter { $0.start >= part.end - 0.01 }.map(\.start).min() ?? model.rec.duration
        return (lower, upper)
    }

    private var edge: some View {
        Capsule()
            .fill(.white.opacity(0.8))
            .frame(width: 3, height: 16)
            .frame(width: 12, height: cameraRowH - 4)
            .contentShape(Rectangle())
    }
}

// MARK: - Text row

/// Text, arrows and boxes: one block per item. Click or drag on an empty part to add text;
/// drag a block to move it, its edges to change when it shows. Items may overlap (lanes).
struct NotesTrack: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale
    @Local private var dragRange: (start: Double, end: Double)?

    private var lanes: (lane: [UUID: Int], count: Int) {
        var ends: [Double] = []
        var lane: [UUID: Int] = [:]
        for n in model.edit.notes.sorted(by: { $0.start < $1.start }) {
            if let free = ends.firstIndex(where: { $0 <= n.start + 0.001 }) {
                lane[n.id] = free
                ends[free] = n.end
            } else {
                lane[n.id] = ends.count
                ends.append(n.end)
            }
        }
        return (lane, max(ends.count, 1))
    }

    var body: some View {
        let l = lanes
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 9)
                .fill(Theme.raised)
                .frame(width: scale.width, height: notesRowH)
                .overlay {
                    if model.edit.notes.isEmpty && playhead.hoverRow != .notes {
                        Label("Click or drag to add text, an arrow or a box", systemImage: "textformat")
                            .font(.system(size: 12)).foregroundStyle(Theme.dim)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                    .onChanged { v in
                        let a = scale.source(v.startLocation.x), b = scale.source(v.location.x)
                        dragRange = abs(v.translation.width) > 4 ? (min(a, b), max(a, b)) : nil
                    }
                    .onEnded { v in
                        let start = scale.source(v.startLocation.x)
                        if let r = dragRange {
                            model.addNote(.text, from: r.start, to: r.end)
                        } else if abs(v.translation.width) <= 4 {
                            model.addNote(.text, from: start)
                        }
                        dragRange = nil
                    })
            ForEach(model.edit.notes) { n in
                NoteBlock(model: model, note: n, scale: scale, lane: l.lane[n.id] ?? 0, lanes: l.count)
            }
            if let r = dragRange {
                ghost(from: r.start, to: r.end)
            } else if playhead.hoverRow == .notes, let t = playhead.hover,
                      !model.edit.notes.contains(where: { $0.isActive(at: t) }) {
                ghost(from: t, to: min(t + 3, model.rec.duration))
            }
        }
        .frame(width: scale.width, height: notesRowH, alignment: .topLeading)
    }

    private func ghost(from a: Double, to b: Double) -> some View {
        let x0 = scale.x(a)
        return RoundedRectangle(cornerRadius: 7)
            .fill(notesColorLight.opacity(0.45))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
            .overlay(Image(systemName: "plus").font(.system(size: 11, weight: .bold)).foregroundStyle(.white))
            .frame(width: max(scale.x(b) - x0, 16), height: notesRowH - 4)
            .offset(x: x0, y: 2)
            .allowsHitTesting(false)
    }
}

struct NoteBlock: View {
    @ObservedObject var model: EditorModel
    let note: Note
    let scale: TimelineScale
    let lane: Int
    let lanes: Int
    @Local private var grab: Double?
    @Local private var changing = false

    var body: some View {
        let x0 = scale.x(note.start)
        let w = scale.x(note.end) - x0
        let selected = model.selectedNote == note.id
        let laneH = (notesRowH - 4) / CGFloat(lanes)
        if w >= 2 {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(LinearGradient(colors: [notesColorLight, notesColor], startPoint: .top, endPoint: .bottom))
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? Theme.accent : Color.white.opacity(0.2), lineWidth: selected ? 2 : 1)
                if w > 50, laneH >= 18 {
                    HStack(spacing: 4) {
                        Image(systemName: note.kind.icon)
                        Text(note.kind == .text ? note.text : note.kind.label).lineLimit(1)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .padding(.horizontal, 12)
                    .allowsHitTesting(false)
                }
                HStack(spacing: 0) {
                    edge(height: laneH).gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            model.updateNote(note.id) { $0.start = min(max(0, scale.source(v.location.x)), $0.end - 0.3) }
                        }
                        .onEnded { _ in changing = false })
                    Spacer(minLength: 0)
                    edge(height: laneH).gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(timelineSpace))
                        .onChanged { v in
                            begin()
                            model.updateNote(note.id) { $0.end = max(min(model.rec.duration, scale.source(v.location.x)), $0.start + 0.3) }
                        }
                        .onEnded { _ in changing = false })
                }
            }
            .frame(width: max(w, 14), height: laneH - (lanes > 1 ? 2 : 0))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
                .onChanged { v in
                    select()
                    guard abs(v.translation.width) > 1 || changing else { return }
                    begin()
                    let offset = grab ?? (scale.source(v.startLocation.x) - note.start)
                    grab = offset
                    let len = note.end - note.start
                    let start = min(max(0, scale.source(v.location.x) - offset), max(model.rec.duration - len, 0))
                    model.updateNote(note.id) { $0.start = start; $0.end = start + len }
                }
                .onEnded { _ in
                    grab = nil
                    changing = false
                })
            .offset(x: x0, y: 2 + laneH * CGFloat(lane))
            .help(note.kind == .text ? "Text: \(note.text)" : note.kind.label)
        }
    }

    private func select() {
        model.selectedNote = note.id
        model.selectedZoom = nil
        model.selectedPiece = nil
        model.inspectorTab = .notes
        if !note.isActive(at: model.playhead.time) {
            model.seek(to: min(note.start + 0.3, (note.start + note.end) / 2))
        }
    }

    private func begin() {
        select()
        if !changing {
            changing = true
            model.beginChange()
        }
    }

    private func edge(height: CGFloat) -> some View {
        Capsule()
            .fill(.white.opacity(0.8))
            .frame(width: 3, height: min(16, height - 8))
            .frame(width: 12, height: height)
            .contentShape(Rectangle())
    }
}

/// Music and voice-overs: one block per sound. Drag a block to move it, its edges to shorten it.
struct SoundTrack: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    let scale: TimelineScale

    private var lanes: (lane: [UUID: Int], count: Int) {
        var ends: [Double] = []
        var lane: [UUID: Int] = [:]
        let placed = model.edit.sounds.map { ($0, model.edit.outputTime(forSource: $0.start)) }.sorted { $0.1 < $1.1 }
        for (s, at) in placed {
            if let free = ends.firstIndex(where: { $0 <= at + 0.001 }) {
                lane[s.id] = free
                ends[free] = at + s.length
            } else {
                lane[s.id] = ends.count
                ends.append(at + s.length)
            }
        }
        return (lane, max(ends.count, 1))
    }

    var body: some View {
        let l = lanes
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 9)
                .fill(Theme.raised)
                .frame(width: scale.width, height: soundRowH)
                .overlay {
                    if model.edit.sounds.isEmpty {
                        Label("Click to add music or your voice, or drop a sound here", systemImage: "music.note")
                            .font(.system(size: 12))
                            .foregroundStyle(playhead.hoverRow == .sound ? Color.white : Theme.dim)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { p in
                    model.selectedPiece = nil
                    model.selectedZoom = nil
                    model.selectedSound = nil
                    model.seek(to: scale.source(p.x))
                    model.inspectorTab = .sound
                }
            ForEach(model.edit.sounds) { s in
                SoundBlock(model: model, sound: s, scale: scale, lane: l.lane[s.id] ?? 0, lanes: l.count)
            }
        }
        .frame(width: scale.width, height: soundRowH, alignment: .topLeading)
        .clipped()
    }
}

struct SoundBlock: View {
    @ObservedObject var model: EditorModel
    let sound: SoundClip
    let scale: TimelineScale
    let lane: Int
    let lanes: Int
    /// While dragging, only the block moves; the sound itself is rebuilt once, at the end.
    @Local private var drag: (part: Part, by: Double)?

    private enum Part { case all, left, right }

    /// Where the block is (seconds of the finished video), including a drag in progress.
    private func placed() -> (at: Double, offset: Double, length: Double) {
        var at = model.edit.outputTime(forSource: sound.start), offset = sound.offset, length = sound.length
        guard let d = drag else { return (at, offset, length) }
        switch d.part {
        case .all: at = min(max(at + d.by, 0), max(scale.total - 0.3, 0))
        case .left:
            let by = min(max(d.by, -min(offset, at)), length - 0.3)
            at += by; offset += by; length -= by
        case .right:
            // A long sound is cut off by the end of the video, so shorten it from what you see.
            let shown = min(length, scale.total - at)
            length = min(max(shown + d.by, 0.3), sound.fileLength - offset)
        }
        return (at, offset, length)
    }

    var body: some View {
        let p = placed()
        let x0 = scale.xOut(p.at), w = max(scale.xOut(min(p.at + p.length, scale.total)) - x0, 14)
        let selected = model.selectedSound == sound.id
        let laneH = (soundRowH - 4) / CGFloat(lanes)
        ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(LinearGradient(colors: sound.isVoice ? [voiceColorLight, voiceColor] : [soundColorLight, soundColor],
                                     startPoint: .top, endPoint: .bottom))
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(selected ? Color.white : Color.white.opacity(0.2), lineWidth: selected ? 2 : 1)
            if w > 50, laneH >= 12 {
                HStack(spacing: 4) {
                    Image(systemName: sound.isVoice ? "mic.fill" : "music.note")
                    Text(sound.name).lineLimit(1)
                }
                .font(.system(size: laneH >= 18 ? 11 : 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
            }
            HStack(spacing: 0) {
                edge(laneH).gesture(gesture(.left))
                Spacer(minLength: 0)
                edge(laneH).gesture(gesture(.right))
            }
        }
        .frame(width: w, height: laneH - (lanes > 1 ? 2 : 0))
        .contentShape(Rectangle())
        .gesture(gesture(.all))
        .offset(x: x0, y: 2 + laneH * CGFloat(lane))
        .help(sound.name)
    }

    private func gesture(_ part: Part) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(timelineSpace))
            .onChanged { v in
                if model.selectedSound != sound.id || model.inspectorTab != .sound { model.select(sound: sound.id) }
                if abs(v.translation.width) > 2 || drag != nil {
                    drag = (part, Double(v.translation.width / scale.width) * scale.total)
                }
            }
            .onEnded { _ in
                guard drag != nil else { return }
                let p = placed()
                drag = nil
                model.beginChange()
                model.updateSound(sound.id) {
                    if part != .right { $0.start = model.edit.sourceTime(forOutput: p.at) }
                    $0.offset = p.offset
                    $0.length = p.length
                }
            }
    }

    private func edge(_ height: CGFloat) -> some View {
        Capsule()
            .fill(.white.opacity(0.8))
            .frame(width: 3, height: max(min(16, height - 8), 4))
            .frame(width: 12, height: height)
            .contentShape(Rectangle())
    }
}
