import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Playhead time lives in its own object so 60 updates a second only
/// redraw the playhead and the time label.
final class PlayheadState: ObservableObject {
    /// Where playback starts from (the solid white line).
    @Published var time: Double = 0
    /// Where the mouse is hovering over the timeline, if it is.
    @Published var hover: Double?
    /// Which row of the timeline the mouse is over.
    @Published var hoverRow: TimelineRow = .none
}

enum TimelineRow { case none, clip, zoom, blur, notes, sound, camera }

enum ExportState: Equatable {
    case idle
    case running(Double)
    case done(URL)
    case failed(String)
}

@MainActor
final class EditorModel: ObservableObject {
    let dir: URL
    /// What was recorded, with the moments around added videos moved to where they are now.
    private(set) var rec: RecordingInfo
    /// The camera recording beside the screen, if there is one.
    private(set) var cameraAsset: AVAsset?
    var hasCamera: Bool { cameraAsset != nil }
    /// The recording, with any added videos in place.
    private(set) var asset: AVAsset
    let player = AVPlayer()
    let playhead = PlayheadState()

    @Published var edit: EditState {
        didSet {
            guard edit != oldValue else { return }
            recordAutoUndo(from: oldValue)
            scheduleRefresh()
            scheduleSave()
            if let p = selectedPiece, !edit.pieces.contains(p) { selectedPiece = nil }
        }
    }
    @Published var selectedZoom: UUID? {
        didSet { if selectedZoom != nil { selectedSound = nil } }
    }
    /// The blur box being edited (shown with handles on the preview).
    @Published var selectedBlur: UUID? {
        didSet { if selectedBlur != nil { selectedNote = nil; selectedSound = nil } }
    }
    /// The camera part being edited (the Camera tab then changes that part only).
    @Published var selectedCameraPart: UUID? {
        didSet { if selectedCameraPart != nil { selectedNote = nil; selectedSound = nil } }
    }
    /// The text, arrow or box being edited.
    @Published var selectedNote: UUID? {
        didSet {
            if selectedNote != nil {
                selectedSound = nil
                if selectedBlur != nil { selectedBlur = nil }
                if selectedCameraPart != nil { selectedCameraPart = nil }
            }
        }
    }
    /// The music or voice-over being edited.
    @Published var selectedSound: UUID?
    /// While a video is being added: how far along (0…1).
    @Published var clipProgress: Double?
    @Published var addError: String?
    @Published var recordingVoice = false
    var clipTask: Task<Void, Never>?
    var clipSession: AVAssetExportSession?
    var voice: (recorder: AVAudioRecorder, file: String, start: Double)?
    /// The blur whose movement is being followed right now, and how far along that is (0…1).
    @Published var trackingBlur: UUID?
    @Published var trackingProgress = 0.0
    private var trackingTask: Task<Void, Never>?
    /// The clip piece that is selected in the timeline.
    @Published var selectedPiece: ClipPiece? {
        didSet { if selectedPiece != nil { selectedSound = nil } }
    }
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var showShortcuts = false
    /// How far the timeline is zoomed in (1 = the whole video fits).
    @Published var timelineZoom = 1.0
    /// How far the zoomed-in timeline is scrolled, in points (kept up to date by the timeline).
    var timelineScrollX = 0.0
    /// Width of the visible part of the timeline (kept up to date by the timeline).
    var timelineVisibleWidth = 1000.0
    /// During a trackpad pinch: the point of the timeline under the fingers (as a fraction of its
    /// length) and where that point is on screen, so zooming keeps it in place.
    var timelineZoomAnchor: (fraction: Double, onScreen: Double)?
    /// Which panel the side bar shows.
    @Published var inspectorTab: InspectorView.Tab = .general {
        // The Crop panel shows the whole recording, so the preview changes when it opens or closes.
        didSet { if (inspectorTab == .crop) != (oldValue == .crop) { scheduleRefresh() } }
    }
    /// While the Crop panel is open the preview shows the whole recording (without zooms),
    /// with the crop box on top of it.
    var cropEditing: Bool { inspectorTab == .crop }

    func zoomTimeline(by factor: Double) {
        timelineZoom = min(max(timelineZoom * factor, 1), 16)
    }
    /// Scissors mode: the next click on the clip splits it there.
    @Published var cutMode = false
    @Published var isPlaying = false
    @Published var export: ExportState = .idle

    private let box: SceneBox
    private let sprites: [Int: CursorSprite]
    private var track: CursorTrack
    private var trackSmoothing: Double
    private var refreshQueued = false
    private var saveWork: DispatchWorkItem?
    /// Counts saves; only the newest one is written.
    private var saveGeneration = 0
    private let latestSave = LockedInt()
    /// Set when saving failed, so the editor can say so instead of losing edits quietly.
    @Published var saveError: String?
    private var isClosed = false
    private var quitObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var exportSession: AVAssetExportSession?
    private var exportTimer: Timer?
    private var exportTask: Task<Void, Never>?
    /// Changes with every export and every cancel, so an old export can't report back.
    private var exportID = 0
    private var exportURL: URL?
    private var isSeeking = false
    private var pendingSeek: Double?
    /// The preview plays the finished video (removed parts already taken out, speed already applied).
    /// Its clock is the finished video's clock; `previewKey` says which layout it was built for.
    private var previewKey = ""
    private var previewTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    private var previewCameraTrackID: CMPersistentTrackID?
    private var previewDuration = CMTime.zero
    private var previewSound = AssembledSound()
    private var previewMap: [TimeMapEntry] = []
    private var previewBuildID = 0
    private var undoStack: [EditState] = []
    /// Set by pushUndo: the next change is already recorded, so it needs no undo step of its own.
    private var changeRecorded = false
    /// When `edit` last changed, so a slider drag or a run of quick changes becomes one undo step.
    private var lastChangeAt = Date.distantPast
    private var applyingHistory = false
    private var redoStack: [EditState] = []
    private var keyMonitor: Any?
    private var pressMonitor: Any?
    /// A mouse button went down and no change has been recorded for that press yet.
    private var newPress = false
    private var lastTickTime: Double?
    /// Between pressing play and the first frame being ready.
    private var startingPlayback = false
    /// When set, the finished export is handed to the macOS share sheet.
    var shareAfterExport = false
    @Published var shareURL: URL?

    var sourceSize: CGSize { CGSize(width: rec.sourceWidth, height: rec.sourceHeight) }
    /// The finished video's shape.
    var exportAspect: Double { edit.style.aspect.ratio(source: edit.style.croppedSize(sourceSize)) }
    /// The preview's shape (the whole recording while cropping).
    var canvasAspect: Double { cropEditing ? edit.style.aspect.ratio(source: sourceSize) : exportAspect }

    static func load(dir: URL) async throws -> EditorModel {
        let edit = try ProjectStore.loadEdit(dir: dir)
        return EditorModel(dir: dir, edit: edit, media: try await ProjectMedia.load(dir: dir, edit: edit))
    }

