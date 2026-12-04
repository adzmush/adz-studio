import AppKit
import CoreImage
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    /// The running app's state, for the quit handler.
    static weak var current: AppState?
    private var progressSaver: Task<Void, Never>?
    var isRecording: Bool { if case .recording = phase { return true }; return false }

    init() { Self.current = self }
    enum Phase {
        case home
        case recording
        case processing
        case editor(EditorModel)
    }

    enum SourceMode: String, CaseIterable, Identifiable {
        case display = "Entire screen"
        case window = "Single window"
        case area = "Area"

        /// The shortcut that starts (and stops) this kind of recording from any app.
        var shortcut: String {
            switch self {
            case .display: return "⌥⌘3"
            case .window: return "⌥⌘4"
            case .area: return "⌥⌘5"
            }
        }
        var id: String { rawValue }
    }

    @Published var phase: Phase = .home
    @Published var hasPermission = CGPreflightScreenCaptureAccess()
    @Published var content: SCShareableContent?
    // These are remembered between launches.
    @Published var mode: SourceMode = SourceMode(rawValue: UserDefaults.standard.string(forKey: "recordMode") ?? "") ?? .display {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "recordMode") }
    }
    @Published var displayID: CGDirectDisplayID? = (UserDefaults.standard.object(forKey: "recordDisplay") as? Int).map { CGDirectDisplayID($0) } {
        didSet { UserDefaults.standard.set(displayID.map { Int($0) }, forKey: "recordDisplay") }
    }
    @Published var windowID: CGWindowID?
    @Published var microphone = UserDefaults.standard.bool(forKey: "recordMicrophone") {
        didSet { UserDefaults.standard.set(microphone, forKey: "recordMicrophone") }
    }
    @Published var systemAudio = UserDefaults.standard.bool(forKey: "recordSystemAudio") {
        didSet { UserDefaults.standard.set(systemAudio, forKey: "recordSystemAudio") }
    }
    /// Record the camera (face cam) beside the screen.
    /// Note keyboard shortcuts while recording, to show them on the video.
    @Published var recordKeys = UserDefaults.standard.bool(forKey: "recordKeys") {
        didSet {
            UserDefaults.standard.set(recordKeys, forKey: "recordKeys")
            if recordKeys { askForKeyAccess() }
        }
    }
    /// Seeing keys pressed in other apps needs Accessibility access.
    @Published var keyAccess = AXIsProcessTrusted()

    func askForKeyAccess() {
        keyAccess = AXIsProcessTrusted()
        guard !keyAccess else { return }
        // Shows macOS's own request; the person switches Adz Studio on in System Settings.
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        keyAccess = AXIsProcessTrustedWithOptions(opts)
    }

    @Published var recordCamera = UserDefaults.standard.bool(forKey: "recordCamera") {
        didSet { UserDefaults.standard.set(recordCamera, forKey: "recordCamera") }
    }
    /// Which camera (nil = the Mac's default).
    @Published var cameraID: String? = UserDefaults.standard.string(forKey: "recordCameraID") {
        didSet { UserDefaults.standard.set(cameraID, forKey: "recordCameraID") }
    }
    @Published var cameras: [CameraCapture.Device] = []
    private var activeCamera: CameraCapture?
    private let cameraBubble = CameraBubble()

    func refreshCameras() {
        cameras = CameraCapture.devices
        if let id = cameraID, !cameras.contains(where: { $0.id == id }) { cameraID = nil }
    }
    @Published var projects: [ProjectSummary] = []
    @Published var errorMessage: String?
    @Published var isStarting = false
    @Published var isPaused = false
    /// Shows the "what size do you want to record?" sheet.
    @Published var showRegionPicker = false
    @Published var regionHistory: [RegionChoice] = RegionHistory.items

    private var recorder: Recorder?
    private var recordingDir: URL?
    private let hud = RecordingHUD()
    private let areaSelector = AreaSelector()

    // MARK: Sources

    var windows: [SCWindow] {
        guard let content else { return [] }
        let me = Bundle.main.bundleIdentifier
        return content.windows.filter { w in
            w.isOnScreen && w.windowLayer == 0
                && w.frame.width >= 200 && w.frame.height >= 150
                && !(w.title ?? "").isEmpty
                && w.owningApplication?.bundleIdentifier != me
        }
    }

    func displayName(_ d: SCDisplay) -> String {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == d.displayID
        }
        return screen?.localizedName ?? "Display \(d.displayID)"
    }

    var selectedTarget: CaptureTarget? {
        guard let content else { return nil }
        switch mode {
        case .display, .area:
            let d = content.displays.first { $0.displayID == displayID } ?? content.displays.first
            return d.map { .display($0) }
        case .window:
            return windows.first { $0.windowID == windowID }.map { .window($0) }
        }
    }

    func refreshContent() async {
        hasPermission = CGPreflightScreenCaptureAccess()
        guard hasPermission else { return }
        do {
            let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            content = c
            if displayID == nil || !c.displays.contains(where: { $0.displayID == displayID }) {
                displayID = c.displays.first?.displayID
            }
            if windowID == nil || !windows.contains(where: { $0.windowID == windowID }) {
                windowID = windows.first?.windowID
            }
        } catch {
            hasPermission = false
        }
    }

    func requestPermission() {
        // Actually asking for screen content is what makes macOS list the app in System Settings.
        Task { _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        if !CGRequestScreenCaptureAccess() {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func refreshProjects() {
        Task.detached {
            ProjectStore.migrateLegacyFolder()
            let list = ProjectStore.list()
            await MainActor.run { self.projects = list }
        }
    }

    // MARK: Recording

    private var hotKeysRegistered = false

    /// ⌥⌘3 records the screen and ⌥⌘4 the chosen window; pressing either again stops.
    func registerHotKeys() {
        guard !hotKeysRegistered else { return }
        hotKeysRegistered = true
        HotKeys.shared.register(id: 1, keyCode: 20) { [weak self] in
            Task { @MainActor in await self?.toggleRecording(.display) }
        }
        HotKeys.shared.register(id: 2, keyCode: 21) { [weak self] in
            Task { @MainActor in await self?.toggleRecording(.window) }
        }
        // ⌥⌘5 shows the record area.
        HotKeys.shared.register(id: 4, keyCode: 23) { [weak self] in
            Task { @MainActor in await self?.toggleRecording(.area) }
        }
        // ⌥⌘P pauses and resumes.
        HotKeys.shared.register(id: 3, keyCode: 35) { [weak self] in
            Task { @MainActor in self?.togglePause() }
        }
    }

    func toggleRecording(_ wanted: SourceMode) async {
        switch phase {
        case .recording:
            await stopRecording()
        case .processing:
            return
        case .editor:
            closeEditor()
            fallthrough
        case .home:
            guard !isStarting else { return }
            await refreshContent()
            guard hasPermission else {
                showMainWindows()
                return
            }
            mode = wanted
            guard selectedTarget != nil else {
                showMainWindows()
                errorMessage = "There is no window to record. Open the window first, or pick one in Adz Studio."
                return
            }
            if wanted == .area {
                openArea()
            } else {
                await startRecording(region: .full)
            }
        }
    }

    func togglePause() {
        guard case .recording = phase, let rec = recorder else { return }
        if rec.isPaused { rec.resume() } else { rec.pause() }
        isPaused = rec.isPaused
        hud.setPaused(isPaused)
    }

    /// The Start button. Entire screen and a window start straight away; Area first shows the
    /// area on screen so it can be checked, moved and resized.
    func startTapped() {
        if mode == .area {
            openArea()
        } else {
            Task { await startRecording(region: .full) }
        }
    }

    /// Shows the record area on screen, where it was last time (or a centred 16:9 area).
    func openArea() {
        guard case .display(let d)? = selectedTarget else { return }
        let size = CGSize(width: d.width, height: d.height)
        // Where the area was when the panel last closed (even if that was Cancel), else the last recorded one.
        let kept = Self.keptArea(for: size)
        let last = kept ?? RegionHistory.items.first { $0.kind == .area }.flatMap { $0.rect(in: size) }
        let initial = last ?? {
            let w = (size.width * 0.7).rounded(), h = (w * 9 / 16).rounded()
            return CGRect(x: ((size.width - w) / 2).rounded(), y: ((size.height - h) / 2).rounded(), width: w, height: h)
        }()
        adjustArea(initial: initial, display: d)
    }

    /// Shows the chosen area on the screen so it can be moved and resized, then records it.
    func adjustArea(startingFrom choice: RegionChoice) {
        guard case .display(let d)? = selectedTarget else { return }
        let size = CGSize(width: d.width, height: d.height)
        let initial = choice.rect(in: size)
            ?? CGRect(x: size.width * 0.2, y: size.height * 0.2, width: size.width * 0.6, height: size.height * 0.6).integral
        adjustArea(initial: initial, display: d)
    }

    private func adjustArea(initial: CGRect, display d: SCDisplay) {
        let size = CGSize(width: d.width, height: d.height)
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == d.displayID
        } ?? NSScreen.main
        guard let screen else { return }
        // The shape kept while resizing is the one picked last time in the area panel.
        let ratioNames: [String: CGFloat] = ["16:9": 16.0 / 9, "4:3": 4.0 / 3, "1:1": 1, "3:4": 3.0 / 4, "9:16": 9.0 / 16]
        let ratio = ratioNames[UserDefaults.standard.string(forKey: "areaRatio") ?? "16:9"]
        hideMainWindows()
        // Starting from a shape or exact size keeps that shape while resizing; a free area doesn't.
        areaSelector.show(on: screen, initial: initial, ratio: ratio) { [weak self] rect in
            guard let self else { return }
            if let kept = rect ?? self.areaSelector.lastSelection { Self.keepArea(kept, display: size) }
            guard let rect else {
                self.showMainWindows()
                return
            }
            let whole = rect.width >= size.width - 2 && rect.height >= size.height - 2
            let final = whole ? RegionChoice.full : RegionChoice(
                kind: .area, width: rect.width, height: rect.height, x: rect.minX, y: rect.minY)
            Task { await self.startRecording(region: final) }
        }
    }

    /// The area last shown in the area panel, kept per screen size so a different screen starts fresh.
    private static func keepArea(_ r: CGRect, display: CGSize) {
        UserDefaults.standard.set([r.minX, r.minY, r.width, r.height, display.width, display.height].map { Double($0) },
                                  forKey: "keptArea")
    }

    private static func keptArea(for display: CGSize) -> CGRect? {
        guard let v = UserDefaults.standard.array(forKey: "keptArea") as? [Double], v.count == 6,
              abs(v[4] - display.width) < 1, abs(v[5] - display.height) < 1, v[2] >= 50, v[3] >= 50 else { return nil }
        return CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
    }

    var selectedDisplaySize: CGSize {
        guard case .display(let d)? = selectedTarget else { return .zero }
        return CGSize(width: d.width, height: d.height)
    }

    func clearRegionHistory() {
        RegionHistory.clear()
        regionHistory = []
    }

    func startRecording(region choice: RegionChoice = .full) async {
        guard !isStarting, let target = selectedTarget, let content else { return }
        // Work out which part of the screen is recorded, in screen coordinates.
        var region: CGRect?
        var outline = CGRect.zero
        var outlineWindow: CGWindowID?
        switch target {
        case .display(let d):
            region = choice.rect(in: CGSize(width: d.width, height: d.height))
            outline = (region ?? CGRect(x: 0, y: 0, width: d.width, height: d.height))
                .offsetBy(dx: d.frame.minX, dy: d.frame.minY)
            RegionHistory.remember(choice)
            regionHistory = RegionHistory.items
        case .window(let w):
            outline = w.frame
            outlineWindow = w.windowID
        }
        isStarting = true
        defer { isStarting = false }
        var options = CaptureOptions(microphone: microphone, systemAudio: systemAudio)
        options.keys = recordKeys
        if options.microphone {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                options.microphone = false
                microphone = false
            }
        }
        if recordCamera {
            if await CameraCapture.requestAccess() {
                let cam = CameraCapture()
                do {
                    try cam.start(deviceID: cameraID)
                    options.camera = cam
                    activeCamera = cam
                } catch {
                    errorMessage = "The camera couldn't be started (\(error.localizedDescription)). Recording without it."
                }
            } else {
                errorMessage = "Adz Studio isn't allowed to use the camera. Allow it in System Settings › Privacy & Security › Camera, then try again. Recording without the camera."
            }
        }
        var createdDir: URL?
        do {
            let dir = try ProjectStore.newProjectDir()
            createdDir = dir
            let rec = Recorder()
            rec.onStreamError = { [weak self] error in
                Task { @MainActor in await self?.stopRecording(streamError: error) }
            }
            hideMainWindows()
            isPaused = false
            hud.model.stopShortcut = mode.shortcut
            // A live round preview of the camera, so you can check yourself (it isn't recorded).
            if let cam = activeCamera { cameraBubble.show(session: cam.session) }
            hud.show(
                outline: outline, window: outlineWindow,
                onStop: { [weak self] in Task { @MainActor in await self?.stopRecording() } },
                onPause: { [weak self] in self?.togglePause() })
            for n in stride(from: 3, through: 1, by: -1) {
                hud.model.countdown = n
                try await Task.sleep(nanoseconds: 800_000_000)
            }
            hud.model.countdown = nil
            try await rec.start(target: target, options: options, content: content, dir: dir, region: region)
            await rec.refreshExclusions()
            recorder = rec
            recordingDir = dir
            phase = .recording
            // Keep the project saved as recording goes on, so an unexpected stop loses almost nothing.
            progressSaver?.cancel()
            progressSaver = Task { @MainActor [weak rec] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard let rec, !Task.isCancelled else { return }
                    rec.saveProgress()
                }
            }
            hud.model.begin()
        } catch {
            hud.hide()
            stopCamera()
            showMainWindows()
            phase = .home
            if let createdDir { try? FileManager.default.removeItem(at: createdDir) }
            errorMessage = error.localizedDescription
        }
    }

    private func stopCamera() {
        cameraBubble.hide()
        activeCamera?.stop()
        activeCamera = nil
    }

    func stopRecording(streamError: Error? = nil) async {
        guard case .recording = phase, let rec = recorder else { return }
        progressSaver?.cancel()
        progressSaver = nil
        recorder = nil
        phase = .processing
        hud.hide()
        cameraBubble.hide()
        isPaused = false
        showMainWindows()
        do {
            _ = try await rec.stop()
            stopCamera()
            refreshProjects()
            if let dir = recordingDir { await open(dir) } else { phase = .home }
        } catch {
            stopCamera()
            phase = .home
            errorMessage = (streamError ?? error).localizedDescription
        }
    }

    func open(_ dir: URL) async {
        do {
            let model = try await EditorModel.load(dir: dir)
            phase = .editor(model)
        } catch {
            phase = .home
            errorMessage = "Could not open this recording: \(error.localizedDescription)"
        }
    }

    private var handledLaunchArgument = false

    /// `--open <folder>` opens a recording straight away (used for testing).
    func openLaunchProjectIfNeeded() async {
        guard !handledLaunchArgument else { return }
        handledLaunchArgument = true
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--open"), args.count > i + 1 {
            await open(URL(fileURLWithPath: args[i + 1]))
        }
        registerHotKeys()
        if let i = args.firstIndex(of: "--area-demo"), args.count > i + 1, let screen = NSScreen.main {
            // Testing aid: shows only the area picker; writes what was chosen, then quits.
            let path = args[i + 1]
            hideMainWindows()
            areaSelector.show(on: screen, initial: CGRect(x: 300, y: 200, width: 800, height: 450), ratio: 16.0 / 9) { rect in
                try? (rect.map { "chosen \($0)" } ?? "cancelled").write(toFile: path, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
        if args.contains("--hud-demo") {
            // Testing aid: shows the recording bar (without recording) so it can be dragged, then quits.
            hud.show(outline: .zero, window: nil, onStop: { NSApp.terminate(nil) }, onPause: {})
            hud.model.begin()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                NSApp.terminate(nil)
            }
        }
        if let i = args.firstIndex(of: "--hide-test"), args.count > i + 1 {
            let path = args[i + 1]
            Task { @MainActor in await self.runHideTest(path: path) }
        }
        if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 {
            let path = args[i + 1]
            Task { @MainActor in await self.runSnapshotTest(path: path) }
        }
    }

    /// Testing aid: goes through the same window hiding a recording does and
    /// records whether the app survives it.
    private func runHideTest(path: String) async {
        func note(_ text: String) {
            let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            try? (existing + text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        note("before hide")
        hideMainWindows()
        UserDefaults.standard.set(NSStringFromPoint(CGPoint(x: 300, y: 500)), forKey: "hudOrigin")
        hud.show(outline: CGRect(x: 200, y: 200, width: 600, height: 400), window: nil, onStop: {}, onPause: {})
        if let bar = NSApp.windows.first(where: { $0.contentView is DraggableHostingView<HUDView> }) {
            note("bar placed at saved spot: \(bar.frame.origin) (expected 300, 500)")
            bar.setFrameOrigin(CGPoint(x: 420, y: 260))
            try? await Task.sleep(nanoseconds: 200_000_000)
            note("after moving it, saved spot is \(UserDefaults.standard.string(forKey: "hudOrigin") ?? "none") (expected {420, 260})")
        }
        hud.model.countdown = 3
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        note("alive after hide")
        hud.model.countdown = nil
        hud.model.begin()
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        hud.setPaused(true)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let whilePaused = hud.model.elapsed
        hud.setPaused(false)
        try? await Task.sleep(nanoseconds: 800_000_000)
        note(String(format: "timer: %.1fs while paused, %.1fs after resuming (about 1.2 then 2.0)", whilePaused, hud.model.elapsed))
        let screen = CGSize(width: 1512, height: 982)
        for c in [RegionChoice.full] + RegionChoice.ratios + [RegionChoice(kind: .size, width: 1280, height: 720)] {
            note("size \(c.label): \(c.rect(in: screen).map { "\($0)" } ?? "whole screen")")
        }
        hud.hide()
        showMainWindows()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        // Area selection overlay: show it, resize it the way a drag would, and save a picture of it.
        if let screen = NSScreen.main {
            var result: CGRect?
            areaSelector.show(on: screen, initial: CGRect(x: 200, y: 150, width: 800, height: 450), ratio: 16.0 / 9) { result = $0 }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if let v = areaSelector.view {
                v.selection = CGRect(x: 300, y: 200, width: 640, height: 360)
                try? await Task.sleep(nanoseconds: 300_000_000)
                if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".area.png"))
                }
                v.onDone?(v.selection)
            }
            note("area chosen: \(result.map { "\($0)" } ?? "none")")
        }
        let w = NSApp.windows.first { !($0 is NSPanel) }
        note("window visible after show: \(w?.isVisible ?? false), alpha \(w?.alphaValue ?? -1)")
        NSApp.terminate(nil)
    }

    /// Testing aid: saving order, save failures, export cancel at each stage, and saving on quit.
    private func runRobustnessTest(_ m: EditorModel, path: String) async {
        var lines: [String] = []
        func savedName() -> String { (try? ProjectStore.loadEdit(dir: m.dir).name) ?? "?" }
        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

        // 1. Many saves in a row: the file must end up with the last one.
        for i in 1...60 {
            m.edit.name = "order-\(i)"
            m.retrySave()
        }
        await sleep(1.0)
        lines.append("1 order: saved name \(savedName()) (expected order-60), warning: \(m.saveError ?? "none")")

        // 2. A failed save shows a warning, and Try again clears it once saving works.
        let editFile = m.dir.appendingPathComponent("edit.json")
        chmod(m.dir.path, 0o555)
        m.edit.name = "while-locked"
        m.retrySave()
        await sleep(0.6)
        lines.append("2 locked: warning shown: \(m.saveError != nil) — \(m.saveError ?? "")")
        chmod(m.dir.path, 0o755)
        m.retrySave()
        await sleep(0.6)
        lines.append("2 unlocked + try again: warning: \(m.saveError ?? "none"), saved name \(savedName()) (expected while-locked)")
        _ = editFile

        // 3. Cancel straight away, while the export is still preparing.
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("adz-robust.mp4")
        try? FileManager.default.removeItem(at: out)
        m.startExport(to: out, shortSide: 1080, fps: 30)
        let preparing = m.exportPreparing
        m.cancelExport()
        await sleep(4)
        lines.append("3 cancel while preparing (was preparing: \(preparing)): state \(m.export), file exists: \(FileManager.default.fileExists(atPath: out.path)) (expected idle, false)")

        // 4. Cancel after writing has started.
        m.startExport(to: out, shortSide: 2160, fps: 60)
        for _ in 0..<100 where m.exportPreparing { await sleep(0.05) }
        await sleep(0.3)
        m.cancelExport()
        await sleep(3)
        lines.append("4 cancel while writing: state \(m.export), file exists: \(FileManager.default.fileExists(atPath: out.path)) (expected idle, false)")

        // 5. A normal export still finishes.
        m.startExport(to: out, shortSide: 1080, fps: 30)
        for _ in 0..<600 {
            if case .running = m.export { await sleep(0.1) } else { break }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        lines.append("5 full export: state \(m.export), file size \(size) bytes")
        try? FileManager.default.removeItem(at: out)

        // 6. Quit right after an edit (before the half-second save delay): the edit must still be saved.
        m.edit.name = "saved-on-quit"
        try? lines.joined(separator: "\n").write(toFile: path + ".log", atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// Testing aid: draws this app's own window into a PNG, saves the frame the
    /// editor preview is showing, then quits.
    private func runSnapshotTest(path: String) async {
        // The preview video is put together in the background; wait for it.
        for _ in 0..<40 {
            if case .editor(let m) = phase, m.player.currentItem == nil {
                try? await Task.sleep(nanoseconds: 100_000_000)
            } else { break }
        }
        var output: AVPlayerItemVideoOutput?
        var editor: EditorModel?
        if case .editor(let m) = phase, let item = m.player.currentItem {
            let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ])
            item.add(o)
            output = o
            editor = m
            m.seek(to: 1.35)
        }
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        if let m = editor, CommandLine.arguments.contains("--robust") {
            await runRobustnessTest(m, path: path)
            return
        }
        if let m = editor, CommandLine.arguments.contains("--tweak") {
            // Change settings while paused: the preview must redraw with them.
            m.edit.style.background = "sunset"
            m.edit.style.padding = 0.14
            m.edit.style.cursorSize = 3
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        var lines: [String] = []
        if let m = editor, CommandLine.arguments.contains("--zoomui"), let z = m.edit.zooms.first {
            // Select the zoom, switch it to a manually placed position, and show the zoom editor.
            m.selectedZoom = z.id
            m.beginChange()
            m.setFixedPoint(CGPoint(x: 0.3, y: 0.7), for: z.id)
            m.edit.style.clickEffect = .ripple
            m.seek(to: 1.45)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            lines.append("zoom is manual: \(!(m.edit.zooms.first?.follow ?? true)), point \(m.edit.zooms.first?.fixedX ?? -1), \(m.edit.zooms.first?.fixedY ?? -1)")
        }
        if let m = editor, let i = CommandLine.arguments.firstIndex(of: "--tab"), CommandLine.arguments.count > i + 1,
           let t = InspectorView.Tab(rawValue: CommandLine.arguments[i + 1]) {
            m.inspectorTab = t
            if t == .general, let wall = BackgroundLibrary.wallpapers.first {
                m.edit.style.background = "image"
                m.edit.style.backgroundImage = wall.path
            }
            if t == .cursor {
                m.edit.style.tiltWhileMoving = true
                if let v = ProcessInfo.processInfo.environment["ADZ_CURSOR"], let st = CursorStyle(rawValue: v) {
                    m.edit.style.cursorStyle = st
                    m.edit.style.cursorVariant = .dark
                }
            }
            m.seek(to: 1.0)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if let m = editor, CommandLine.arguments.contains("--playstart") {
            // Timeline zoomed in, playhead at 0.5s, mouse resting over 3.0s, then play.
            m.seek(to: 1.5)
            try? await Task.sleep(nanoseconds: 300_000_000)
            m.timelineZoom = 3
            try? await Task.sleep(nanoseconds: 600_000_000)
            lines.append("after zooming in with the playhead at 1.5s: timeline scrolled to \(m.timelineScrollX)")
            // As in the video: playhead visible on screen, mouse resting a little to its left.
            m.seek(to: 1.2)
            try? await Task.sleep(nanoseconds: 400_000_000)
            m.hover(1.0, row: .clip)
            try? await Task.sleep(nanoseconds: 500_000_000)
            let scrollBefore = m.timelineScrollX
            m.togglePlay()
            try? await Task.sleep(nanoseconds: 400_000_000)
            lines.append("timeline scroll before play \(scrollBefore), 0.4s after play \(m.timelineScrollX) (should not change)")
            lines.append("0.4s after play: playhead at \(m.playhead.time) (should be about 1.6, not 1.4), video at \(m.edit.sourceTime(forOutput: m.player.currentTime().seconds))")
            m.togglePlay()
        }
        if let m = editor, CommandLine.arguments.contains("--pinch") {
            // Zoom to 2×, then "pinch" to 4× around a point 300 points from the left of the view.
            m.seek(to: 2.0)
            m.timelineZoom = 2
            try? await Task.sleep(nanoseconds: 700_000_000)
            let visible = m.timelineVisibleWidth
            let scrollBefore = m.timelineScrollX
            let contentX = scrollBefore + 300
            m.timelineZoomAnchor = (fraction: contentX / (visible * 2), onScreen: 300)
            for z in stride(from: 2.25, through: 4.0, by: 0.25) {
                m.timelineZoom = z
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            m.timelineZoomAnchor = nil
            try? await Task.sleep(nanoseconds: 400_000_000)
            let newContentX = contentX / (visible * 2) * (visible * 4)
            lines.append("pinch: the point under the fingers was 300 from the left; after zooming 2×→4× it is \(newContentX - m.timelineScrollX) from the left")
        }
        if let m = editor, CommandLine.arguments.contains("--tlzoom") {
            m.split(at: 1.5)
            m.seek(to: 2.0)
            m.timelineZoom = 3
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            lines.append("timeline zoom: \(m.timelineZoom)")
        }
        if let m = editor, CommandLine.arguments.contains("--cuts") {
            // Scissors on, click at 1.5s; again at 2.5s; remove the middle slice; double the last one's speed.
            m.toggleCutMode(); m.split(at: 1.5)
            m.toggleCutMode(); m.split(at: 2.5)
            m.selectPiece(at: 2.0)
            m.removeSelectedPiece()
            // Drag the right edge of the first slice 0.5s to the left, then undo that.
            if let first = m.piece(at: 0.5) {
                m.beginChange()
                m.trimSlice(base: m.edit, piece: first, leading: false, deltaOutput: -0.5)
                lines.append("after trimming 0.5s: final length \(m.edit.finalDuration) (expected 2.0)")
                m.undo()
                lines.append("after undo of trim: final length \(m.edit.finalDuration) (expected 2.5), redo available \(m.canRedo)")
            }
            m.selectPiece(at: 3.0)
            m.setSelectedSpeed(2)
            lines.append("slices: " + m.edit.layout.map { "\($0.piece.start)-\($0.piece.end)@\($0.piece.speed)x→\($0.outStart)-\($0.outEnd)" }.joined(separator: " "))
            lines.append("final length: \(m.edit.finalDuration) (expected 2.25)")
            // Playback from 1.0s: 0.5s to reach the cut, jump to 2.5, then double speed.
            m.seek(to: 1.0)
            try? await Task.sleep(nanoseconds: 500_000_000)
            m.togglePlay()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            lines.append("after 1.0s of playback from 1.0: recording time \(m.playhead.time), finished-video time \(m.player.currentTime().seconds) (about 3.5 and 1.75)")
            m.togglePlay()
            // Hovering shows another frame without moving the playhead.
            m.seek(to: 0.5)
            try? await Task.sleep(nanoseconds: 400_000_000)
            m.hover(3.0)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            lines.append("hover 3.0: preview at \(m.edit.sourceTime(forOutput: m.player.currentTime().seconds)), playhead at \(m.playhead.time)")
            m.selectPiece(at: 3.0)
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if let o = output, let m = editor, let item = m.player.currentItem {
            lines.append("player item status: \(item.status.rawValue) error: \(String(describing: item.error))")
            let t = item.currentTime()
            if let pb = o.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                let rep = NSBitmapImageRep(ciImage: CIImage(cvPixelBuffer: pb))
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: path + ".preview.png"))
                lines.append("preview frame: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) at \(t.seconds)")
            } else {
                lines.append("preview frame: NONE at \(t.seconds)")
            }
        }
        if let view = NSApp.windows.first(where: { !($0 is NSPanel) })?.contentView,
           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        if let m = editor, CommandLine.arguments.contains("--cuts") {
            m.hover(nil)
            try? await Task.sleep(nanoseconds: 600_000_000)
            lines.append("hover ended: preview back at \(m.edit.sourceTime(forOutput: m.player.currentTime().seconds))")
            m.undo()
            lines.append("after undo: " + m.edit.pieces.map { "\($0.start)-\($0.end)@\($0.speed)x\($0.removed ? " removed" : "")" }.joined(separator: " "))
        }
        try? lines.joined(separator: "\n").write(toFile: path + ".log", atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    func closeEditor() {
        if case .editor(let m) = phase { m.teardown() }
        phase = .home
        refreshProjects()
        Task { await refreshContent() }
    }

    /// Moves the recording that is open in the editor to the Trash and returns to the list.
    func trashOpenRecording() {
        guard case .editor(let m) = phase else { return }
        let alert = NSAlert()
        alert.messageText = "Move “\(m.edit.name)” to the Trash?"
        alert.informativeText = "You can get it back from the Trash until it is emptied."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let dir = m.dir
        closeEditor()
        try? FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        refreshProjects()
    }

    func trash(_ project: ProjectSummary) {
        try? FileManager.default.trashItem(at: project.dir, resultingItemURL: nil)
        refreshProjects()
    }

    /// Moves several recordings to the Trash after asking once. Returns false if cancelled.
    @discardableResult
    func trash(_ projects: [ProjectSummary]) -> Bool {
        guard !projects.isEmpty else { return false }
        let alert = NSAlert()
        alert.messageText = projects.count == 1
            ? "Move “\(projects[0].name)” to the Trash?"
            : "Move \(projects.count) recordings to the Trash?"
        alert.informativeText = "You can get them back from the Trash until it is emptied."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        for p in projects { try? FileManager.default.trashItem(at: p.dir, resultingItemURL: nil) }
        refreshProjects()
        return true
    }

    /// Makes the main window invisible and click-through while recording.
    /// It must not be ordered out: with a single-window app, macOS treats
    /// that as the last window closing and quits the app.
    private func hideMainWindows() {
        for w in NSApp.windows where !(w is NSPanel) {
            w.alphaValue = 0
            w.ignoresMouseEvents = true
        }
        NSApp.deactivate()
    }

    private func showMainWindows() {
        for w in NSApp.windows where !(w is NSPanel) {
            w.alphaValue = 1
            w.ignoresMouseEvents = false
            w.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Recording controls and indicators

final class HUDModel: ObservableObject {
    @Published var countdown: Int?
    @Published var elapsed: Double = 0
    @Published var paused = false
    var onStop: () -> Void = {}
    var onPause: () -> Void = {}
    /// Shown on the Stop button: pressing the start shortcut again stops.
    var stopShortcut = "⌥⌘3"
    /// The bar's own window, so dragging the bar can move it.
    weak var window: NSWindow?
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?

    /// Moves the bar with the pointer. Uses the pointer's position on screen, so it keeps up
    /// however fast the bar is dragged.
    func dragChanged() {
        guard let window else { return }
        let mouse = NSEvent.mouseLocation
        if dragStartMouse == nil {
            dragStartMouse = mouse
            dragStartOrigin = window.frame.origin
        }
        guard let m0 = dragStartMouse, let o0 = dragStartOrigin else { return }
        var origin = NSPoint(x: o0.x + mouse.x - m0.x, y: o0.y + mouse.y - m0.y)
        // Keep it on a screen.
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? window.screen {
            let f = screen.visibleFrame
            origin.x = min(max(origin.x, f.minX), f.maxX - window.frame.width)
            origin.y = min(max(origin.y, f.minY), f.maxY - window.frame.height)
        }
        window.setFrameOrigin(origin)
    }

    func dragEnded() {
        dragStartMouse = nil
        dragStartOrigin = nil
        if let window { UserDefaults.standard.set(NSStringFromPoint(window.frame.origin), forKey: "hudOrigin") }
    }
    var onTick: () -> Void = {}
    private var timer: Timer?
    private var runningSince = Date()
    private var banked = 0.0

    func begin() {
        runningSince = Date()
        banked = 0
        elapsed = 0
        paused = false
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.paused { self.elapsed = self.banked + Date().timeIntervalSince(self.runningSince) }
            self.onTick()
        }
    }

    func setPaused(_ value: Bool) {
        guard value != paused else { return }
        if value {
            banked += Date().timeIntervalSince(runningSince)
            elapsed = banked
        } else {
            runningSince = Date()
        }
        paused = value
    }

    func end() {
        timer?.invalidate()
        timer = nil
    }
}

/// Lets the bar be dragged by its background; its buttons still work as normal.
/// A plain AppKit area that hands a mouse drag to macOS to move its window — the
/// standard way to drag a borderless window by its content.
final class WindowDragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragNSView { WindowDragNSView() }
    func updateNSView(_ nsView: WindowDragNSView, context: Context) {}
}

final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { true }
    // The bar never becomes the active window, so take the first click straight away.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The recording bar's window. It moves itself when dragged: every mouse event passes through
/// here first, so a press that turns into a drag moves the bar (and doesn't press a button),
/// while a plain click still reaches the Pause and Stop buttons.
final class HUDPanel: KeyPanel {
    private var pressAt: NSPoint?
    private var originAtPress: NSPoint?
    private var dragging = false

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pressAt = NSEvent.mouseLocation
            originAtPress = frame.origin
            dragging = false
        case .leftMouseDragged:
            if let p0 = pressAt, let o0 = originAtPress {
                let m = NSEvent.mouseLocation
                if !dragging, hypot(m.x - p0.x, m.y - p0.y) > 3 { dragging = true }
                if dragging {
                    var origin = NSPoint(x: o0.x + m.x - p0.x, y: o0.y + m.y - p0.y)
                    if let f = (NSScreen.screens.first { $0.frame.contains(m) } ?? screen)?.visibleFrame {
                        origin.x = min(max(origin.x, f.minX), f.maxX - frame.width)
                        origin.y = min(max(origin.y, f.minY), f.maxY - frame.height)
                    }
                    setFrameOrigin(origin)
                    return
                }
            }
        case .leftMouseUp:
            let wasDragging = dragging
            pressAt = nil
            originAtPress = nil
            dragging = false
            if wasDragging {
                UserDefaults.standard.set(NSStringFromPoint(frame.origin), forKey: "hudOrigin")
                // Tell SwiftUI the press ended away from any button, so nothing is clicked.
                if let cancel = NSEvent.mouseEvent(
                    with: .leftMouseUp, location: NSPoint(x: -1000, y: -1000), modifierFlags: event.modifierFlags,
                    timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                    eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: 0) {
                    super.sendEvent(cancel)
                }
                return
            }
        default:
            break
        }
        super.sendEvent(event)
    }
}

/// Draws the coloured outline around the area being recorded.
final class OutlineView: NSView {
    var color = NSColor(red: 1, green: 0.25, blue: 0.3, alpha: 1) { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 2, dy: 2))
        path.lineWidth = 4
        color.setStroke()
        path.stroke()
    }
}

