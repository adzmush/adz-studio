import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct EditorView: View {
    @ObservedObject var model: EditorModel
    @EnvironmentObject var app: AppState
    @Local private var showExport = false
    @Local private var showAddClip = false
    @Local private var dropping = false
    @Local private var presets: [StylePreset] = PresetStore.presets
    @Local private var hasDefault = PresetStore.defaultStyle != nil

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Theme.stroke).frame(height: 1)
            if let message = model.saveError {
                saveWarning(message)
            }
            // As in Screen Studio: preview and play controls on the left, icon column and panel
            // on the right, and the timeline across the full width underneath.
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    preview
                    transport
                }
                InspectorView(model: model)
                    .frame(width: 360)
            }
            TimelineView(model: model)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .background(Theme.bg)
        }
        // Videos, recordings and sounds can be dropped anywhere; they go in at the playhead.
        .dropDestination(for: URL.self) { urls, _ in
            model.add(files: urls)
            return true
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.black.opacity(0.35))
                    .overlay(Label("Drop to add at the playhead", systemImage: "plus.circle.fill").font(.system(size: 20, weight: .semibold)))
                    .allowsHitTesting(false)
            }
        }
        .alert("That couldn't be added", isPresented: Binding(get: { model.addError != nil }, set: { if !$0 { model.addError = nil } })) {
            Button("OK") { model.addError = nil }
        } message: { Text(model.addError ?? "") }
        .overlay { exportOverlay }
        .sheet(isPresented: $model.showShortcuts) { ShortcutsGuide(isPresented: $model.showShortcuts) }
    }

    private var topBar: some View {
        ZStack {
            TextField("Name", text: $model.edit.name)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .font(.system(size: 13, weight: .medium))
                .frame(maxWidth: 320)

            HStack(spacing: 6) {
                headerIcon("folder", help: "Back to your recordings") { app.closeEditor() }
                headerIcon("trash", help: "Move this recording to the Trash") { app.trashOpenRecording() }
                Spacer()
                headerIcon("command", help: "Keyboard shortcuts (⌘/)") { model.showShortcuts = true }
                headerDivider
                headerIcon("arrow.uturn.backward", help: "Undo (⌘Z)", enabled: model.canUndo) { model.undo() }
                headerIcon("arrow.uturn.forward", help: "Redo (⇧⌘Z)", enabled: model.canRedo) { model.redo() }
                headerDivider
                presetsMenu
                Button {
                    showExport = true
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.brandGradient))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .popover(isPresented: $showExport, arrowEdge: .bottom) {
                    ExportOptions(model: model, isPresented: $showExport)
                }
                .padding(.leading, 4)
            }
        }
        .padding(.leading, 84)
        .padding(.trailing, 14)
        .frame(height: 50)
        .background(Theme.bg)
    }

    /// Shown when saving failed, so edits are never lost without you knowing.
    private func saveWarning(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("Try again") { model.retrySave() }
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.16))
    }

    private var headerDivider: some View {
        Rectangle().fill(Theme.stroke).frame(width: 1, height: 22).padding(.horizontal, 6)
    }

    private func headerIcon(
        _ symbol: String, help: String, enabled: Bool = true, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.white.opacity(0.9) : Color.white.opacity(0.25))
        .disabled(!enabled)
        .help(help)
    }

    /// Saved looks: padding, corners, shadow, background, shape and pointer settings.
    private var presetsMenu: some View {
        Menu {
            if presets.isEmpty {
                Text("No presets yet")
            } else {
                ForEach(presets) { preset in
                    Button(preset.name) { model.applyPreset(preset.style) }
                }
            }
            Divider()
            Button("Save current look as preset…") {
                if let name = PresetStore.askName(suggested: "My preset") {
                    PresetStore.save(name: name, style: model.edit.style)
                    presets = PresetStore.presets
                }
            }
            if !presets.isEmpty {
                Menu("Delete preset") {
                    ForEach(presets) { preset in
                        Button(preset.name, role: .destructive) {
                            PresetStore.delete(preset)
                            presets = PresetStore.presets
                        }
                    }
                }
            }
            Divider()
            Button("Use current look for all new recordings") {
                PresetStore.defaultStyle = model.edit.style
                hasDefault = true
            }
            if hasDefault {
                Button("Stop using a saved look for new recordings") {
                    PresetStore.defaultStyle = nil
                    hasDefault = false
                }
            }
        } label: {
            Label("Presets", systemImage: "wand.and.stars")
                .font(.system(size: 13, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Save and reuse padding, background, shadow and pointer settings")
    }

    private var preview: some View {
        VStack(spacing: 0) {
            HStack {
                // The shape of the finished video.
                Menu {
                    ForEach(AspectChoice.allCases) { a in
                        Button {
                            model.edit.style.aspect = a
                        } label: {
                            if model.edit.style.aspect == a { Label(a.label, systemImage: "checkmark") } else { Text(a.label) }
                        }
                    }
                } label: {
                    Label(model.edit.style.aspect.label, systemImage: "aspectratio")
                        .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Shape of the finished video")
                headerButton("Add clip", "plus.rectangle.on.rectangle") { showAddClip = true }
                    .disabled(model.clipProgress != nil)
                    .help("Put a video or another recording in at the playhead")
                    .popover(isPresented: $showAddClip, arrowEdge: .bottom) {
                        AddClipList(model: model, isPresented: $showAddClip)
                    }
                headerButton("Add music or voice", "music.note") {
                    model.selectedPiece = nil
                    model.selectedZoom = nil
                    model.inspectorTab = .sound
                }
                if let p = model.clipProgress {
                    ProgressView(value: min(max(p, 0), 1)).progressViewStyle(.linear).tint(Theme.accent).frame(width: 120)
                    Text("Adding clip… \(Int(p * 100))%").font(.system(size: 12)).foregroundStyle(Theme.dim).fixedSize()
                    Button("Cancel") { model.stopAdding() }.controlSize(.small)
                }
                Spacer()
            }
            .padding(.horizontal, 24)
            .frame(height: 38)
            PlayerView(player: model.player)
                .aspectRatio(model.canvasAspect, contentMode: .fit)
                .overlay {
                    // Blur boxes can be moved and resized right on the video.
                    if model.cropEditing {
                        CropOverlay(model: model)
                            .coordinateSpace(name: "cropOverlay")
                    } else if model.inspectorTab == .blur || model.selectedBlur != nil {
                        BlurOverlay(model: model, playhead: model.playhead)
                            .coordinateSpace(name: "blurOverlay")
                    } else if model.inspectorTab == .notes || model.selectedNote != nil {
                        NoteOverlay(model: model, playhead: model.playhead)
                            .coordinateSpace(name: "noteOverlay")
                    } else if model.inspectorTab == .camera, model.hasCamera, model.cameraLookNow.alpha > 0.5 {
                        CameraDragOverlay(model: model, playhead: model.playhead)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture { model.togglePlay() }
        }
        .background(Theme.bg)
    }

    private func headerButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.raised))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .fixedSize()
    }

    private var transport: some View {
        ZStack {
            HStack(spacing: 10) {
                // Scissors: switch on, then click the clip where it should be split.
                Button {
                    model.toggleCutMode()
                } label: {
                    Image(systemName: "scissors")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 32)
                        .background(RoundedRectangle(cornerRadius: 8).fill(model.cutMode ? Theme.accent : Theme.raised))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .help("Cut: switch on, then click the clip where you want to split it (C)")

                // One click to remove every zoom (⌘Z brings them back).
                Button {
                    model.removeAllZooms()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                        Text("Remove all zooms")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.raised))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.stroke))
                    .foregroundStyle(model.edit.zooms.isEmpty ? Theme.dim : Color(hex: 0xFF6B9E))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(model.edit.zooms.isEmpty)
                .opacity(model.edit.zooms.isEmpty ? 0.5 : 1)
                .help("Remove every zoom from the timeline in one click (⌘Z to undo)")

                // One click to cut out the pauses where nothing is said and nothing moves.
                Button {
                    if model.pauseProgress != nil { model.stopPauses() } else { model.removePauses() }
                } label: {
                    HStack(spacing: 6) {
                        if let p = model.pauseProgress {
                            ProgressView(value: p).progressViewStyle(.circular).controlSize(.mini).tint(Theme.accent)
                            Text("Finding pauses…")
                        } else {
                            Image(systemName: "waveform.badge.minus")
                            Text("Remove pauses")
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.raised))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.stroke))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help("Cuts out stretches where you don't speak and nothing on screen moves (⌘Z to undo). Click again to stop.")
                if let msg = model.pauseMessage {
                    Text(msg).font(.system(size: 12)).foregroundStyle(Theme.dim).lineLimit(1)
                }

                if model.cutMode {
                    Text("Click the clip to cut it. Click the scissors again (or press Esc) when done.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.dim)
                }
                Spacer()
                // Timeline zoom
                Button {
                    model.zoomTimeline(by: 1 / 1.5)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .disabled(model.timelineZoom <= 1.01)
                .help("Zoom the timeline out (⌘−)")
                Slider(value: $model.timelineZoom, in: 1...16)
                    .controlSize(.small)
                    .tint(Theme.accent)
                    .frame(width: 110)
                    .help("Timeline zoom")
                Button {
                    model.zoomTimeline(by: 1.5)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .help("Zoom the timeline in (⌘=)")
            }

            HStack(spacing: 14) {
                TimeLabel(playhead: model.playhead, edit: model.edit, showTotal: false)
                    .frame(width: 70, alignment: .trailing)
                Button {
                    model.jumpSlice(forward: false)
                } label: {
                    Image(systemName: "backward.end.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .help("Previous slice")

                Button {
                    model.togglePlay()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16))
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Theme.raised))
                }
                .buttonStyle(.plain)
                .help("Play or pause (Space)")

                Button {
                    model.jumpSlice(forward: true)
                } label: {
                    Image(systemName: "forward.end.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .help("Next slice")
                TimeLabel(playhead: model.playhead, edit: model.edit, showTotal: true)
                    .frame(width: 70, alignment: .leading)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
        .background(Theme.bg)
    }

    @ViewBuilder
    private var exportOverlay: some View {
        switch model.export {
        case .idle:
            EmptyView()
        case .running(let p):
            exportCard {
                Text(model.exportPreparing ? "Preparing export…" : "Exporting…").font(.system(size: 16, weight: .semibold))
                if model.exportPreparing {
                    ProgressView().progressViewStyle(.linear).tint(Theme.accent).frame(width: 260)
                    Text("Putting your clips together").font(.system(size: 12)).foregroundStyle(Theme.dim)
                } else {
                    ProgressView(value: min(max(p, 0), 1)).tint(Theme.accent).frame(width: 260)
                    Text("\(Int(p * 100))%").font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.dim)
                }
                Button("Cancel") { model.cancelExport() }
            }
        case .done(let url):
            exportCard {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 34)).foregroundStyle(.green)
                Text("Export finished").font(.system(size: 16, weight: .semibold))
                Text(url.lastPathComponent).font(.system(size: 12)).foregroundStyle(Theme.dim)
                HStack {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                        model.export = .idle
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    Button("Done") { model.export = .idle }
                }
            }
        case .failed(let message):
            exportCard {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 30)).foregroundStyle(.orange)
                Text("Export failed").font(.system(size: 16, weight: .semibold))
                Text(message).font(.system(size: 12)).foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center).frame(maxWidth: 300)
                Button("OK") { model.export = .idle }
            }
        }
    }

    private func exportCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 14) { content() }
                .padding(28)
                .background(RoundedRectangle(cornerRadius: 16).fill(Theme.raised))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.stroke))
        }
    }
}