    private init(dir: URL, edit: EditState, media: ProjectMedia) {
        let rec = media.rec
        var edit = edit
        // Not trimmed at the end (e.g. saved part-way through a recording that then stopped
        // unexpectedly): run to the recording's real end, rather than cutting off the rest.
        if abs(edit.trimEnd - edit.duration) < 0.02 { edit.trimEnd = rec.duration }
        edit.duration = rec.duration
        edit.normalize()
        edit.style.clickEffect = .none
        edit.style.clickSound = .none
        self.dir = dir
        self.rec = rec
        self.edit = edit
        asset = media.asset
        cameraAsset = media.camera
        sprites = SceneBuilder.loadSprites(dir: dir, rec: rec)
        trackSmoothing = edit.style.cursorSmoothing
        track = CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: edit.style.cursorSmoothing)
        let canvas = canvasSize(
            aspect: edit.style.aspect.ratio(source: edit.style.croppedSize(CGSize(width: rec.sourceWidth, height: rec.sourceHeight))),
            shortSide: 1080)
        box = SceneBox(RenderScene(rec: rec, edit: edit, sprites: sprites, track: track, canvas: canvas))
        player.actionAtItemEnd = .pause
        rebuildPreview(keepingTime: 0)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 60), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        installKeyboard()
        checkSound()
        // Quitting within half a second of an edit must not lose it.
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.teardown() }
        }
    }

    /// Closes the editor: stops playback and any export, and writes the edits to disk before returning.
    func teardown() {
        guard !isClosed else { return }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
        pressMonitor = nil
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        quitObserver = nil
        stopVoice()
        stopAdding()
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        cancelExport()
        if let error = saveNow(wait: true), !CommandLine.arguments.contains("--selftest") {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Your latest changes to “\(edit.name)” couldn’t be saved."
            alert.informativeText = (error as NSError).localizedFailureReason ?? error.localizedDescription
            alert.runModal()
        }
        isClosed = true
    }

    // MARK: Scene

    private func buildScene(canvas: CGSize, map: [TimeMapEntry] = []) -> RenderScene {
        if trackSmoothing != edit.style.cursorSmoothing {
            trackSmoothing = edit.style.cursorSmoothing
            track = CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: trackSmoothing)
        }
        var shown = edit
        if cropEditing {
            shown.style.setCrop(CGRect(x: 0, y: 0, width: 1, height: 1))
            shown.zooms = []
        }
        return RenderScene(rec: rec, edit: shown, sprites: sprites, track: track, canvas: canvas, timeMap: map)
    }

    private func scheduleRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshQueued = false
            self.refreshNow()
        }
    }

    private static func layoutKey(_ e: EditState) -> String {
        let slices = e.layout.map { "\($0.piece.start)-\($0.piece.end)@\($0.piece.speed)" }
        let sounds = e.sounds.map { "\($0.id)\($0.start)/\($0.offset)/\($0.length)" }
        return (slices + sounds).joined(separator: "|")
    }

    private func refreshNow() {
        if Self.layoutKey(edit) != previewKey {
            // Slices were removed, restored, trimmed or sped up: rebuild the finished video.
            rebuildPreview(keepingTime: playhead.time)
            return
        }
        box.scene = buildScene(canvas: canvasSize(aspect: canvasAspect, shortSide: 1080), map: previewMap)
        player.currentItem?.audioMix = previewSound.mix(edit)
        // Assigning a fresh composition makes the player redraw the current frame.
        player.currentItem?.videoComposition = makeVideoComposition(
            duration: previewDuration, trackID: previewTrackID, box: box, fps: 60, cameraTrackID: previewCameraTrackID)
    }

    /// Puts the kept slices together (as Export does) and plays that in the preview.
    private func rebuildPreview(keepingTime t: Double) {
        previewBuildID += 1
        let build = previewBuildID
        let key = Self.layoutKey(edit)
        let slices = edit.layout
        let sounds = Exporter.placed(edit, dir: dir)
        let wasPlaying = player.rate != 0
        Task {
            guard let assembled = try? await Exporter.assemble(asset: asset, slices: slices, camera: self.cameraAsset, sounds: sounds),
                  let duration = try? await assembled.asset.load(.duration),
                  build == self.previewBuildID else { return }
            self.previewKey = key
            self.previewTrackID = assembled.trackID
            self.previewDuration = duration
            self.previewMap = assembled.map
            self.box.scene = self.buildScene(canvas: canvasSize(aspect: self.canvasAspect, shortSide: 1080), map: assembled.map)
            let item = AVPlayerItem(asset: assembled.asset)
            self.previewCameraTrackID = assembled.cameraTrackID
            item.videoComposition = makeVideoComposition(
                duration: duration, trackID: assembled.trackID, box: self.box, fps: 60, cameraTrackID: assembled.cameraTrackID)
            self.previewSound = assembled.sound
            item.audioMix = assembled.sound.mix(self.edit)
            item.seekingWaitsForVideoCompositionRendering = true
            item.audioTimePitchAlgorithm = .timeDomain
            self.player.replaceCurrentItem(with: item)
            self.isSeeking = false
            self.seek(to: self.edit.isKept(t) ? t : self.edit.sourceTime(forOutput: self.edit.outputTime(forSource: t)))
            if wasPlaying {
                self.player.play()
                self.isPlaying = true
            }
        }
    }

    // MARK: Playback

    /// `out` is the preview player's time: a position in the finished video.
    private func tick(_ out: Double) {
        let playing = player.rate != 0
        if playing {
            // The playhead follows playback; while paused it only moves on a click.
            playhead.time = edit.sourceTime(forOutput: out)
            if out >= edit.finalDuration - 0.02 { pausePlayback() }
        }
        if isPlaying != playing { isPlaying = playing }
    }

    private func pausePlayback() {
        startingPlayback = false
        player.pause()
        isPlaying = false
        if voice != nil { stopVoice() }
    }


    func togglePlay() {
        if player.rate != 0 {
            pausePlayback()
            return
        }
        var start = playhead.time
        if edit.outputTime(forSource: start) >= edit.finalDuration - 0.05 || !edit.isKept(start) {
            start = edit.layout.first?.piece.start ?? 0
        }
        // The preview may be showing the frame under the mouse. Go back to the playhead and only
        // start playing once that frame is in place, so playback never starts from the hover frame.
        // The old code queued this jump behind any hover jump still in progress, so playback
        // began from the hover frame. Now the jump is sent straight away (it replaces any
        // unfinished one) and playback starts from it.
        pendingSeek = nil
        playhead.time = start
        player.seek(
            to: CMTime(seconds: edit.outputTime(forSource: start), preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
        player.rate = 1
        isPlaying = true
    }

    /// Moves the playhead (the committed position).
    func seek(to t: Double) {
        if voice != nil { stopVoice() }
        let clamped = min(max(t, 0), rec.duration)
        playhead.time = clamped
        show(clamped)
    }

    /// Mouse moved over the timeline (or left it, when `t` is nil): the preview
    /// follows the mouse without moving the playhead.
    func hover(_ t: Double?, row: TimelineRow = .none) {
        if playhead.hoverRow != row { playhead.hoverRow = row }
        let clamped = t.map { min(max($0, 0), rec.duration) }
        guard playhead.hover != clamped else { return }
        playhead.hover = clamped
        guard player.rate == 0, !startingPlayback else { return }
        show(clamped ?? playhead.time)
    }

    /// Shows a frame in the preview. Seeks are coalesced so fast mouse moves stay smooth.
    private func show(_ t: Double) {
        pendingSeek = t
        if !isSeeking { runSeek() }
    }

    private func runSeek() {
        guard let target = pendingSeek else { return }
        pendingSeek = nil
        isSeeking = true
        // The preview plays the finished video, so convert to its clock.
        let out = edit.outputTime(forSource: target)
        player.seek(
            to: CMTime(seconds: out, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSeeking = false
                if self.pendingSeek != nil { self.runSeek() }
            }
        }
    }

    // MARK: Presets

    func applyPreset(_ style: StyleSettings) {
        var style = style
        style.clickEffect = .none
        style.clickSound = .none
        style.setCrop(edit.style.cropRect)   // a saved look never changes this recording's crop
        guard edit.style != style else { return }
        pushUndo()
        edit.style = style
    }

    // MARK: Undo

    /// Side-panel changes (sliders, colours, switches) don't call pushUndo themselves.
    /// Record them here: one undo step per change, with changes that come quickly one
    /// after another (a slider or colour drag) joined into a single step.
    private func recordAutoUndo(from old: EditState) {
        guard !applyingHistory else { return }
        let now = Date()
        let startsPress = newPress
        newPress = false
        defer { lastChangeAt = now }
        if changeRecorded { changeRecorded = false; return }
        // While the mouse is held, everything after the first change belongs to the same drag.
        let mouseHeld = NSEvent.pressedMouseButtons & 1 != 0
        if mouseHeld && !startsPress { return }
        guard startsPress || now.timeIntervalSince(lastChangeAt) > 0.45 else { return }
        undoStack.append(old)
        if undoStack.count > 80 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    private func pushUndo() {
        changeRecorded = true
        undoStack.append(edit)
        if undoStack.count > 80 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
    }

    /// Call when a drag starts, so the whole drag is one undo step.
    func beginChange() { pushUndo() }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(edit)
        applyingHistory = true
        edit = previous
        applyingHistory = false
        afterHistoryJump()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(edit)
        applyingHistory = true
        edit = next
        applyingHistory = false
        afterHistoryJump()
    }

    private func afterHistoryJump() {
        changeRecorded = false
        newPress = false
        lastChangeAt = .distantPast
        selectedPiece = nil
        selectedZoom = nil
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        if !edit.isKept(playhead.time) { seek(to: edit.sourceTime(forOutput: edit.outputTime(forSource: playhead.time))) }
    }

    // MARK: Slices

    /// The mouse position on the timeline if it is hovering there, otherwise the playhead.
    var currentTime: Double { playhead.hover ?? playhead.time }

    func canSplit(at t: Double) -> Bool {
        guard edit.isKept(t) else { return false }
        return !edit.pieces.contains { abs($0.start - t) < 0.05 || abs($0.end - t) < 0.05 }
    }

    /// Splits the slice in two at a moment of the recording.
    func split(at t: Double) {
        guard canSplit(at: t) else { return }
        pushUndo()
        edit.splits.append(t)
        edit.splits.sort()
        selectedPiece = nil
    }

    func toggleCutMode() {
        cutMode.toggle()
        if cutMode {
            selectedPiece = nil
            selectedZoom = nil
        }
    }

    func piece(at t: Double) -> ClipPiece? {
        edit.pieces.first { t >= $0.start && t < $0.end }
    }

    func selectPiece(at t: Double) {
        selectedZoom = nil
        selectedPiece = piece(at: t).flatMap { $0.removed ? nil : $0 }
    }

    func canRemove(_ p: ClipPiece?) -> Bool {
        guard let p, !p.removed else { return false }
        // Never let the last remaining slice be removed.
        return edit.layout.count > 1
    }

    var canRemoveSelectedPiece: Bool { canRemove(selectedPiece) }

    /// Removes a slice; the slices after it move up to close the gap.
    func remove(_ p: ClipPiece) {
        guard canRemove(p) else { return }
        pushUndo()
        edit.addCut(from: p.start, to: p.end)
        selectedPiece = nil
        if !edit.isKept(playhead.time) || (playhead.time >= p.start && playhead.time < p.end) {
            seek(to: edit.sourceTime(forOutput: edit.outputTime(forSource: p.start)))
        }
    }

    func removeSelectedPiece() {
        if let p = selectedPiece { remove(p) }
    }

    /// Removes the part of the slice between its start and the current position.
    func removeUntilPreviousCut() {
        let t = currentTime
        guard let p = piece(at: t), !p.removed, t - p.start > 0.05, p.end - t > 0.05 else { return }
        pushUndo()
        edit.addCut(from: p.start, to: t)
        selectedPiece = nil
        seek(to: t)
    }

    /// Drags one edge of a slice. `base` is the edit as it was when the drag began.
    func trimSlice(base: EditState, piece p: ClipPiece, leading: Bool, deltaOutput: Double) {
        let slices = base.layout
        guard let idx = slices.firstIndex(where: { $0.piece == p }) else { return }
        var e = base
        let delta = deltaOutput * p.speed
        if leading {
            let lower = idx > 0 ? slices[idx - 1].piece.end : 0
            let t = min(max(p.start + delta, lower), p.end - 0.2)
            if t > p.start + 0.005 {
                e.addCut(from: p.start, to: t)
            } else if t < p.start - 0.005 {
                e.removeCut(from: t, to: p.start)
                e.splits.removeAll { $0 > t + 0.005 && $0 <= p.start + 0.005 }
                e.setSpeed(p.speed, from: t, to: p.end)
                if idx > 0, t <= lower + 0.005 { e.splits.append(lower) }
            }
        } else {
            let upper = idx < slices.count - 1 ? slices[idx + 1].piece.start : rec.duration
            let t = max(min(p.end + delta, upper), p.start + 0.2)
            if t < p.end - 0.005 {
                e.addCut(from: t, to: p.end)
            } else if t > p.end + 0.005 {
                e.removeCut(from: p.end, to: t)
                e.splits.removeAll { $0 >= p.end - 0.005 && $0 < t - 0.005 }
                e.setSpeed(p.speed, from: p.start, to: t)
                if idx < slices.count - 1, t >= upper - 0.005 { e.splits.append(upper) }
            }
        }
        e.splits.sort()
        edit = e
        selectedZoom = nil
        selectedPiece = piece(at: leading ? p.end - 0.05 : p.start + 0.05)
        if !edit.isKept(playhead.time) {
            seek(to: edit.sourceTime(forOutput: edit.outputTime(forSource: playhead.time)))
        }
    }

    /// Brings back everything that was removed.
    // MARK: Joining slices

    /// Whether the cut before slice `i` (in the finished video's order) can be taken away.
    /// The edges of an added video always stay.
    func canJoin(_ i: Int) -> Bool {
        let l = edit.layout
        guard i > 0, i < l.count else { return false }
        let a = l[i - 1].piece.end, b = l[i].piece.start
        return !edit.clipRanges.contains { r in
            [r.start, r.end].contains { $0 > a - 0.011 && $0 < b + 0.011 }
        }
    }

    private func joinWithoutUndo(_ i: Int) {
        let l = edit.layout
        let a = l[i - 1].piece, b = l[i].piece
        // A removed stretch between them comes back, so the two become one piece again.
        if b.start - a.end > 0.005 { edit.removeCut(from: a.end, to: b.start) }
        edit.splits.removeAll { $0 > a.end - 0.011 && $0 < b.start + 0.011 }
        // One piece plays at one speed: the earlier slice's.
        if abs(a.speed - b.speed) > 0.001 { edit.setSpeed(a.speed, from: a.start, to: b.end) }
    }

    /// Takes away the cut before slice `i`, joining it to the slice before (⌘Z brings the cut back).
    func join(_ i: Int) {
        guard canJoin(i) else { return }
        pushUndo()
        joinWithoutUndo(i)
        selectedPiece = nil
    }

    /// Joins the selected slice to the one before it (or after it).
    func joinSelected(withNext next: Bool) {
        guard let p = selectedPiece, let i = edit.layout.firstIndex(where: { $0.piece == p }) else { return }
        join(next ? i + 1 : i)
    }

    var selectedIndex: Int? { selectedPiece.flatMap { p in edit.layout.firstIndex { $0.piece == p } } }

    var canJoinAny: Bool { edit.layout.indices.contains { canJoin($0) } }

    /// Takes away every cut, in one step. The edges of added videos stay.
    func joinAll() {
        guard canJoinAny else { return }
        pushUndo()
        var i = edit.layout.count - 1
        while i > 0 {
            if canJoin(i) { joinWithoutUndo(i) }
            i = min(i - 1, edit.layout.count - 1)
        }
        selectedPiece = nil
    }

    func restoreRemovedParts() {
        guard edit.hasRemovedParts else { return }
        pushUndo()
        edit.cuts = []
        selectedPiece = nil
    }

    func setSelectedSpeed(_ value: Double) {
        guard let p = selectedPiece, !p.removed, p.speed != value else { return }
        pushUndo()
        edit.setSpeed(value, from: p.start, to: p.end)
        selectedPiece = piece(at: p.mid)
    }

    func applySelectedSpeedToAll() {
        guard let p = selectedPiece else { return }
        pushUndo()
        edit.speeds = []
        edit.setSpeed(p.speed, from: 0, to: rec.duration)
        selectedPiece = piece(at: p.mid)
    }

    /// Moves the playhead to the start of the previous or next slice.
    func jumpSlice(forward: Bool) {
        let slices = edit.layout
        let starts = slices.map(\.piece.start)
        let t = playhead.time
        if forward {
            seek(to: starts.first { $0 > t + 0.02 } ?? max((slices.last?.piece.end ?? rec.duration) - 0.02, 0))
        } else {
            seek(to: starts.last { $0 < t - 0.02 } ?? (starts.first ?? 0))
        }
    }

    /// Moves the playhead by an amount of finished-video time.
    func step(by seconds: Double) {
        let out = edit.outputTime(forSource: playhead.time) + seconds
        seek(to: edit.sourceTime(forOutput: min(max(out, 0), max(edit.finalDuration - 0.02, 0))))
    }

    func goToStart() { seek(to: edit.layout.first?.piece.start ?? 0) }
    func goToEnd() { seek(to: max((edit.layout.last?.piece.end ?? rec.duration) - 0.02, 0)) }

    // MARK: Keyboard

    /// The zoom under the mouse, or else the selected one.
    private var targetZoom: ZoomSegment? {
        if playhead.hoverRow == .zoom, let t = playhead.hover,
           let z = edit.zooms.first(where: { t >= $0.start && t <= $0.end }) {
            return z
        }
        return edit.zooms.first { $0.id == selectedZoom }
    }

    /// The slice under the mouse, or else the selected one.
    private var targetPiece: ClipPiece? {
        if playhead.hoverRow == .clip, let t = playhead.hover, let p = piece(at: t), !p.removed { return p }
        return selectedPiece
    }

    func installKeyboard() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.handleKey(event) ? nil : event }
        }
        pressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.newPress = true }
            return event
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // Typing in the name field, or a dialog is open: leave the keys alone.
        if NSApp.keyWindow?.firstResponder is NSTextView { return false }
        if NSApp.keyWindow?.attachedSheet != nil || NSApp.modalWindow != nil { return false }
        if case .running = export { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        let left = 123, right = 124, deleteKey = 51, forwardDelete = 117, escape = 53

        if mods == .command {
            switch chars {
            case "z": undo(); return true
            case "/": showShortcuts.toggle(); return true
            case "=", "+": zoomTimeline(by: 1.5); return true
            case "-": zoomTimeline(by: 1 / 1.5); return true
            case "0": timelineZoom = 1; return true
            case "d":
                if let z = targetZoom { duplicate(z); return true }
                return false
            default: break
            }
            if Int(event.keyCode) == left { goToStart(); return true }
            if Int(event.keyCode) == right { goToEnd(); return true }
            return false
        }
        if mods == [.command, .shift] {
            if chars == "z" { redo(); return true }
            return false
        }
        if mods == .shift {
            if Int(event.keyCode) == left { step(by: -1); return true }
            if Int(event.keyCode) == right { step(by: 1); return true }
            return false
        }
        guard mods.isEmpty else { return false }

        switch Int(event.keyCode) {
        case left: step(by: -1.0 / 30); return true
        case right: step(by: 1.0 / 30); return true
        case escape:
            if showShortcuts { showShortcuts = false; return true }
            cutMode = false
            selectedPiece = nil
            selectedZoom = nil
            selectedBlur = nil
            selectedCameraPart = nil
            selectedNote = nil
            selectedSound = nil
            return true
        case deleteKey, forwardDelete:
            if let s = selectedSound {
                deleteSound(s)
            } else if let n = selectedNote {
                deleteNote(n)
            } else if let c = selectedCameraPart {
                deleteCameraPart(c)
            } else if let b = selectedBlur {
                deleteBlur(b)
            } else if let z = targetZoom, playhead.hoverRow == .zoom || selectedZoom != nil {
                pushUndo()
                edit.zooms.removeAll { $0.id == z.id }
                selectedZoom = nil
            } else if let p = targetPiece {
                remove(p)
            }
            return true
        default: break
        }

        switch chars {
        case " ", "k": togglePlay(); return true
        case "l": if player.rate == 0 { togglePlay() }; return true
        case "j": step(by: -1); return true
        case "c": split(at: currentTime); return true
        case "x": removeUntilPreviousCut(); return true
        case "s":
            if let p = targetPiece {
                selectedZoom = nil
                selectedPiece = p
            }
            return true
        default: break
        }

        // Number keys set the level of the zoom under the mouse (or the selected one).
        if let z = targetZoom {
            // A = follow the pointer, M = stay in one place.
            if chars == "a" { setFollow(true, for: z.id); return true }
            if chars == "m" { setFollow(false, for: z.id); return true }
            let levels: [String: Double] = [
                "1": 1.0, "2": 1.2, "3": 1.4, "0": 1.464, "4": 1.6, "5": 1.8, "6": 2.0, "7": 2.2, "8": 2.4, "9": 2.6,
            ]
            if let level = levels[chars] {
                pushUndo()
                updateZoom(z.id) { $0.scale = level }
                return true
            }
            if chars == "-" || chars == "=" {
                pushUndo()
                updateZoom(z.id) { $0.scale = min(max($0.scale + (chars == "=" ? 0.2 : -0.2), 1), 4) }
                return true
            }
        }
        return false
    }

    // MARK: Zooms

    func updateZoom(_ id: UUID, _ change: (inout ZoomSegment) -> Void) {
        guard let i = edit.zooms.firstIndex(where: { $0.id == id }) else { return }
        var z = edit.zooms[i]
        change(&z)
        edit.zooms[i] = z
    }

    static let defaultZoomLength = 3.0

    /// Where the pointer is as a zoom begins: the default spot for a manually placed zoom.
    func defaultFixedPoint(for z: ZoomSegment) -> CGPoint {
        let p = track.position(at: min(z.start + 0.5, z.end))
        return CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
    }

    func setFixedPoint(_ point: CGPoint, for id: UUID) {
        updateZoom(id) {
            $0.follow = false
            $0.fixedX = Double(min(max(point.x, 0), 1))
            $0.fixedY = Double(min(max(point.y, 0), 1))
        }
    }

    /// A still frame of the raw recording, for the zoom position picker.
    func thumbnail(at time: Double) async -> NSImage? {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 720, height: 720)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.3, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.3, preferredTimescale: 600)
        guard let (cg, _) = try? await gen.image(at: CMTime(seconds: time, preferredTimescale: 600)) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }

    func setFollow(_ follow: Bool, for id: UUID) {
        guard let z = edit.zooms.first(where: { $0.id == id }), z.follow != follow else { return }
        pushUndo()
        updateZoom(id) { $0.follow = follow }
    }

    func setFollowForAllZooms(_ follow: Bool) {
        guard edit.zooms.contains(where: { $0.follow != follow }) else { return }
        pushUndo()
        for i in edit.zooms.indices { edit.zooms[i].follow = follow }
    }

    func duplicate(_ z: ZoomSegment) {
        pushUndo()
        let len = z.end - z.start
        let start = min(z.end, max(0, rec.duration - 0.5))
        let copy = ZoomSegment(start: start, end: min(rec.duration, start + len), scale: z.scale, follow: z.follow)
        edit.zooms.append(copy)
        selectedPiece = nil
        selectedZoom = copy.id
    }

    /// The shortest zoom that can be added.
    static let minZoomLength = 0.4

    /// The empty stretch of the zoom row around a moment (nil if a zoom is already there).
    func zoomGap(at t: Double) -> (lower: Double, upper: Double)? {
        if edit.zooms.contains(where: { t >= $0.start && t < $0.end }) { return nil }
        let lower = edit.zooms.filter { $0.end <= t + 1e-6 }.map(\.end).max() ?? 0
        let upper = edit.zooms.filter { $0.start >= t - 1e-6 }.map(\.start).min() ?? rec.duration
        return (lower, upper)
    }

    /// Where a new zoom would go for a click at `t` (or a drag from `t` to `end`). It always fits
    /// the empty stretch it is in: next to another zoom it gets shorter or moves back, so it never
    /// runs under its neighbour. Nil when there is no room (less than `minZoomLength`).
    func newZoomRange(at t: Double, to end: Double? = nil) -> (start: Double, end: Double)? {
        let t = min(max(t, 0), rec.duration)
        guard let gap = zoomGap(at: t), gap.upper - gap.lower >= Self.minZoomLength else { return nil }
        if let end {
            let a = max(min(t, end), gap.lower), b = min(max(t, end), gap.upper)
            if b - a >= Self.minZoomLength { return (a, b) }
            let s = max(gap.lower, min(a, gap.upper - Self.minZoomLength))
            return (s, s + Self.minZoomLength)
        }
        let e = min(t + Self.defaultZoomLength, gap.upper)
        let s = max(gap.lower, min(t, e - Self.defaultZoomLength))
        return e - s >= Self.minZoomLength ? (s, e) : nil
    }

    func addZoom(at t: Double, to endTime: Double? = nil) {
        guard let r = newZoomRange(at: t, to: endTime) else { return }
        pushUndo()
        let seg = ZoomSegment(start: r.start, end: r.end, scale: edit.style.zoomScale)
        edit.zooms.append(seg)
        // Nothing to follow in an added video: zoom into its middle (it can be moved).
        if edit.clip(at: (r.start + r.end) / 2) != nil {
            edit.zooms[edit.zooms.count - 1].follow = false
            edit.zooms[edit.zooms.count - 1].fixedX = 0.5
            edit.zooms[edit.zooms.count - 1].fixedY = 0.5
        }
        selectedPiece = nil
        selectedZoom = seg.id
    }

    // MARK: Camera parts

    /// The empty stretch of the camera row around a moment (nil if a part is already there).
    func cameraGap(at t: Double, ignoring id: UUID? = nil) -> (lower: Double, upper: Double)? {
        let others = edit.cameraSegments.filter { $0.id != id }
        if others.contains(where: { t >= $0.start && t < $0.end }) { return nil }
        let lower = others.filter { $0.end <= t + 1e-6 }.map(\.end).max() ?? 0
        let upper = others.filter { $0.start >= t - 1e-6 }.map(\.start).min() ?? rec.duration
        return (lower, upper)
    }

    /// Adds a camera part from `start` (to `end`, or about 3 seconds, fitting the free space),
    /// looking like the camera does now, and selects it so the Camera tab changes it.
    func addCameraPart(from start: Double, to end: Double? = nil) {
        let t = min(max(start, 0), rec.duration)
        guard let gap = cameraGap(at: t), gap.upper - gap.lower >= 0.4 else { return }
        var a = max(gap.lower, min(t, end ?? t)), b = min(gap.upper, max(end ?? (t + 3), t))
        if b - a < 0.4 { a = max(gap.lower, min(a, gap.upper - 0.4)); b = a + 0.4 }
        let look = edit.style
        // Start from the opposite corner and bigger, so the change is easy to see (then adjust).
        let part = CameraSegment(start: a, end: b, visible: true, shape: look.cameraShape,
                                 size: min(0.6, look.cameraSize * 1.5),
                                 x: look.cameraX > 0.5 ? 0.14 : 0.86, y: look.cameraY)
        pushUndo()
        edit.cameraSegments.append(part)
        selectedCameraPart = part.id
        // Show the part's own look (just past the glide at its start).
        seek(to: a + min(0.25, (b - a) / 2))
        selectedBlur = nil
        selectedZoom = nil
        selectedPiece = nil
        inspectorTab = .camera
    }

    func updateCameraPart(_ id: UUID, _ change: (inout CameraSegment) -> Void) {
        guard let i = edit.cameraSegments.firstIndex(where: { $0.id == id }) else { return }
        var p = edit.cameraSegments[i]
        change(&p)
        p.start = min(max(p.start, 0), rec.duration)
        p.end = min(max(p.end, p.start + 0.2), rec.duration)
        p.size = min(max(p.size, 0.08), 0.95)
        edit.cameraSegments[i] = p
    }

    func deleteCameraPart(_ id: UUID) {
        pushUndo()
        edit.cameraSegments.removeAll { $0.id == id }
        if selectedCameraPart == id { selectedCameraPart = nil }
    }

    /// How the camera looks at the playhead (for the preview outline).
    var cameraLookNow: CameraLook {
        CameraOverlay.look(style: edit.style, segments: edit.cameraSegments, at: playhead.time)
    }

    // MARK: Captions

    /// While captions are being made: how far along (0…1).
    @Published var captionProgress: Double?
    @Published var captionError: String?
    /// The recording has sound that captions can be made from.
    @Published var hasSpeechAudio = false
    private var captionTask: Task<Void, Never>?

    func checkSound() {
        Task {
            let has = await RecordingSound.voiceTrack(of: asset) != nil
            self.hasSpeechAudio = has
        }
    }

    func makeCaptions() {
        guard captionTask == nil else { return }
        captionError = nil
        captionProgress = 0
        let asset = self.asset
        let language = CaptionMaker.language
        captionTask = Task { [weak self] in
            do {
                let lines = try await Task.detached {
                    try await CaptionMaker.make(asset: asset, language: language) { p in
                        Task { @MainActor in if self?.captionProgress != nil { self?.captionProgress = p } }
                    }
                }.value
                guard let self, !Task.isCancelled else { return }
                if lines.isEmpty {
                    self.captionError = "No speech was found in this recording."
                } else {
                    self.pushUndo()
                    self.edit.captions = lines
                    self.edit.style.captionsVisible = true
                }
            } catch is CancellationError {
            } catch {
                self?.captionError = error.localizedDescription
            }
            self?.captionProgress = nil
            self?.captionTask = nil
        }
    }

    func stopCaptions() {
        captionTask?.cancel()
        captionTask = nil
        captionProgress = nil
    }

    func updateCaption(_ id: UUID, text: String) {
        guard let i = edit.captions.firstIndex(where: { $0.id == id }) else { return }
        edit.captions[i].text = text
    }

    func deleteCaption(_ id: UUID) {
        pushUndo()
        edit.captions.removeAll { $0.id == id }
    }

    func deleteAllCaptions() {
        pushUndo()
        edit.captions = []
    }

    // MARK: Pauses

    /// While pauses are being looked for: how far along (0…1).
    @Published var pauseProgress: Double?
    /// What the last search found, shown for a few seconds.
    @Published var pauseMessage: String?
    private var pauseTask: Task<Void, Never>?

    /// Finds stretches where nothing is said and nothing moves, and removes them (⌘Z brings them back).
    func removePauses() {
        guard pauseTask == nil else { return }
        pauseProgress = 0
        pauseMessage = nil
        let asset = self.asset
        let rec = self.rec
        pauseTask = Task { [weak self] in
            let found = (try? await Task.detached {
                try await PauseFinder.find(asset: asset, rec: rec) { p in
                    Task { @MainActor in if self?.pauseProgress != nil { self?.pauseProgress = p } }
                }
            }.value) ?? []
            guard let self else { return }
            self.pauseProgress = nil
            self.pauseTask = nil
            var e = self.edit
            var removed = 0.0, count = 0
            for (a, b) in found {
                // Only what is still in the video, and never all of it.
                let before = e.finalDuration
                var trial = e
                trial.addCut(from: a, to: b)
                if trial.finalDuration < 1 { continue }
                if before - trial.finalDuration > 0.05 {
                    e = trial
                    removed += before - trial.finalDuration
                    count += 1
                }
            }
            if count == 0 {
                self.showPauseMessage("No pauses to remove")
                return
            }
            self.pushUndo()
            self.edit = e
            self.selectedPiece = nil
            if !self.edit.isKept(self.playhead.time) {
                self.seek(to: self.edit.sourceTime(forOutput: self.edit.outputTime(forSource: self.playhead.time)))
            }
            self.showPauseMessage("Removed \(count) pause\(count == 1 ? "" : "s") (\(String(format: "%.1f", removed)) s) — ⌘Z to undo")
        }
    }

    func stopPauses() {
        pauseTask?.cancel()
        pauseTask = nil
        pauseProgress = nil
    }

    private func showPauseMessage(_ text: String) {
        pauseMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.pauseMessage == text { self?.pauseMessage = nil }
        }
    }

    // MARK: Added clips

    /// Puts an added video into the clip row. Everything after it, and every earlier undo step, moves along,
    /// so Undo simply takes the clip out again.
    func insert(_ added: ClipImporter.Added, at p: Double) async throws {
        stopCaptions()
        stopPauses()
        stopTracking()
        var parts = edit
        parts.insert(added.part, at: p)
        let media = try await ProjectMedia.load(dir: dir, edit: parts)
        try Task.checkCancellation()
        var next = edit
        next.insert(added.part, at: p)
        next.captions += added.captions.map { var c = $0; c.start += p; c.end += p; return c }
        undoStack = (undoStack + [edit]).map { var e = $0; e.insert(added.part, at: p, splitting: false); return e }
        redoStack = []
        canUndo = true
        canRedo = false
        rec = media.rec
        asset = media.asset
        cameraAsset = media.camera
        track = CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: trackSmoothing)
        previewKey = ""
        selectedPiece = nil
        applyingHistory = true
        edit = next
        applyingHistory = false
        changeRecorded = false
        seek(to: p + 0.02)
        checkSound()
        showPauseMessage("Clip added — ⌘Z to undo")
    }

    // MARK: Text, arrows and boxes

    /// Adds text, an arrow or a box from `start` (to `end`, or 3 seconds), selects it and shows its panel.
    func addNote(_ kind: NoteKind, from start: Double, to end: Double? = nil) {
        let t = min(max(start, 0), max(0, rec.duration - 0.2))
        let e = min(rec.duration, max(end ?? (t + 3), t + 0.3))
        var n = Note(start: t, end: e, kind: kind)
        // New ones look like the last one of the same kind.
        if let last = edit.notes.last(where: { $0.kind == kind }) {
            n.colorHex = last.colorHex
            n.size = last.size
            n.filled = last.filled
            if kind == .text { n.x = last.x; n.y = last.y }
        }
        // Arrows and boxes start in the middle of what the preview shows now (it may be zoomed in).
        let at = t
        func onRecording(_ x: Double, _ y: Double) -> CGPoint {
            box.scene.sourcePoint(forCanvas: CGPoint(x: x, y: y), at: at)
        }
        if kind == .box {
            let a = onRecording(0.4, 0.38), b = onRecording(0.6, 0.6)
            n.x = Double(a.x); n.y = Double(a.y)
            n.w = max(Double(b.x - a.x), 0.02); n.h = max(Double(b.y - a.y), 0.02)
        } else if kind == .arrow {
            let a = onRecording(0.36, 0.66), b = onRecording(0.5, 0.45)
            n.x = Double(a.x); n.y = Double(a.y); n.x2 = Double(b.x); n.y2 = Double(b.y)
        }
        pushUndo()
        edit.notes.append(n)
        selectedNote = n.id
        selectedBlur = nil
        selectedCameraPart = nil
        selectedZoom = nil
        selectedPiece = nil
        inspectorTab = .notes
        if !n.isActive(at: playhead.time) { seek(to: n.start + 0.3) }
    }

    func updateNote(_ id: UUID, _ change: (inout Note) -> Void) {
        guard let i = edit.notes.firstIndex(where: { $0.id == id }) else { return }
        var n = edit.notes[i]
        change(&n)
        n.start = min(max(n.start, 0), rec.duration)
        n.end = min(max(n.end, n.start + 0.1), rec.duration)
        n.w = min(max(n.w, 0.01), 1)
        n.h = min(max(n.h, 0.01), 1)
        edit.notes[i] = n
    }

    func deleteNote(_ id: UUID) {
        pushUndo()
        edit.notes.removeAll { $0.id == id }
        if selectedNote == id { selectedNote = nil }
    }

    /// Where a point of the recording (share, top-left origin) shows on the preview right now.
    func previewPoint(fromRecording p: CGPoint) -> CGPoint {
        box.scene.canvasRect(forSource: CGRect(x: p.x, y: p.y, width: 0, height: 0), at: playhead.time).origin
    }

    /// Where a box on the recording (share, top-left origin) shows on the preview right now.
    func previewRect(ofRecording r: CGRect) -> CGRect {
        box.scene.canvasRect(forSource: r, at: playhead.time)
    }

    // MARK: Crop

    /// Crop box shapes: nil = any shape.
    static let cropShapes: [(label: String, ratio: Double?)] = [
        ("Free", nil), ("16:9", 16.0 / 9.0), ("4:3", 4.0 / 3.0), ("1:1", 1), ("9:16", 9.0 / 16.0),
    ]
    /// The shape the crop box keeps while it is resized (nil = any).
    @Published var cropRatio: Double?

    /// Changes the crop (share of the recording, top-left origin), kept inside the recording.
    func setCrop(_ r: CGRect) {
        var r = r
        r.size.width = min(max(r.width, 0.05), 1)
        r.size.height = min(max(r.height, 0.05), 1)
        r.origin.x = min(max(r.minX, 0), 1 - r.width)
        r.origin.y = min(max(r.minY, 0), 1 - r.height)
        edit.style.setCrop(r)
    }

    /// Makes the crop box a fixed shape (as big as fits, around its middle), or lets it take any shape.
    func chooseCropShape(_ ratio: Double?) {
        cropRatio = ratio
        guard let ratio else { return }
        let c = edit.style.cropRect
        // In shares of the recording, width/height = pixel ratio × H / W.
        let k = ratio * sourceSize.height / max(sourceSize.width, 1)
        // The biggest box of that shape that fits in the recording.
        var w = 1.0, h = 1 / k
        if h > 1 { h = 1; w = k }
        pushUndo()
        setCrop(CGRect(x: c.midX - w / 2, y: c.midY - h / 2, width: w, height: h))
    }

    func resetCrop() {
        cropRatio = nil
        guard edit.style.isCropped else { return }
        pushUndo()
        edit.style.setCrop(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    // MARK: Blur

    /// Adds a blur box at the playhead (3 seconds long), in the middle of the picture, and selects it.
    func addBlur() { addBlur(from: playhead.time) }

    /// Adds a blur box from `start` (to `end`, or 3 seconds), selects it and shows the Blur panel.
    func addBlur(from start: Double, to end: Double? = nil) {
        let t = min(max(start, 0), max(0, rec.duration - 0.2))
        let e = min(rec.duration, max(end ?? (t + 3), t + 0.3))
        var r = BlurRegion(start: t, end: e, x: 0.35, y: 0.42, w: 0.3, h: 0.16)
        inspectorTab = .blur
        // Start where the last box was placed: private info often sits in the same spot.
        if let last = edit.blurs.last { r.x = last.x; r.y = last.y; r.w = last.w; r.h = last.h; r.kind = last.kind; r.strength = last.strength }
        pushUndo()
        edit.blurs.append(r)
        selectedBlur = r.id
        selectedZoom = nil
        selectedPiece = nil
    }

    func updateBlur(_ id: UUID, _ change: (inout BlurRegion) -> Void) {
        guard let i = edit.blurs.firstIndex(where: { $0.id == id }) else { return }
        var r = edit.blurs[i]
        change(&r)
        r.start = min(max(r.start, 0), rec.duration)
        r.end = min(max(r.end, r.start + 0.1), rec.duration)
        r.w = min(max(r.w, 0.01), 1)
        r.h = min(max(r.h, 0.01), 1)
        edit.blurs[i] = r
    }

    func deleteBlur(_ id: UUID) {
        if trackingBlur == id { stopTracking() }
        pushUndo()
        edit.blurs.removeAll { $0.id == id }
        if selectedBlur == id { selectedBlur = nil }
    }

    /// Follows what is under the box from its start to its end, so the box moves with it.
    func trackBlur(_ id: UUID) {
        guard trackingBlur == nil, let region = edit.blurs.first(where: { $0.id == id }) else { return }
        var still = region
        still.track = []
        trackingBlur = id
        trackingProgress = 0
        let asset = self.asset
        trackingTask = Task { [weak self] in
            do {
                let keys = try await Task.detached {
                    try await BlurTracker.track(asset: asset, region: still) { p in
                        Task { @MainActor in self?.trackingProgress = p }
                    }
                }.value
                guard let self, !Task.isCancelled else { return }
                self.pushUndo()
                self.updateBlur(id) { $0.track = keys }
            } catch {}
            self?.trackingBlur = nil
            self?.trackingTask = nil
        }
    }

    func stopTracking() {
        trackingTask?.cancel()
        trackingTask = nil
        trackingBlur = nil
    }

    /// The size of the picture the preview draws (the finished video's shape).
    var previewCanvas: CGSize { box.scene.canvas }

    /// Where a blur box shows on the preview right now (share of the preview, top-left origin).
    func previewRect(of r: BlurRegion) -> CGRect {
        box.scene.canvasRect(forSource: r.rect(at: playhead.time), at: playhead.time)
    }

    /// A point on the preview (share, top-left origin) as a point on the recording (share, top-left origin).
    func recordingPoint(fromPreview p: CGPoint) -> CGPoint {
        box.scene.sourcePoint(forCanvas: p, at: playhead.time)
    }

    func deleteSelectedZoom() {
        guard let id = selectedZoom else { return }
        pushUndo()
        edit.zooms.removeAll { $0.id == id }
        selectedZoom = nil
    }

    func removeAllZooms() {
        pushUndo()
        edit.zooms = []
        selectedZoom = nil
    }

    func regenerateZooms() {
        pushUndo()
        edit.zooms = AutoZoom.generate(clicks: rec.clicks, duration: rec.duration, scale: edit.style.zoomScale)
        selectedZoom = nil
    }

    // MARK: Saving

    /// Every save goes through this one queue, so saves are written one at a time,
    /// in the order they were made. An older save can never land after a newer one.
    private static let saveQueue = DispatchQueue(label: "com.adzstudio.save", qos: .utility)

    private func scheduleSave() {
        guard !isClosed else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Saves the current edits. With `wait`, returns only once they are on disk
    /// (used when the editor closes or the app quits) and returns any error.
    @discardableResult
    private func saveNow(wait: Bool = false) -> Error? {
        saveWork?.cancel()
        saveWork = nil
        saveGeneration += 1
        let generation = saveGeneration
        let latest = latestSave
        latest.value = generation
        let snapshot = edit
        let dir = dir
        // New recordings start with the look used most recently (unless a fixed look is chosen in Presets).
        PresetStore.lastStyle = snapshot.style

        let write: @Sendable () -> Error? = {
            // A newer save is already queued behind this one and will write newer edits.
            guard latest.value == generation else { return nil }
            do {
                try ProjectStore.saveEdit(snapshot, dir: dir)
                return nil
            } catch {
                return error
            }
        }
        if wait {
            let error = Self.saveQueue.sync(execute: write)
            saveError = error.map(Self.describeSaveError)
            return error
        }
        Self.saveQueue.async { [weak self] in
            let error = write()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let error {
                    self.saveError = Self.describeSaveError(error)
                } else if generation == self.saveGeneration {
                    self.saveError = nil   // the latest edits are safely saved
                }
            }
        }
        return nil
    }

    /// Tries the save again (the "Try again" button on the warning).
    func retrySave() { saveNow() }

    private static func describeSaveError(_ error: Error) -> String {
        let reason = (error as NSError).localizedFailureReason ?? error.localizedDescription
        return "Your latest changes couldn’t be saved. \(reason)"
    }

    // MARK: Export

    /// True while the export is still putting the video together (before writing starts).
    @Published var exportPreparing = false

    func startExport(to url: URL, shortSide: Int, fps: Int32) {
        if case .running = export { return }   // one export at a time
        pausePlayback()
        // Everything the export needs is copied now, so edits made while it runs can't change it.
        let canvas = canvasSize(aspect: exportAspect, shortSide: shortSide)
        let snapshot = edit
        let slices = snapshot.layout
        let style = snapshot.style
        let clickTimes = rec.clicks.filter { snapshot.isKept($0.t) }.map { snapshot.outputTime(forSource: $0.t) }
        let exportTrack = style.cursorSmoothing == trackSmoothing
            ? track
            : CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: style.cursorSmoothing)
        let rec = rec, sprites = sprites, asset = asset, camera = cameraAsset
        let sounds = Exporter.placed(snapshot, dir: dir)

        exportID += 1
        let id = exportID
        exportURL = url
        export = .running(0)
        exportPreparing = true
        exportTimer?.invalidate()
        exportTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.exportID == id, let s = self.exportSession, case .running = self.export else { return }
                self.export = .running(Double(s.progress))
            }
        }
        exportTask = Task { [weak self] in
            do {
                // Join the pieces that are kept, then render them with the styling applied.
                let assembled = try await Exporter.assemble(
                    asset: asset, slices: slices, clickTimes: clickTimes,
                    clickSound: ClickSounds.url(for: style.clickSound), clickVolume: style.clickVolume,
                    camera: camera, sounds: sounds)
                try Task.checkCancellation()
                let scene = RenderScene(
                    rec: rec, edit: snapshot, sprites: sprites, track: exportTrack, canvas: canvas, timeMap: assembled.map)
                let duration = try await assembled.asset.load(.duration)
                try Task.checkCancellation()
                let comp = makeVideoComposition(
                    duration: duration, trackID: assembled.trackID, box: SceneBox(scene), fps: fps,
                    cameraTrackID: assembled.cameraTrackID)
                try await Exporter.export(
                    asset: assembled.asset, composition: comp,
                    range: CMTimeRange(start: .zero, duration: duration), to: url,
                    audioMix: assembled.sound.mix(snapshot)
                ) { session in
                    guard let self, self.exportID == id else { return }
                    self.exportSession = session
                    self.exportPreparing = false
                }
                try Task.checkCancellation()
                guard let self, self.exportID == id else { return }
                if self.shareAfterExport {
                    self.shareAfterExport = false
                    self.export = .idle
                    self.shareURL = url
                } else {
                    self.export = .done(url)
                }
                self.finishExport()
            } catch {
                guard let self else { return }
                if self.exportID == id && !(error is CancellationError) && !Task.isCancelled {
                    self.shareAfterExport = false
                    self.export = .failed(error.localizedDescription)
                    self.finishExport()
                }
                // A cancelled or failed export leaves no half-written video behind
                // (unless a newer export is now writing to the same file).
                if self.exportURL != url || self.exportID == id {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    private func finishExport() {
        exportTimer?.invalidate()
        exportTimer = nil
        exportSession = nil
        exportTask = nil
        exportPreparing = false
    }

    /// Stops the export at whatever stage it is in, including while it is still preparing.
    func cancelExport() {
        guard case .running = export else { return }
        exportID += 1                 // anything the old export still reports is ignored
        exportTask?.cancel()          // stops the preparation, or the writing once it has begun
        exportSession?.cancelExport()
        shareAfterExport = false
        export = .idle
        finishExport()
    }
}

/// An integer that can be read and written from any thread.
final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