@MainActor
final class RecordingHUD {
    let model = HUDModel()
    private var panel: NSPanel?
    private var outlineWindow: NSWindow?
    private var outlineView: OutlineView?
    private var statusItem: NSStatusItem?
    private var trackedWindow: CGWindowID?
    private var ticks = 0
    private var moveObserver: NSObjectProtocol?

    func show(outline: CGRect, window: CGWindowID?, onStop: @escaping () -> Void, onPause: @escaping () -> Void) {
        hide()
        model.onStop = onStop
        model.onPause = onPause
        model.countdown = nil
        model.elapsed = 0
        model.paused = false
        trackedWindow = window

        // Control bar at the bottom of the screen.
        let size = CGSize(width: 486, height: 56)
        let p = HUDPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = .none  // never part of a recording or screenshot
        p.contentView = DraggableHostingView(rootView: HUDView(model: model))
        model.window = p
        // Put it back where it was last dragged to, if that spot is still on a screen.
        let saved = UserDefaults.standard.string(forKey: "hudOrigin").map(NSPointFromString)
        if let saved, NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -20, dy: -20).contains(CGRect(origin: saved, size: size)) }) {
            p.setFrameOrigin(saved)
        } else if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(CGPoint(x: f.midX - size.width / 2, y: f.minY + 36))
        }
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: p, queue: .main
        ) { note in
            guard let w = note.object as? NSWindow else { return }
            UserDefaults.standard.set(NSStringFromPoint(w.frame.origin), forKey: "hudOrigin")
        }
        p.orderFrontRegardless()
        panel = p

        // Red outline around what is being recorded. It belongs to this app, so it is not in the video.
        let w = NSPanel(
            contentRect: Self.cocoaRect(outline).insetBy(dx: -4, dy: -4),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.level = .statusBar
        w.backgroundColor = .clear
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.sharingType = .none  // never part of a recording or screenshot
        let view = OutlineView()
        w.contentView = view
        w.orderFrontRegardless()
        outlineWindow = w
        outlineView = view

        // Red timer in the menu bar; click it to stop.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        statusItem = item
        refreshStatus()

        model.onTick = { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func setPaused(_ paused: Bool) {
        model.setPaused(paused)
        outlineView?.color = paused
            ? NSColor(red: 1, green: 0.7, blue: 0.1, alpha: 1)
            : NSColor(red: 1, green: 0.25, blue: 0.3, alpha: 1)
        refreshStatus()
    }

    private func tick() {
        ticks += 1
        refreshStatus()
        // Keep the outline on a window that is being moved.
        if let id = trackedWindow,
           let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
           let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary,
           let r = CGRect(dictionaryRepresentation: bounds as CFDictionary), r.width > 0 {
            outlineWindow?.setFrame(Self.cocoaRect(r).insetBy(dx: -4, dy: -4), display: true)
        }
    }

    private func refreshStatus() {
        guard let button = statusItem?.button else { return }
        let text: String
        if let n = model.countdown {
            text = "● \(n)"
        } else {
            text = (model.paused ? "❚❚ " : "● ") + formatTime(model.elapsed, tenths: false)
        }
        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .foregroundColor: model.paused ? NSColor.systemOrange : NSColor.systemRed,
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
        ])
        button.toolTip = "Adz Studio is recording — click to stop"
    }

    @objc private func statusClicked() {
        guard model.countdown == nil else { return }
        model.onStop()
    }

    /// Screen coordinates measured from the top-left become AppKit's bottom-left ones.
    private static func cocoaRect(_ r: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    func hide() {
        model.end()
        model.onTick = {}
        panel?.orderOut(nil)
        panel = nil
        outlineWindow?.orderOut(nil)
        outlineWindow = nil
        outlineView = nil
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
        moveObserver = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        trackedWindow = nil
    }
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        HStack(spacing: 10) {
            // Drag handle: the whole bar can be dragged, this just shows it.
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.45))
                .frame(width: 20, height: 40)
                .contentShape(Rectangle())
                .help("Drag to move")
            if let n = model.countdown {
                Text("Recording starts in \(n)…")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                Circle()
                    .fill(model.paused ? Color(hex: 0xFFB020) : Color(hex: 0xFF4D6D))
                    .frame(width: 10, height: 10)
                Text(model.paused ? "Paused" : formatTime(model.elapsed, tenths: false))
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                Button(action: model.onPause) {
                    HStack(spacing: 6) {
                        Image(systemName: model.paused ? "play.fill" : "pause.fill")
                        Text(model.paused ? "Resume" : "Pause")
                        KeyCap(text: "⌥⌘P")
                    }
                    .fixedSize()
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .help("Pause or resume (⌥⌘P)")
                Button(action: model.onStop) {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill")
                        Text("Stop")
                        KeyCap(text: model.stopShortcut)
                    }
                    .fixedSize()
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color(hex: 0xFF4D6D)))
                }
                .buttonStyle(.plain)
                .help("Stop recording (\(model.stopShortcut))")
            }
        }
        .padding(.horizontal, 16)
        .frame(width: 486, height: 56)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(hex: 0x17181C)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.12)))

    }
}

/// A keyboard shortcut drawn as a small key, e.g. ⌥⌘5.
struct KeyCap: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold).monospaced())
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.22)))
            .fixedSize()
    }
}