/// Current position (or total length) in the finished video.
struct TimeLabel: View {
    @ObservedObject var playhead: PlayheadState
    let edit: EditState
    let showTotal: Bool

    var body: some View {
        // Always the playhead's time, so it never seems to jump when the mouse is over the timeline.
        Text(formatTime(showTotal ? edit.finalDuration : edit.outputTime(forSource: playhead.time)))
            .font(.system(size: 13).monospacedDigit())
            .foregroundStyle(Theme.dim)
    }
}

struct ExportOptions: View {
    @ObservedObject var model: EditorModel
    @Binding var isPresented: Bool
    @Local private var shortSide = UserDefaults.standard.object(forKey: "exportShortSide") as? Int ?? 2160
    @Local private var fps = UserDefaults.standard.object(forKey: "exportFPS") as? Int ?? 60

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export video").font(.system(size: 14, weight: .semibold))
            Picker("Quality", selection: $shortSide) {
                Text("1080p").tag(1080)
                Text("1440p").tag(1440)
                Text("4K").tag(2160)
            }
            .pickerStyle(.segmented)
            Picker("Frame rate", selection: $fps) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
            .pickerStyle(.segmented)
            Button {
                isPresented = false
                UserDefaults.standard.set(shortSide, forKey: "exportShortSide")
                UserDefaults.standard.set(fps, forKey: "exportFPS")
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.mpeg4Movie]
                panel.nameFieldStringValue = model.edit.name + ".mp4"
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let url = panel.url {
                    model.startExport(to: url, shortSide: shortSide, fps: Int32(fps))
                }
            } label: {
                Text("Choose where to save…").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
        }
        .padding(18)
        .frame(width: 300)
    }
}

// MARK: - Player

// MARK: - Camera on the preview

/// While the Camera tab is open: an outline around the camera bubble; drag it to move the camera.
struct CameraDragOverlay: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    @Local private var start: (x: Double, y: Double)?

    var body: some View {
        GeometryReader { geo in
            let canvas = model.previewCanvas
            let look = model.cameraLookNow
            let f = CameraOverlay.frame(look: look, canvas: canvas)
            let sx = geo.size.width / max(canvas.width, 1), sy = geo.size.height / max(canvas.height, 1)
            // The renderer measures from the bottom-left; the screen from the top-left.
            let rect = CGRect(x: f.minX * sx, y: (canvas.height - f.maxY) * sy, width: f.width * sx, height: f.height * sy)
            RoundedRectangle(cornerRadius: min(rect.width, rect.height) * CGFloat(look.radius))
                .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .background(Color.white.opacity(0.001))
            .frame(width: rect.width, height: rect.height)
            .overlay(alignment: .top) {
                Text(model.selectedCameraPart != nil ? "Drag to move (this part)" : "Drag to move").font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Theme.accent)).foregroundStyle(.white)
                    .offset(y: -20).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .offset(x: rect.minX, y: rect.minY)
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    // Moves the selected part's camera, or the whole video's.
                    let part = model.selectedCameraPart.flatMap { id in model.edit.cameraSegments.first { $0.id == id } }
                    if start == nil { start = part.map { ($0.x, $0.y) } ?? (model.edit.style.cameraX, model.edit.style.cameraY) }
                    guard let s = start else { return }
                    // Stop at the edges of the video (the bubble always stays fully on it).
                    let hw = Double(f.width / 2 / max(canvas.width, 1)), hh = Double(f.height / 2 / max(canvas.height, 1))
                    let nx = min(max(s.x + Double(g.translation.width / max(geo.size.width, 1)), hw), 1 - hw)
                    let ny = min(max(s.y + Double(g.translation.height / max(geo.size.height, 1)), hh), 1 - hh)
                    if let id = part?.id {
                        model.updateCameraPart(id) { $0.x = nx; $0.y = ny }
                    } else {
                        model.edit.style.cameraX = nx
                        model.edit.style.cameraY = ny
                    }
                }
                .onEnded { _ in start = nil })
        }
    }
}

// MARK: - Blur boxes on the preview

/// The blur boxes showing at the playhead, drawn over the video. Drag a box to move it, drag a
/// corner to resize it, click one to select it.
struct BlurOverlay: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    @Local private var dragStart: (id: UUID, region: BlurRegion, point: CGPoint)?

    private enum Corner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let t = playhead.time
            ZStack(alignment: .topLeading) {
                ForEach(model.edit.blurs) { r in
                    let selected = model.selectedBlur == r.id
                    if r.isActive(at: t) || selected {
                        box(r, selected: selected, active: r.isActive(at: t), size: size)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    private func frame(of r: BlurRegion, in size: CGSize) -> CGRect {
        let n = model.previewRect(of: r)
        return CGRect(x: n.minX * size.width, y: n.minY * size.height, width: n.width * size.width, height: n.height * size.height)
    }

    private func recordingPoint(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        model.recordingPoint(fromPreview: CGPoint(x: p.x / max(size.width, 1), y: p.y / max(size.height, 1)))
    }

    @ViewBuilder
    private func box(_ r: BlurRegion, selected: Bool, active: Bool, size: CGSize) -> some View {
        let f = frame(of: r, in: size)
        let color = selected ? Theme.accent : Color.white
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.white.opacity(0.001))           // catches clicks and drags inside the box
                .overlay(RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(color, style: StrokeStyle(lineWidth: selected ? 2 : 1.5, dash: selected ? [] : [5, 4])))
                .shadow(color: .black.opacity(0.5), radius: 2)
                .frame(width: max(f.width, 6), height: max(f.height, 6))
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("blurOverlay"))
                    .onChanged { g in move(r, g, size: size) }
                    .onEnded { _ in dragStart = nil })
                .onTapGesture { model.selectedBlur = r.id }
            Text(active ? r.kind.label : "\(r.kind.label) (not at this moment)")
                .font(.system(size: 10, weight: .bold))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.9)))
                .foregroundStyle(selected ? Color.white : Color.black)
                .offset(y: -18)
                .allowsHitTesting(false)
            if selected {
                ForEach(Corner.allCases, id: \.self) { c in
                    handle(r, corner: c, frame: f, size: size)
                }
            }
        }
        .offset(x: f.minX, y: f.minY)
        .opacity(active ? 1 : 0.55)
    }

    private func handle(_ r: BlurRegion, corner: Corner, frame f: CGRect, size: CGSize) -> some View {
        let x: CGFloat = (corner == .topLeft || corner == .bottomLeft) ? 0 : f.width
        let y: CGFloat = (corner == .topLeft || corner == .topRight) ? 0 : f.height
        return RoundedRectangle(cornerRadius: 2)
            .fill(Color.white)
            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.accent, lineWidth: 2))
            .frame(width: 12, height: 12)
            .contentShape(Rectangle().inset(by: -6))
            .offset(x: x - 6, y: y - 6)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("blurOverlay"))
                .onChanged { g in resize(r, corner: corner, to: g.location, size: size) }
                .onEnded { _ in dragStart = nil })
    }

    private func move(_ r: BlurRegion, _ g: DragGesture.Value, size: CGSize) {
        model.selectedBlur = r.id
        // Positions are measured on the preview (which doesn't move), not on the box (which does).
        if dragStart?.id != r.id { dragStart = (r.id, r, recordingPoint(g.startLocation, size)) }
        guard let s = dragStart else { return }
        let now = recordingPoint(g.location, size)
        model.updateBlur(r.id) { b in
            b = s.region
            b.move(dx: Double(now.x - s.point.x), dy: Double(now.y - s.point.y))
        }
    }

    private func resize(_ r: BlurRegion, corner: Corner, to p: CGPoint, size: CGSize) {
        model.selectedBlur = r.id
        if dragStart?.id != r.id { dragStart = (r.id, r, .zero) }
        guard let s = dragStart else { return }
        let t = playhead.time
        let old = s.region.rect(at: t)
        let q = recordingPoint(p, size)
        // The opposite corner stays where it is.
        let fx = (corner == .topLeft || corner == .bottomLeft) ? old.maxX : old.minX
        let fy = (corner == .topLeft || corner == .topRight) ? old.maxY : old.minY
        let new = CGRect(x: min(fx, q.x), y: min(fy, q.y), width: max(abs(q.x - fx), 0.01), height: max(abs(q.y - fy), 0.01))
        model.updateBlur(r.id) { b in
            b = s.region
            b.w = Double(new.width)
            b.h = Double(new.height)
            // Then line its edges up with the new box (a moving box changes size around its centre,
            // a still one from its top-left, so measure where it ended up).
            let now = b.rect(at: t)
            b.move(dx: Double(new.minX - now.minX), dy: Double(new.minY - now.minY))
        }
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerNSView {
        let v = PlayerNSView()
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: PlayerNSView, context: Context) {
        if nsView.playerLayer.player !== player { nsView.playerLayer.player = player }
    }
}

final class PlayerNSView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Inspector

struct InspectorView: View {
    @ObservedObject var model: EditorModel
    @Local private var bgTab: BackgroundTab?
    @Local private var uploads: [URL] = []

    private static let swatches: [(id: String, image: NSImage)] =
        BackgroundPreset.all.map { ($0.id, Backdrop.swatch(id: $0.id)) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            rail
            ScrollView {
                if let piece = model.selectedPiece, !piece.removed {
                    sliceEditor(piece)
                } else if let id = model.selectedZoom, let seg = model.edit.zooms.first(where: { $0.id == id }) {
                    zoomEditor(seg)
                } else {
                    tabContent
                }
            }
            .buttonStyle(SoftButtonStyle())
            .tint(Theme.accent)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.stroke))
            .padding(.top, 10)
            .padding(.bottom, 4)
            .padding(.trailing, 12)
        }
        .background(Theme.bg)
    }

    private func closeButton(_ title: String) -> some View {
        Button {
            model.selectedPiece = nil
            model.selectedZoom = nil
        } label: {
            Label(title, systemImage: "arrow.left")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Capsule().fill(Theme.raised))
                .overlay(Capsule().strokeBorder(Theme.stroke))
        }
        .buttonStyle(.plain)
    }

    private func sliceEditor(_ piece: ClipPiece) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            closeButton("Close slice editor")
            section("Speed") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach([1.0, 1.2, 1.4, 1.6, 1.8, 2.0, 3.0], id: \.self) { value in
                        Button {
                            model.setSelectedSpeed(value)
                        } label: {
                            Text(speedLabel(value))
                                .font(.system(size: 12, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(Capsule()
                                    .fill(abs(piece.speed - value) < 0.01 ? Theme.accent : Theme.raised))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button {
                    model.applySelectedSpeedToAll()
                } label: {
                    Label("Apply speed to all slices", systemImage: "checkmark.circle").frame(maxWidth: .infinity)
                }
            }
            section("Slice") {
                Text("This slice is \(formatTime((piece.end - piece.start) / piece.speed)) long in the finished video.")
                    .font(.system(size: 11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                Button(role: .destructive) {
                    model.removeSelectedPiece()
                } label: {
                    Label("Remove slice", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .disabled(!model.canRemoveSelectedPiece)
            }
            section("Cuts") {
                note("Takes a cut away and joins the slices back into one. You can also click a scissors pin on the timeline.")
                let i = model.selectedIndex ?? 0
                HStack(spacing: 8) {
                    Button { model.joinSelected(withNext: false) } label: {
                        Label("Join left", systemImage: "arrow.left.to.line").frame(maxWidth: .infinity)
                    }
                    .disabled(!model.canJoin(i))
                    Button { model.joinSelected(withNext: true) } label: {
                        Label("Join right", systemImage: "arrow.right.to.line").frame(maxWidth: .infinity)
                    }
                    .disabled(!model.canJoin(i + 1))
                }
                .lineLimit(1)
                Button { model.joinAll() } label: {
                    Label("Remove all cuts", systemImage: "scissors.badge.ellipsis").frame(maxWidth: .infinity)
                }
                .disabled(!model.canJoinAny)
            }
        }
        .padding(14)
    }

    private func zoomEditor(_ seg: ZoomSegment) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            closeButton("Close zoom editor")
            section("Zoom level") {
                SliderRow(
                    title: "How close to zoom in on the pointer",
                    value: Binding(get: { seg.scale }, set: { v in model.updateZoom(seg.id) { $0.scale = v } }),
                    range: 1.2...4
                ) { String(format: "%.1f×", $0) }
            }
            section("Camera") {
                Toggle(isOn: Binding(
                    get: { seg.follow },
                    set: { follow in
                        if follow {
                            model.setFollow(true, for: seg.id)
                        } else {
                            model.beginChange()
                            model.setFixedPoint(
                                CGPoint(x: seg.fixedX ?? model.defaultFixedPoint(for: seg).x,
                                        y: seg.fixedY ?? model.defaultFixedPoint(for: seg).y),
                                for: seg.id)
                        }
                    })
                ) {
                    Text("Follow the pointer")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                if seg.follow {
                    Text("The camera moves with the pointer while zoomed in.")
                        .font(.system(size: 11)).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("The camera stays in one place. Drag the dot to choose what to zoom in on.")
                        .font(.system(size: 11)).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                    ZoomPositionPicker(model: model, seg: seg)
                }
                Button {
                    model.setFollowForAllZooms(seg.follow)
                } label: {
                    Label(seg.follow ? "Make all zooms follow" : "Make all zooms stay still",
                          systemImage: "checkmark.circle").frame(maxWidth: .infinity)
                }
            }
            section("Zoom") {
                Text("Drag the block in the timeline to move it, or drag its edges to change how long it lasts.")
                    .font(.system(size: 11)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                Button(role: .destructive) {
                    model.deleteSelectedZoom()
                } label: {
                    Label("Remove zoom", systemImage: "trash").frame(maxWidth: .infinity)
                }
            }
        }
        .padding(14)
    }

    // MARK: - Tabs

    enum Tab: String, CaseIterable, Identifiable {
        case general, crop, cursor, zoom, blur, notes, captions, sound, camera, animations
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "rectangle.inset.filled"
            case .crop: return "crop"
            case .cursor: return "cursorarrow"
            case .zoom: return "plus.magnifyingglass"
            case .blur: return "eye.slash"
            case .notes: return "textformat"
            case .captions: return "captions.bubble"
            case .sound: return "music.note"
            case .camera: return "person.crop.circle"
            case .animations: return "point.topleft.down.to.point.bottomright.curvepath"
            }
        }
        var title: String {
            switch self {
            case .general: return "Background"
            case .crop: return "Crop"
            case .cursor: return "Cursor"
            case .zoom: return "Zoom"
            case .blur: return "Blur private info"
            case .notes: return "Text & arrows"
            case .captions: return "Captions & keys"
            case .sound: return "Music & voice"
            case .camera: return "Camera"
            case .animations: return "Animations"
            }
        }
    }

    enum BackgroundTab: String, CaseIterable, Identifiable {
        case wallpaper = "Wallpaper", gradient = "Gradient", color = "Color", image = "My images"
        var id: String { rawValue }
    }

    private var rail: some View {
        VStack(spacing: 6) {
            // The Camera tab only appears for recordings made with the camera on.
            ForEach(Tab.allCases.filter { $0 != .camera || model.hasCamera }) { t in
                let active = model.selectedPiece == nil && model.selectedZoom == nil && model.inspectorTab == t
                Button {
                    model.selectedPiece = nil
                    model.selectedZoom = nil
                    model.inspectorTab = t
                } label: {
                    Image(systemName: t.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(active ? AnyShapeStyle(Theme.brandGradient) : AnyShapeStyle(Color.clear)))
                        .foregroundStyle(active ? Color.white : Color.white.opacity(0.7))
                        .shadow(color: active ? Theme.accent.opacity(0.45) : .clear, radius: 6)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(t.title)
            }
            Button {
                model.showShortcuts = true
            } label: {
                Image(systemName: "command")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .foregroundStyle(Color.white.opacity(0.7))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Keyboard shortcuts")
            Spacer()
        }
        .padding(.top, 14)
        .frame(width: 46)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.inspectorTab {
        case .general: general
        case .crop: cropPanel
        case .cursor: cursorPanel
        case .zoom: zoomPanel
        case .blur: blurPanel
        case .notes: notesPanel
        case .captions: captionsPanel
        case .sound: soundPanel
        case .camera: cameraPanel
        case .animations: animationsPanel
        }
    }

    // MARK: - Background

    private var backgroundTabBinding: Binding<BackgroundTab> {
        Binding(
            get: {
                if let t = bgTab { return t }
                switch model.edit.style.background {
                case "solid": return .color
                case "image":
                    return model.edit.style.backgroundImage.hasPrefix("/System/") ? .wallpaper : .image
                default: return .gradient
                }
            },
            set: { bgTab = $0 })
    }

    private func useImage(_ url: URL) {
        model.edit.style.background = "image"
        model.edit.style.backgroundImage = url.path
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Background") {
                PillSegments(items: BackgroundTab.allCases, selection: backgroundTabBinding) { $0.rawValue }
                // Your own picture as the background, from any tab.
                Button {
                    if let url = BackgroundLibrary.chooseAndAdd() {
                        uploads = BackgroundLibrary.uploads()
                        bgTab = .image
                        useImage(url)
                    }
                } label: {
                    Label("Upload background…", systemImage: "photo.badge.plus").frame(maxWidth: .infinity)
                }
                .help("Use your own picture (JPG, PNG, HEIC…) behind the video")

                switch backgroundTabBinding.wrappedValue {
                case .wallpaper:
                    if BackgroundLibrary.wallpapers.isEmpty {
                        note("No macOS wallpapers were found on this Mac.")
                    }
                    imageGrid(BackgroundLibrary.wallpapers, deletable: false)
                case .gradient:
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                        ForEach(Self.swatches, id: \.id) { s in
                            swatch(selected: model.edit.style.background == s.id) {
                                Image(nsImage: s.image).resizable()
                            } action: {
                                model.edit.style.background = s.id
                            }
                        }
                    }
                case .color:
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                        ForEach(Self.colors, id: \.self) { hex in
                            let code = String(format: "#%06X", hex)
                            swatch(selected: model.edit.style.background == "solid" && model.edit.style.solidHex == code) {
                                Color(hex: hex)
                            } action: {
                                model.edit.style.background = "solid"
                                model.edit.style.solidHex = code
                            }
                        }
                    }
                    HStack {
                        Text("Custom colour").font(.system(size: 12))
                        Spacer()
                        ColorPicker("", selection: solidColor, supportsOpacity: false).labelsHidden()
                    }
                case .image:
                    if uploads.isEmpty {
                        note("Pictures you upload are kept here so you can reuse them. Right-click one to remove it.")
                    } else {
                        note("Your uploaded pictures. Right-click one to remove it.")
                    }
                    imageGrid(uploads, deletable: true)
                }
                if model.edit.style.background != "solid" {
                    SliderRow(title: "Background blur", value: $model.edit.style.backgroundBlur, range: 0...1, reset: 0) {
                        "\(Int($0 * 100))%"
                    }
                }
            }

            section("Frame") {
                SliderRow(title: "Padding", value: $model.edit.style.padding, range: 0...0.3, reset: StyleSettings().padding) {
                    "\(Int($0 * 100))%"
                }
                SliderRow(title: "Rounded corners", value: $model.edit.style.cornerRadius, range: 0...48, reset: StyleSettings().cornerRadius) {
                    "\(Int($0))"
                }
                SliderRow(title: "Shadow", value: $model.edit.style.shadow, range: 0...1, reset: StyleSettings().shadow) {
                    "\(Int($0 * 100))%"
                }
            }

            if model.edit.hasRemovedParts {
                Button {
                    model.restoreRemovedParts()
                } label: {
                    Label("Bring back removed slices", systemImage: "arrow.uturn.backward.circle")
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(14)
        .onAppear { uploads = BackgroundLibrary.uploads() }
    }

    private static let colors: [UInt32] = [
        0x000000, 0x1C1C1E, 0x2C2C2E, 0x3A3A3C, 0x8E8E93, 0xF2F2F7,
        0xFFFFFF, 0xFF3B30, 0xFF9500, 0xFFCC00, 0x34C759, 0x00C7BE,
        0x30B0C7, 0x007AFF, 0x5856D6, 0xAF52DE, 0xFF2D55, 0xA2845E,
    ]

    private func imageGrid(_ urls: [URL], deletable: Bool) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(urls, id: \.self) { url in
                let selected = model.edit.style.background == "image" && model.edit.style.backgroundImage == url.path
                ImageThumb(url: url)
                    .frame(height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(selected ? .white : Theme.stroke, lineWidth: selected ? 2 : 1))
                    .contentShape(Rectangle())
                    .onTapGesture { useImage(url) }
                    .contextMenu {
                        if deletable {
                            Button("Remove", role: .destructive) {
                                BackgroundLibrary.remove(url)
                                uploads = BackgroundLibrary.uploads()
                            }
                        }
                    }
            }
        }
    }

    // MARK: - Cursor

    private var cursorPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Cursor") {
                SliderRow(title: "Cursor size", value: $model.edit.style.cursorSize, range: 0.8...4, reset: StyleSettings().cursorSize) {
                    String(format: "%.1f×", $0)
                }
            }
            section("Cursor style") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: CursorStyle.allCases.count), spacing: 6) {
                    ForEach(CursorStyle.allCases) { style in
                        cursorTile(style: style, selected: model.edit.style.cursorStyle == style) {
                            model.edit.style.cursorStyle = style
                        }
                        .help(style.label)
                    }
                }
                toggle("Always use pointer cursor", $model.edit.style.alwaysPointer,
                       "Keep the arrow, instead of changing to a hand over links and a text bar over text.")
            }
            if model.edit.style.cursorStyle.hasVariants {
                section("Colour") {
                    CursorColorPicker(style: $model.edit.style)
                }
            }
            section("Behaviour") {
                toggle("Hide cursor if not moving", $model.edit.style.hideIdleCursor, nil)
                toggle("Loop cursor position", $model.edit.style.loopCursor,
                       "Near the end of the video, the cursor moves back to its starting position.")
                toggle("Hide cursor", Binding(
                    get: { !model.edit.style.showCursor }, set: { model.edit.style.showCursor = !$0 }), nil)
            }
            section("Rotation") {
                SliderRow(title: "Rotate cursor", value: $model.edit.style.cursorRotation, range: -45...45, reset: 0) {
                    "\(Int($0))°"
                }
                toggle("Tilt while moving", $model.edit.style.tiltWhileMoving,
                       "Leans with fast sideways movement, settling back upright at rest.")
                if model.edit.style.tiltWhileMoving {
                    SliderRow(title: "Tilt amount", value: $model.edit.style.tiltAmount, range: 0.1...1, reset: StyleSettings().tiltAmount) {
                        "\(Int($0 * 100))%"
                    }
                }
            }
            section("Advanced") {
                SliderRow(title: "Stop cursor movement at the end", value: $model.edit.style.stopCursorAtEnd, range: 0...3, reset: 0) {
                    $0 < 0.05 ? "Off" : String(format: "%.1fs", $0)
                }
                note("The last mouse movement is often towards the Stop button. This holds the cursor still for the end of the video.")
            }
        }
        .padding(14)
    }

    private func cursorTile(style: CursorStyle, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CursorStyleIcon(style: style, look: model.edit.style)
                .frame(width: 26, height: 26)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(RoundedRectangle(cornerRadius: 12).fill(selected ? Theme.accent.opacity(0.16) : Theme.raised))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? Theme.accent : Theme.stroke, lineWidth: selected ? 1.5 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Zoom

    private var zoomPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Zoom") {
                SliderRow(title: "Default zoom level", value: $model.edit.style.zoomScale, range: 1.2...4, reset: StyleSettings().zoomScale) {
                    String(format: "%.1f×", $0)
                }
                note("Used for new zooms and for “Zoom on every click”. Click a purple block in the timeline to change one zoom.")
            }
            section("Quick actions") {
                Button {
                    model.regenerateZooms()
                } label: {
                    Label("Zoom on every click", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                Button {
                    model.removeAllZooms()
                } label: {
                    Label("Remove all zooms", systemImage: "xmark").frame(maxWidth: .infinity)
                }
                .disabled(model.edit.zooms.isEmpty)
            }
        }
        .padding(14)
    }

    // MARK: - Animations

    private var animationsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Zoom animation style") {
                HStack(spacing: 8) {
                    ForEach(ZoomAnimation.allCases) { a in
                        choice(a.label, icon: a == .focused ? "scope" : "wind",
                               selected: model.edit.style.zoomAnimation == a) {
                            model.edit.style.zoomAnimation = a
                        }
                    }
                }
                note(model.edit.style.zoomAnimation == .focused
                     ? "Zooms in and out quickly."
                     : "Zooms in and out slowly and gently.")
            }
            section("Cursor animation style") {
                HStack(spacing: 8) {
                    ForEach(CursorAnimation.allCases) { a in
                        choice(a.label, icon: a == .none ? "cursorarrow" : "cursorarrow.motionlines",
                               selected: model.edit.style.cursorAnimation == a) {
                            model.edit.style.cursorAnimation = a
                            model.edit.style.cursorSmoothing = a.smoothing
                        }
                    }
                }
                note("How smoothly the cursor glides between positions. None shows the movement exactly as recorded.")
            }
        }
        .padding(14)
    }

    // MARK: - Camera

    private var cameraPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let id = model.selectedCameraPart, let part = model.edit.cameraSegments.first(where: { $0.id == id }) {
                cameraPartSection(part)
            } else {
                section("Camera · whole video") {
                    note("How the camera looks everywhere, except in parts you add on the Camera row of the timeline.")
                    toggle("Show camera", $model.edit.style.cameraVisible, nil)
                    PillSegments(items: CameraShape.allCases, selection: $model.edit.style.cameraShape) { $0.label }
                    SliderRow(title: "Size", value: $model.edit.style.cameraSize, range: 0.12...0.6, reset: StyleSettings().cameraSize) {
                        "\(Int(($0 * 100).rounded()))%"
                    }
                }
                section("Position") {
                    note("Drag the camera on the video, or pick a corner.")
                    cornerGrid { x, y in
                        model.edit.style.cameraX = x
                        model.edit.style.cameraY = y
                    }
                }
                section("Parts") {
                    note("Want it somewhere else, bigger, another shape or hidden for a while? Add a part:")
                    Button { model.addCameraPart(from: model.playhead.time) } label: {
                        Label("Add part at playhead", systemImage: "plus.rectangle.on.rectangle").frame(maxWidth: .infinity)
                    }
                }
            }
            section("Border, shadow & mirror") {
                toggle("Mirror", $model.edit.style.cameraMirror, "Shows you as in a mirror, the way you see yourself.")
                SliderRow(title: "Border", value: $model.edit.style.cameraBorder, range: 0...0.02, reset: StyleSettings().cameraBorder) {
                    $0 < 0.0005 ? "Off" : "\(Int(($0 * 1000).rounded()))"
                }
                HStack(spacing: 8) {
                    ForEach(["#FFFFFF", "#111214", "#FF3D9A", "#FF8B42", "#FFB400", "#7C5CFF"], id: \.self) { hex in
                        let on = model.edit.style.cameraBorderHex.uppercased() == hex
                        Button { model.edit.style.cameraBorderHex = hex } label: {
                            Circle().fill(Color(hex: parseHex(hex)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
                                .padding(3)
                                .overlay(Circle().strokeBorder(on ? Color.white : .clear, lineWidth: 2))
                                .frame(width: 30, height: 30)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Border colour")
                    }
                }
                SliderRow(title: "Shadow", value: $model.edit.style.cameraShadow, range: 0...1, reset: StyleSettings().cameraShadow) {
                    $0 < 0.01 ? "Off" : "\(Int(($0 * 100).rounded()))%"
                }
            }
        }
        .padding(14)
    }

    /// Settings for one camera part (selected on the timeline's Camera row).
    private func cameraPartSection(_ part: CameraSegment) -> some View {
        let id = part.id
        func bind<T>(_ get: @escaping (CameraSegment) -> T, _ set: @escaping (inout CameraSegment, T) -> Void) -> Binding<T> {
            Binding(get: { get(model.edit.cameraSegments.first { $0.id == id } ?? part) },
                    set: { v in model.updateCameraPart(id) { set(&$0, v) } })
        }
        let from = formatTime(model.edit.outputTime(forSource: part.start))
        let to = formatTime(model.edit.outputTime(forSource: part.end))
        return VStack(alignment: .leading, spacing: 14) {
            section("Camera · this part") {
                HStack {
                    Text("\(from) – \(to)").font(.system(size: 12, weight: .semibold).monospacedDigit())
                    Spacer()
                    Button("Whole video") { model.selectedCameraPart = nil }
                        .buttonStyle(.link).font(.system(size: 11))
                        .help("Back to the settings for the whole video")
                }
                toggle("Show camera", bind({ $0.visible }, { $0.visible = $1 }), nil)
                PillSegments(items: CameraShape.allCases, selection: bind({ $0.shape }, { $0.shape = $1 })) { $0.label }
                SliderRow(title: "Size", value: bind({ $0.size }, { $0.size = $1 }), range: 0.12...0.9, reset: model.edit.style.cameraSize) {
                    "\(Int(($0 * 100).rounded()))%"
                }
            }
            section("Position in this part") {
                note("Drag the camera on the video, or pick a corner. It glides there as the part starts.")
                cornerGrid { x, y in model.updateCameraPart(id) { $0.x = x; $0.y = y } }
                Button { model.updateCameraPart(id) { $0.x = 0.5; $0.y = 0.5 } } label: {
                    Label("Centre", systemImage: "circle.grid.cross").frame(maxWidth: .infinity)
                }
            }
            Button(role: .destructive) { model.deleteCameraPart(id) } label: {
                Label("Delete this part", systemImage: "trash").frame(maxWidth: .infinity)
            }
        }
    }

    private func cornerGrid(_ set: @escaping (Double, Double) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            Button { set(0.1, 0.12) } label: { Label("Top left", systemImage: "arrow.up.left").frame(maxWidth: .infinity) }
            Button { set(0.9, 0.12) } label: { Label("Top right", systemImage: "arrow.up.right").frame(maxWidth: .infinity) }
            Button { set(0.1, 0.88) } label: { Label("Bottom left", systemImage: "arrow.down.left").frame(maxWidth: .infinity) }
            Button { set(0.9, 0.88) } label: { Label("Bottom right", systemImage: "arrow.down.right").frame(maxWidth: .infinity) }
        }
    }

    private func cameraCorner(_ title: String, _ icon: String, x: Double, y: Double) -> some View {
        Button {
            model.edit.style.cameraX = x
            model.edit.style.cameraY = y
        } label: {
            Label(title, systemImage: icon).frame(maxWidth: .infinity)
        }
    }

    // MARK: - Blur

    private var soundPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Music & voice") {
                note("Added at the playhead. Drag a sound on the timeline to move it, or its edges to shorten it.")
                Button { model.chooseSound() } label: {
                    Label("Add music or a voice file…", systemImage: "music.note").frame(maxWidth: .infinity)
                }
                Button { model.recordingVoice ? model.stopVoice() : model.startVoice() } label: {
                    Label(model.recordingVoice ? "Stop recording" : "Record my voice", systemImage: model.recordingVoice ? "stop.circle.fill" : "mic.fill")
                        .foregroundStyle(model.recordingVoice ? Color(hex: 0xFF4D6D) : Color.white)
                        .frame(maxWidth: .infinity)
                }
                note(model.recordingVoice ? "Recording… speak while the video plays (its sound is off)." : "Plays the video from the playhead while you talk over it.")
            }
            section("Video's own sound") {
                SliderRow(title: "Volume", value: $model.edit.recordingVolume, range: 0...1, reset: 1) { "\(Int(($0 * 100).rounded()))%" }
            }
            ForEach(model.edit.sounds) { s in soundCard(s) }
        }
        .padding(14)
    }

    private func soundCard(_ s: SoundClip) -> some View {
        let id = s.id
        func value(_ key: WritableKeyPath<SoundClip, Double>) -> Binding<Double> {
            Binding(get: { s[keyPath: key] }, set: { v in model.updateSound(id) { $0[keyPath: key] = v } })
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(s.name, systemImage: s.isVoice ? "mic.fill" : "music.note")
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(formatTime(s.length)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim)
            }
            SliderRow(title: "Volume", value: value(\.volume), range: 0...1, reset: 1) { "\(Int(($0 * 100).rounded()))%" }
            SliderRow(title: "Fade in", value: value(\.fadeIn), range: 0...5, reset: 0) { String(format: "%.1f s", $0) }
            SliderRow(title: "Fade out", value: value(\.fadeOut), range: 0...5, reset: 0) { String(format: "%.1f s", $0) }
            Button(role: .destructive) { model.deleteSound(id) } label: {
                Label("Remove", systemImage: "trash").frame(maxWidth: .infinity)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(model.selectedSound == id ? Theme.accent : Color.white.opacity(0.06), lineWidth: model.selectedSound == id ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { model.select(sound: id) }
    }

    private var cropPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Crop") {
                note("Drag the corners or edges of the box on the video to choose the part of the recording to show. Drag inside the box to move it. Zooms are paused while this panel is open.")
                let shapes = EditorModel.cropShapes
                PillSegments(items: shapes.map(\.label), selection: Binding(
                    get: { shapes.first { $0.ratio == model.cropRatio }?.label ?? "Free" },
                    set: { v in model.chooseCropShape(shapes.first { $0.label == v }?.ratio) }
                )) { $0 }
                let c = model.edit.style.cropRect
                let w = Int((c.width * model.sourceSize.width).rounded()), h = Int((c.height * model.sourceSize.height).rounded())
                Text(model.edit.style.isCropped ? "Showing \(w) × \(h) of \(Int(model.sourceSize.width)) × \(Int(model.sourceSize.height))" : "Showing the whole recording")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.dim)
                Button {
                    model.resetCrop()
                } label: {
                    Label("Reset crop", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                }
                .disabled(!model.edit.style.isCropped)
            }
        }
        .padding(14)
    }

    private var blurPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Blur private info") {
                note("Add a box, drag it over the private information on the video, then set when it starts and ends. Use Follow movement if the page scrolls.")
                Button {
                    model.addBlur()
                } label: {
                    Label("Add blur at playhead", systemImage: "plus.rectangle.on.rectangle").frame(maxWidth: .infinity)
                }
            }
            let ordered = model.edit.blurs.sorted { $0.start < $1.start }
            ForEach(Array(ordered.enumerated()), id: \.element.id) { i, r in
                blurCard(r, number: i + 1)
            }
        }
        .padding(14)
    }

    private func blurCard(_ r: BlurRegion, number: Int) -> some View {
        let id = r.id
        let selected = model.selectedBlur == id
        let tracking = model.trackingBlur == id
        let from = formatTime(model.edit.outputTime(forSource: r.start))
        let to = formatTime(model.edit.outputTime(forSource: r.end))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("BOX \(number)")
                    .font(.system(size: 10.5, weight: .bold)).kerning(0.6)
                    .foregroundStyle(selected ? Theme.accent : Theme.dim)
                Spacer()
                Text("\(from) – \(to)").font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            PillSegments(items: BlurKind.allCases, selection: Binding(
                get: { r.kind }, set: { v in model.updateBlur(id) { $0.kind = v } }
            )) { $0.label }
            SliderRow(title: "Strength", value: Binding(
                get: { r.strength }, set: { v in model.updateBlur(id) { $0.strength = v } }
            ), range: 0...1, reset: 0.5) { "\(Int(($0 * 100).rounded()))%" }
            HStack(spacing: 8) {
                Button { model.updateBlur(id) { $0.start = model.playhead.time } } label: {
                    Label("Start here", systemImage: "arrow.right.to.line").frame(maxWidth: .infinity)
                }
                .help("Start this box at the playhead")
                Button { model.updateBlur(id) { $0.end = model.playhead.time } } label: {
                    Label("End here", systemImage: "arrow.left.to.line").frame(maxWidth: .infinity)
                }
                .help("End this box at the playhead")
            }
            if tracking {
                HStack(spacing: 8) {
                    ProgressView(value: model.trackingProgress).progressViewStyle(.linear).tint(Theme.accent)
                    Button("Stop") { model.stopTracking() }.fixedSize()
                }
                note("Following the movement…")
            } else {
                Button { model.trackBlur(id) } label: {
                    Label(r.track.isEmpty ? "Follow movement" : "Follow movement again", systemImage: "scope")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.trackingBlur != nil)
                .help("Moves the box with what it covers, e.g. while the page scrolls")
                if !r.track.isEmpty {
                    HStack {
                        note("This box follows the movement.")
                        Spacer()
                        Button("Stop following") { model.updateBlur(id) { $0.track = [] } }
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                }
            }
            Button(role: .destructive) { model.deleteBlur(id) } label: {
                Label("Delete box", systemImage: "trash").frame(maxWidth: .infinity)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(selected ? Theme.accent.opacity(0.10) : Color.white.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Theme.accent : Theme.stroke, lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedBlur = id
            // Show the box: go to its start if the playhead is outside it.
            if !r.isActive(at: model.playhead.time) { model.seek(to: r.start) }
        }
    }

    // MARK: - Small pieces

    private var divider: some View { Rectangle().fill(Theme.stroke).frame(height: 1) }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
    }

    private func toggle(_ title: String, _ value: Binding<Bool>, _ detail: String?) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12))
                if let detail { note(detail) }
            }
            Spacer(minLength: 10)
            Toggle("", isOn: value).toggleStyle(.switch).controlSize(.small).tint(Theme.accent).labelsHidden()
        }
    }

    private func choice(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 14))
                Text(title).font(.system(size: 11))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12).fill(selected ? Theme.accent.opacity(0.16) : Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected ? Theme.accent : Theme.stroke, lineWidth: selected ? 1.5 : 1))
            .foregroundStyle(selected ? Color.white : Color.white.opacity(0.8))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var solidColor: Binding<Color> {
        Binding(
            get: { Color(hex: parseHex(model.edit.style.solidHex)) },
            set: { c in
                guard let ns = NSColor(c).usingColorSpace(.sRGB) else { return }
                model.edit.style.solidHex = String(
                    format: "#%02X%02X%02X",
                    Int((ns.redComponent * 255).rounded()),
                    Int((ns.greenComponent * 255).rounded()),
                    Int((ns.blueComponent * 255).rounded()))
            })
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        // Each group of settings sits on its own soft card.
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .bold))
                .kerning(0.6)
                .foregroundStyle(Theme.dim)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.06)))
    }

    private func swatch<Content: View>(
        selected: Bool, @ViewBuilder _ content: () -> Content, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            content()
                .frame(height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? .white : Theme.stroke, lineWidth: selected ? 2 : 1))
        }
        .buttonStyle(.plain)
    }
}

/// A small preview of a background picture, loaded in the background.
struct ImageThumb: View {
    let url: URL
    @Local private var image: NSImage?

    var body: some View {
        ZStack {
            Theme.raised
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        }
        .task(id: url) {
            let path = url.path
            let cg = await Task.detached(priority: .utility) { BackgroundLibrary.image(at: path, maxSide: 240) }.value
            image = cg.map { NSImage(cgImage: $0, size: .zero) }
        }
    }
}

/// The artwork shown on each cursor style button.
struct CursorStyleIcon: View {
    let style: CursorStyle
    /// The panel's current settings (colours) to draw the icon with.
    var look = StyleSettings()
    @Local private var image: NSImage?

    var body: some View {
        ZStack {
            // A transparent base so the view has a size (and appears) before its picture loads.
            Color.clear
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit) }
        }
        .task(id: style.rawValue + look.cursorVariant.rawValue + look.cursorColor + look.cursorStroke) {
            var s = StyleSettings()
            s.cursorStyle = style
            s.cursorVariant = look.cursorVariant
            s.cursorColor = look.cursorColor
            s.cursorStroke = look.cursorStroke
            s.alwaysPointer = true
            guard let sprite = SceneBuilder.styleSprite(for: s),
                  let cg = CIContext().createCGImage(sprite.image, from: sprite.image.extent) else { return }
            image = NSImage(cgImage: cg, size: .zero)
        }
    }
}

// MARK: - Shortcuts guide

struct ShortcutsGuide: View {
    @Binding var isPresented: Bool

    private static let groups: [(String, [(String, String)])] = [
        ("Playback", [
            ("Space  or  K", "Play / pause"),
            ("←  /  →", "Move back / forward one frame"),
            ("⇧←  /  ⇧→", "Move back / forward one second"),
            ("⌘←  /  ⌘→", "Go to first / last frame"),
            ("J", "Jump back one second"),
            ("L", "Play"),
        ]),
        ("Slices", [
            ("C", "Split the slice at the mouse (or playhead)"),
            ("Delete", "Remove the slice under the mouse"),
            ("X", "Remove the slice up to the previous cut"),
            ("S", "Set slice speed (opens the slice editor)"),
        ]),
        ("Zooms", [
            ("1 – 9, 0", "Set zoom level (1×, 1.2×, 1.4× … 2.6×; 0 = 1.46×)"),
            ("−  /  =", "Decrease / increase zoom level"),
            ("A  /  M", "Follow the pointer / stay in one place"),
            ("⌘D", "Duplicate zoom"),
            ("Delete", "Remove the zoom under the mouse"),
        ]),
        ("Editor", [
            ("⌘Z  /  ⇧⌘Z", "Undo / redo"),
            ("Esc", "Close the slice or zoom editor, leave cut mode"),
            ("⌘=  /  ⌘−", "Zoom the timeline in / out (⌘0 fits everything)"),
            ("⇧⌘E", "Export"),
            ("⌘/", "Show this guide"),
        ]),
        ("Recording (works from any app)", [
            ("⌥⌘3", "Start recording the screen — press again to stop"),
            ("⌥⌘4", "Start recording the chosen window — press again to stop"),
        ]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Shortcuts Guide", systemImage: "keyboard").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Done") { isPresented = false }.keyboardShortcut(.defaultAction)
            }
            .padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Self.groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.0).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.dim)
                            ForEach(group.1, id: \.0) { row in
                                HStack(spacing: 12) {
                                    Text(row.0)
                                        .font(.system(size: 12, weight: .semibold).monospaced())
                                        .padding(.horizontal, 8).padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.raised))
                                        .frame(width: 130, alignment: .leading)
                                    Text(row.1).font(.system(size: 13))
                                }
                            }
                        }
                    }
                    Text("Slice and zoom shortcuts act on whatever the mouse is over in the timeline, or on the selected item.")
                        .font(.system(size: 11)).foregroundStyle(Theme.dim)
                }
                .padding(18)
            }
        }
        .frame(width: 520, height: 560)
        .preferredColorScheme(.dark)
    }
}

/// A still of the recording with a dot that marks where a manual zoom centres.
struct ZoomPositionPicker: View {
    @ObservedObject var model: EditorModel
    let seg: ZoomSegment
    @Local private var image: NSImage?
    @Local private var dragging = false

    var body: some View {
        let aspect = model.sourceSize.width / max(model.sourceSize.height, 1)
        let point = CGPoint(
            x: seg.fixedX ?? model.defaultFixedPoint(for: seg).x,
            y: seg.fixedY ?? model.defaultFixedPoint(for: seg).y)
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if let image {
                    Image(nsImage: image).resizable()
                } else {
                    Theme.raised
                }
                Circle()
                    .fill(Color(hex: 0x1C1E26))
                    .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.6), radius: 6)
                    .frame(width: 26, height: 26)
                    .offset(x: point.x * geo.size.width - 13, y: point.y * geo.size.height - 13)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if !dragging {
                        dragging = true
                        model.beginChange()
                    }
                    model.setFixedPoint(
                        CGPoint(x: v.location.x / geo.size.width, y: v.location.y / geo.size.height), for: seg.id)
                }
                .onEnded { _ in dragging = false })
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.stroke))
        .task(id: seg.id) {
            image = await model.thumbnail(at: min(seg.start + 0.5, seg.end))
        }
    }
}

// MARK: - Text & arrows, captions and keys panels

private let noteColors: [String] = ["#FF3D9A", "#FF8B42", "#FFB400", "#FFFFFF", "#111111", "#2F6FE0", "#2FA86B", "#E53935"]

extension InspectorView {
    var notesPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Text & arrows") {
                note("Add a title, a label, an arrow or a box. Drag it on the video to place it; drag its block on the timeline to change when it shows. Arrows and boxes stay on the right spot while the video zooms.")
                HStack(spacing: 8) {
                    ForEach(NoteKind.allCases) { k in
                        Button { model.addNote(k, from: model.playhead.time) } label: {
                            Label(k.label, systemImage: k.icon).lineLimit(1).fixedSize().frame(maxWidth: .infinity)
                        }
                        .help("Add \(k.label.lowercased()) at the playhead")
                    }
                }
            }
            let ordered = model.edit.notes.sorted { $0.start < $1.start }
            ForEach(Array(ordered.enumerated()), id: \.element.id) { i, n in
                noteCard(n, number: i + 1)
            }
        }
        .padding(14)
    }

    private func noteCard(_ n: Note, number: Int) -> some View {
        let id = n.id
        let selected = model.selectedNote == id
        let from = formatTime(model.edit.outputTime(forSource: n.start))
        let to = formatTime(model.edit.outputTime(forSource: n.end))
        func bind<T>(_ get: @escaping (Note) -> T, _ set: @escaping (inout Note, T) -> Void) -> Binding<T> {
            Binding(get: { get(model.edit.notes.first { $0.id == id } ?? n) },
                    set: { v in model.updateNote(id) { set(&$0, v) } })
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("\(n.kind.label.uppercased()) \(number)", systemImage: n.kind.icon)
                    .font(.system(size: 10.5, weight: .bold)).kerning(0.6)
                    .foregroundStyle(selected ? Theme.accent : Theme.dim)
                Spacer()
                Text("\(from) – \(to)").font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            if selected {
                if n.kind == .text {
                    TextField("Your text", text: bind({ $0.text }, { $0.text = $1 }), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                    PillSegments(items: [true, false], selection: bind({ $0.filled }, { $0.filled = $1 })) { $0 ? "Label" : "Plain" }
                    SliderRow(title: "Size", value: bind({ $0.size }, { $0.size = $1 }), range: 0.025...0.14, reset: 0.05) {
                        "\(Int(($0 * 1000).rounded()))"
                    }
                    HStack(spacing: 8) {
                        Button { model.updateNote(id) { $0.x = 0.5; $0.y = 0.12 } } label: { Text("Top").frame(maxWidth: .infinity) }
                        Button { model.updateNote(id) { $0.x = 0.5; $0.y = 0.5 } } label: { Text("Centre").frame(maxWidth: .infinity) }
                        Button { model.updateNote(id) { $0.x = 0.5; $0.y = 0.86 } } label: { Text("Bottom").frame(maxWidth: .infinity) }
                    }
                } else {
                    SliderRow(title: "Thickness", value: bind({ $0.size }, { $0.size = $1 }), range: 0.002...0.02, reset: 0.006) {
                        "\(Int(($0 * 1000).rounded()))"
                    }
                }
                HStack(spacing: 7) {
                    ForEach(noteColors, id: \.self) { hex in
                        let on = n.colorHex.uppercased() == hex.uppercased()
                        Button { model.updateNote(id) { $0.colorHex = hex } } label: {
                            Circle().fill(Color(cgColor: OverlayRenderer.color(hex)))
                                .frame(width: 22, height: 22)
                                .overlay(Circle().strokeBorder(Color.white.opacity(on ? 1 : 0.25), lineWidth: on ? 2.5 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 8) {
                    Button { model.updateNote(id) { $0.start = model.playhead.time } } label: {
                        Label("Start here", systemImage: "arrow.right.to.line").frame(maxWidth: .infinity)
                    }
                    Button { model.updateNote(id) { $0.end = model.playhead.time } } label: {
                        Label("End here", systemImage: "arrow.left.to.line").frame(maxWidth: .infinity)
                    }
                }
                Button(role: .destructive) { model.deleteNote(id) } label: {
                    Label("Delete", systemImage: "trash").frame(maxWidth: .infinity)
                }
            } else if n.kind == .text {
                Text(n.text).font(.system(size: 12)).lineLimit(2).foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(selected ? Theme.accent.opacity(0.10) : Color.white.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Theme.accent : Theme.stroke, lineWidth: selected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedNote = id
            if !n.isActive(at: model.playhead.time) { model.seek(to: min(n.start + 0.3, (n.start + n.end) / 2)) }
        }
    }

    var captionsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            section("Captions") {
                note("Turns what you say into subtitles. It listens to the microphone in this recording; for most languages this happens right on your Mac. You can fix any word below.")
                if let p = model.captionProgress {
                    HStack(spacing: 8) {
                        ProgressView(value: p).progressViewStyle(.linear).tint(Theme.accent)
                        Button("Stop") { model.stopCaptions() }.fixedSize()
                    }
                    note("Listening to the recording…")
                } else {
                    Picker("Language", selection: Binding(
                        get: { CaptionMaker.language }, set: { CaptionMaker.language = $0; model.objectWillChange.send() })) {
                        ForEach(CaptionMaker.languages, id: \.code) { l in Text(l.name).tag(l.code) }
                    }
                    .controlSize(.small)
                    Button { model.makeCaptions() } label: {
                        Label(model.edit.captions.isEmpty ? "Make captions" : "Make captions again", systemImage: "captions.bubble")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!model.hasSpeechAudio)
                    if !model.hasSpeechAudio {
                        note("This recording has no sound to listen to. Turn on Record microphone before recording.")
                    }
                }
                if let err = model.captionError {
                    Text(err).font(.system(size: 11)).foregroundStyle(Color(hex: 0xFF6B6B)).fixedSize(horizontal: false, vertical: true)
                }
                if !model.edit.captions.isEmpty {
                    toggle("Show captions", $model.edit.style.captionsVisible, nil)
                    SliderRow(title: "Size", value: $model.edit.style.captionSize, range: 0.025...0.08, reset: 0.045) {
                        "\(Int(($0 * 1000).rounded()))"
                    }
                }
            }
            if !model.edit.captions.isEmpty {
                section("Lines") {
                    let ordered = model.edit.captions.sorted { $0.start < $1.start }
                    ForEach(ordered) { line in
                        captionRow(line)
                    }
                    Button(role: .destructive) { model.deleteAllCaptions() } label: {
                        Label("Delete all captions", systemImage: "trash").frame(maxWidth: .infinity)
                    }
                }
            }
            section("Keys pressed") {
                let count = model.rec.keys?.count ?? 0
                if count == 0 {
                    note("No keyboard shortcuts were recorded. Switch on “Show keys pressed” on the home screen before you record, and shortcuts like ⌘C appear on the video.")
                } else {
                    note("\(count) shortcut\(count == 1 ? "" : "s") recorded. Only keys with ⌘, ⌃ or ⌥ and keys like Return or Esc are kept — never normal typing.")
                    toggle("Show keys pressed", $model.edit.style.keysVisible, nil)
                    SliderRow(title: "Size", value: $model.edit.style.keysSize, range: 0.03...0.09, reset: 0.05) {
                        "\(Int(($0 * 1000).rounded()))"
                    }
                }
            }
        }
        .padding(14)
    }

    private func captionRow(_ line: CaptionLine) -> some View {
        let id = line.id
        let active = line.start <= model.playhead.time && model.playhead.time <= line.end
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button { model.seek(to: line.start + 0.05) } label: {
                    Text(formatTime(model.edit.outputTime(forSource: line.start)))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(active ? Theme.accent : Theme.dim)
                }
                .buttonStyle(.plain)
                .help("Go to this line")
                Spacer()
                Button { model.deleteCaption(id) } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.dim)
                }
                .buttonStyle(.plain)
                .help("Delete this line")
            }
            TextField("", text: Binding(
                get: { model.edit.captions.first { $0.id == id }?.text ?? line.text },
                set: { v in model.updateCaption(id, text: v) }), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .lineLimit(1...3)
        }
    }
}

// MARK: - Text, arrows and boxes on the preview

struct NoteOverlay: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var playhead: PlayheadState
    @Local private var dragStart: (id: UUID, note: Note, point: CGPoint)?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let t = playhead.time
            ZStack(alignment: .topLeading) {
                ForEach(model.edit.notes) { n in
                    let selected = model.selectedNote == n.id
                    if n.isActive(at: t) || selected {
                        item(n, selected: selected, active: n.isActive(at: t), size: size)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    private func toRecording(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        model.recordingPoint(fromPreview: CGPoint(x: p.x / max(size.width, 1), y: p.y / max(size.height, 1)))
    }

    private func onPreview(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        let q = model.previewPoint(fromRecording: p)
        return CGPoint(x: q.x * size.width, y: q.y * size.height)
    }

    @ViewBuilder
    private func item(_ n: Note, selected: Bool, active: Bool, size: CGSize) -> some View {
        let color = selected ? Theme.accent : Color.white
        switch n.kind {
        case .text:
            let canvas = model.previewCanvas
            let px = OverlayRenderer.textSize(n, canvas: canvas)
            let w = px.width / max(canvas.width, 1) * size.width, h = px.height / max(canvas.height, 1) * size.height
            let cx = CGFloat(n.x) * size.width, cy = CGFloat(n.y) * size.height
            outline(color: color, selected: selected)
                .frame(width: max(w, 20), height: max(h, 14))
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("noteOverlay"))
                    .onChanged { g in
                        model.selectedNote = n.id
                        if dragStart?.id != n.id { model.beginChange(); dragStart = (n.id, n, .zero) }
                        guard let s = dragStart else { return }
                        model.updateNote(n.id) {
                            $0.x = min(max(s.note.x + Double(g.translation.width / max(size.width, 1)), 0), 1)
                            $0.y = min(max(s.note.y + Double(g.translation.height / max(size.height, 1)), 0), 1)
                        }
                    }
                    .onEnded { _ in dragStart = nil })
                .onTapGesture { model.selectedNote = n.id }
                .position(x: cx, y: cy)
                .opacity(active ? 1 : 0.5)
        case .box:
            let r = model.previewRect(ofRecording: CGRect(x: n.x, y: n.y, width: n.w, height: n.h))
            let f = CGRect(x: r.minX * size.width, y: r.minY * size.height, width: r.width * size.width, height: r.height * size.height)
            ZStack(alignment: .topLeading) {
                outline(color: color, selected: selected)
                    .frame(width: max(f.width, 8), height: max(f.height, 8))
                    .gesture(moveGesture(n, size: size))
                    .onTapGesture { model.selectedNote = n.id }
                if selected {
                    handle().offset(x: f.width - 7, y: f.height - 7)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("noteOverlay"))
                            .onChanged { g in
                                if dragStart?.id != n.id { model.beginChange(); dragStart = (n.id, n, .zero) }
                                let q = toRecording(g.location, size)
                                model.updateNote(n.id) { $0.w = max(Double(q.x) - $0.x, 0.01); $0.h = max(Double(q.y) - $0.y, 0.01) }
                            }
                            .onEnded { _ in dragStart = nil })
                }
            }
            .offset(x: f.minX, y: f.minY)
            .opacity(active ? 1 : 0.5)
        case .arrow:
            let a = onPreview(CGPoint(x: n.x, y: n.y), size), b = onPreview(CGPoint(x: n.x2, y: n.y2), size)
            ZStack(alignment: .topLeading) {
                Path { p in p.move(to: a); p.addLine(to: b) }
                    .stroke(color.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .allowsHitTesting(false)
                // The middle moves the whole arrow; the ends move one end each.
                handle(round: true, big: true).position(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                    .gesture(moveGesture(n, size: size))
                    .onTapGesture { model.selectedNote = n.id }
                if selected {
                    handle(round: true).position(a).gesture(endGesture(n, tail: true, size: size))
                    handle(round: true).position(b).gesture(endGesture(n, tail: false, size: size))
                }
            }
            .opacity(active ? 1 : 0.5)
        }
    }

    private func outline(color: Color, selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.white.opacity(0.001))
            .overlay(RoundedRectangle(cornerRadius: 4)
                .strokeBorder(color, style: StrokeStyle(lineWidth: selected ? 2 : 1.5, dash: selected ? [] : [5, 4])))
            .shadow(color: .black.opacity(0.5), radius: 2)
    }

    private func handle(round: Bool = false, big: Bool = false) -> some View {
        let d: CGFloat = big ? 16 : 14
        return RoundedRectangle(cornerRadius: round ? d / 2 : 3)
            .fill(Color.white)
            .overlay(RoundedRectangle(cornerRadius: round ? d / 2 : 3).strokeBorder(Theme.accent, lineWidth: 2))
            .frame(width: d, height: d)
            .contentShape(Rectangle().inset(by: -6))
    }

    /// Moves a box or an arrow, measured on the recording.
    private func moveGesture(_ n: Note, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("noteOverlay"))
            .onChanged { g in
                model.selectedNote = n.id
                if dragStart?.id != n.id { model.beginChange(); dragStart = (n.id, n, toRecording(g.startLocation, size)) }
                guard let s = dragStart else { return }
                let now = toRecording(g.location, size)
                let dx = Double(now.x - s.point.x), dy = Double(now.y - s.point.y)
                model.updateNote(n.id) {
                    $0.x = s.note.x + dx; $0.y = s.note.y + dy
                    $0.x2 = s.note.x2 + dx; $0.y2 = s.note.y2 + dy
                }
            }
            .onEnded { _ in dragStart = nil }
    }

    private func endGesture(_ n: Note, tail: Bool, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("noteOverlay"))
            .onChanged { g in
                if dragStart?.id != n.id { model.beginChange(); dragStart = (n.id, n, .zero) }
                let q = toRecording(g.location, size)
                model.updateNote(n.id) {
                    if tail { $0.x = Double(q.x); $0.y = Double(q.y) } else { $0.x2 = Double(q.x); $0.y2 = Double(q.y) }
                }
            }
            .onEnded { _ in dragStart = nil }
    }
}


/// The crop box, drawn on the whole recording while the Crop panel is open.
struct CropOverlay: View {
    @ObservedObject var model: EditorModel
    @Local private var dragStart: CGRect?

    private enum Grip: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
        var left: Bool { self == .topLeft || self == .left || self == .bottomLeft }
        var right: Bool { self == .topRight || self == .right || self == .bottomRight }
        var top: Bool { self == .topLeft || self == .top || self == .topRight }
        var bottom: Bool { self == .bottomLeft || self == .bottom || self == .bottomRight }
        var corner: Bool { (left || right) && (top || bottom) }
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            // Where the whole recording sits on the preview (it is not zoomed while cropping).
            let whole = model.previewRect(ofRecording: CGRect(x: 0, y: 0, width: 1, height: 1))
            let F = CGRect(x: whole.minX * size.width, y: whole.minY * size.height,
                           width: whole.width * size.width, height: whole.height * size.height)
            let c = model.edit.style.cropRect
            let box = CGRect(x: F.minX + c.minX * F.width, y: F.minY + c.minY * F.height,
                             width: c.width * F.width, height: c.height * F.height)
            ZStack(alignment: .topLeading) {
                // Darken what is cropped away.
                Path { p in
                    p.addRect(F)
                    p.addRect(box)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                // Thirds, to help line things up.
                Path { p in
                    for i in 1...2 {
                        let x = box.minX + box.width * CGFloat(i) / 3, y = box.minY + box.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: box.minY)); p.addLine(to: CGPoint(x: x, y: box.maxY))
                        p.move(to: CGPoint(x: box.minX, y: y)); p.addLine(to: CGPoint(x: box.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.35), lineWidth: 1)
                .allowsHitTesting(false)
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .overlay(Rectangle().strokeBorder(Color.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX, y: box.minY)
                    .gesture(drag(nil, frame: F))
                ForEach(Grip.allCases.filter { model.cropRatio == nil || $0.corner }, id: \.self) { g in
                    grip(g)
                        .position(x: g.left ? box.minX : g.right ? box.maxX : box.midX,
                                  y: g.top ? box.minY : g.bottom ? box.maxY : box.midY)
                        .gesture(drag(g, frame: F))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    private func grip(_ g: Grip) -> some View {
        let w: CGFloat = g.corner ? 16 : (g.top || g.bottom ? 26 : 7)
        let h: CGFloat = g.corner ? 16 : (g.top || g.bottom ? 7 : 26)
        return RoundedRectangle(cornerRadius: 3)
            .fill(Color.white)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.accent, lineWidth: 2))
            .frame(width: w, height: h)
            .shadow(color: .black.opacity(0.4), radius: 2)
            .contentShape(Rectangle().inset(by: -8))
    }

    /// Moves the box (grip nil) or resizes it from one corner or edge.
    private func drag(_ grip: Grip?, frame F: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("cropOverlay"))
            .onChanged { g in
                if dragStart == nil { model.beginChange(); dragStart = model.edit.style.cropRect }
                guard let r0 = dragStart else { return }
                let dx = g.translation.width / max(F.width, 1), dy = g.translation.height / max(F.height, 1)
                let minSide: CGFloat = 0.05
                guard let grip else {
                    model.setCrop(r0.offsetBy(dx: dx, dy: dy))
                    return
                }
                var x0 = r0.minX, x1 = r0.maxX, y0 = r0.minY, y1 = r0.maxY
                if grip.left { x0 = min(max(x0 + dx, 0), x1 - minSide) }
                if grip.right { x1 = max(min(x1 + dx, 1), x0 + minSide) }
                if grip.top { y0 = min(max(y0 + dy, 0), y1 - minSide) }
                if grip.bottom { y1 = max(min(y1 + dy, 1), y0 + minSide) }
                if let ratio = model.cropRatio {
                    // Keep the chosen shape: the width leads, the far corner stays put.
                    let k = CGFloat(ratio) * model.sourceSize.height / max(model.sourceSize.width, 1)
                    var w = x1 - x0, h = w / k
                    let room = grip.top ? y1 : 1 - y0
                    if h > room { h = room; w = h * k }
                    if grip.left { x0 = x1 - w } else { x1 = x0 + w }
                    if grip.top { y0 = y1 - h } else { y1 = y0 + h }
                }
                model.setCrop(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            }
            .onEnded { _ in dragStart = nil }
    }
}

/// "Add clip": a video from this Mac, or one of your other recordings.
struct AddClipList: View {
    @ObservedObject var model: EditorModel
    @Binding var isPresented: Bool
    @Local private var recordings: [ProjectSummary] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Goes in at the playhead").font(.system(size: 11)).foregroundStyle(Theme.dim)
            Button {
                isPresented = false
                DispatchQueue.main.async { model.chooseVideo() }
            } label: {
                Label("Video from this Mac…", systemImage: "film").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            Text("YOUR OTHER RECORDINGS").font(.system(size: 10.5, weight: .bold)).kerning(0.6).foregroundStyle(Theme.dim)
            if recordings.isEmpty {
                Text("None yet").font(.system(size: 12)).foregroundStyle(Theme.dim)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(recordings) { r in
                        Button {
                            isPresented = false
                            model.add(files: [r.dir])
                        } label: {
                            HStack(spacing: 10) {
                                Group {
                                    if let img = NSImage(contentsOf: ProjectStore.thumbURL(r.dir)) {
                                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                                    } else { Color.white.opacity(0.08) }
                                }
                                .frame(width: 72, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    Text(formatTime(r.duration, tenths: false)).font(.system(size: 11)).foregroundStyle(Theme.dim)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: min(CGFloat(recordings.count) * 56, 320))
        }
        .padding(16)
        .frame(width: 320)
        .background(Theme.bg.scaleEffect(1.5))
        .onAppear {
            recordings = ProjectStore.list().filter {
                $0.dir.lastPathComponent != model.dir.lastPathComponent && $0.dir.pathExtension == ProjectStore.ext
            }.map { r in
                // How long it really is, after its own cuts.
                guard var e = try? ProjectStore.loadEdit(dir: r.dir) else { return r }
                e.normalize()
                return ProjectSummary(dir: r.dir, name: r.name, createdAt: r.createdAt, duration: e.finalDuration)
            }
        }
    }
}
