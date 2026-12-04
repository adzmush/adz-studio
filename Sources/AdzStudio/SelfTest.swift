import AppKit
import AVFoundation
import CoreImage

/// Headless check of the render and export pipeline using a synthetic recording.
/// Run with: AdzStudio --selftest <output folder>
enum SelfTest {
    static func run(outDir: URL) {
        Task { @MainActor in
            do {
                try await perform(outDir: outDir)
                print("SELFTEST OK")
                exit(0)
            } catch {
                print("SELFTEST FAILED: \(error)")
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    @MainActor
    private static func perform(outDir: URL) async throws {
        let fm = FileManager.default
        let dir = outDir.appendingPathComponent("Synthetic.adzstudio", isDirectory: true)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir.appendingPathComponent("cursors"), withIntermediateDirectories: true)

        let width = 1600, height = 1000, fps = 30, seconds = 4
        try await writeSyntheticMovie(
            to: ProjectStore.movieURL(dir), width: width, height: height, fps: fps, seconds: seconds)

        _ = NSApplication.shared
        guard let cursor = CursorTracker.render(cursor: NSCursor.currentSystem ?? .arrow, id: 0)
                ?? CursorTracker.render(cursor: .arrow, id: 0) else {
            throw NSError(domain: "SelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "no cursor image"])
        }
        try cursor.png.write(to: dir.appendingPathComponent("cursors/0.png"))

        // Pointer glides to a button, clicks, then moves to a second target and clicks again.
        var samples: [CursorSample] = []
        func lerp(_ a: Double, _ b: Double, _ f: Double) -> Double { a + (b - a) * f }
        let keys: [(t: Double, x: Double, y: Double)] = [
            (0, 0.15, 0.25), (1.0, 0.72, 0.42), (1.6, 0.72, 0.42), (2.4, 0.30, 0.78), (4.0, 0.30, 0.78),
        ]
        var t = 0.0
        while t <= Double(seconds) {
            var k = 0
            while k + 2 < keys.count && keys[k + 1].t <= t { k += 1 }
            let a = keys[k], b = keys[k + 1]
            let f = min(max((t - a.t) / (b.t - a.t), 0), 1)
            samples.append(CursorSample(t: t, x: lerp(a.x, b.x, f), y: lerp(a.y, b.y, f), c: 0))
            t += 1.0 / 120
        }
        let clicks = [ClickEvent(t: 1.3, x: 0.72, y: 0.42), ClickEvent(t: 2.9, x: 0.30, y: 0.78)]
        let now = Date()
        let rec = RecordingInfo(
            createdAt: now, sourceWidth: width, sourceHeight: height, pixelScale: 2,
            duration: Double(seconds), samples: samples, clicks: clicks,
            cursors: [CursorImageInfo(
                id: 0, file: "0.png", hotX: cursor.hotX, hotY: cursor.hotY,
                width: cursor.width, height: cursor.height)])
        var edit = EditState(name: "Synthetic", createdAt: now, duration: Double(seconds), trimEnd: Double(seconds))
        edit.zooms = AutoZoom.generate(clicks: clicks, duration: rec.duration, scale: 2)
        try ProjectStore.saveRecording(rec, dir: dir)
        try ProjectStore.saveEdit(edit, dir: dir)
        print("zoom segments:", edit.zooms.map { "\($0.start)–\($0.end)" })

        let asset = AVURLAsset(url: ProjectStore.movieURL(dir))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "SelfTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "no video track"])
        }
        let duration = try await asset.load(.duration)
        let sprites = SceneBuilder.loadSprites(dir: dir, rec: rec)
        let cursorTrack = CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: edit.style.cursorSmoothing)
        let canvas = canvasSize(aspect: edit.style.aspect.ratio(source: edit.style.croppedSize(CGSize(width: width, height: height))), shortSide: 1080)
        let scene = RenderScene(rec: rec, edit: edit, sprites: sprites, track: cursorTrack, canvas: canvas)
        let comp = makeVideoComposition(duration: duration, trackID: track.trackID, box: SceneBox(scene), fps: 60)

        let gen = AVAssetImageGenerator(asset: asset)
        gen.videoComposition = comp
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        for time in [0.3, 1.35, 2.2, 3.2] {
            let (cg, _) = try await gen.image(at: CMTime(seconds: time, preferredTimescale: 600))
            let rep = NSBitmapImageRep(cgImage: cg)
            let url = outDir.appendingPathComponent(String(format: "frame-%.2f.png", time))
            try rep.representation(using: .png, properties: [:])?.write(to: url)
            print("frame", time, cg.width, "x", cg.height)
        }

        var fixedEdit = edit
        for i in fixedEdit.zooms.indices { fixedEdit.zooms[i].follow = false }
        let fixedScene = RenderScene(rec: rec, edit: fixedEdit, sprites: sprites, track: cursorTrack, canvas: canvas)
        let f1 = fixedScene.camera(at: 1.6), f2 = fixedScene.camera(at: 2.4)
        let m1 = scene.camera(at: 1.6), m2 = scene.camera(at: 2.4)
        print(String(format: "camera while pointer moves 1.6s→2.4s: follow (%.2f,%.2f)→(%.2f,%.2f), fixed (%.2f,%.2f)→(%.2f,%.2f)",
                     m1.cx, m1.cy, m2.cx, m2.cy, f1.cx, f1.cy, f2.cx, f2.cy))
        if abs(f1.cx - f2.cx) > 0.02 || abs(f1.cy - f2.cy) > 0.02 || abs(m1.cx - m2.cx) < 0.05 {
            throw NSError(domain: "SelfTest", code: 6, userInfo: [NSLocalizedDescriptionKey: "follow switch has no effect"])
        }
        // 1.5–2.5s cut out and 2.5–4.0s at double speed: 1.5 + 0.75 = 2.25s.
        var cutEdit = edit
        cutEdit.cuts = [CutRange(start: 1.5, end: 2.5)]
        cutEdit.setSpeed(2, from: 2.5, to: 4.0)
        print("pieces:", cutEdit.pieces.map { "\($0.start)-\($0.end) \($0.speed)x\($0.removed ? " removed" : "")" })
        print("out(3.0) =", cutEdit.outputTime(forSource: 3.0), " src(1.75) =", cutEdit.sourceTime(forOutput: 1.75))
        cutEdit.style.clickEffect = .ripple
        cutEdit.style.hideIdleCursor = true
        cutEdit.style.loopCursor = true
        cutEdit.style.clickSound = .sharp
        let clickOut = clicks.filter { cutEdit.isKept($0.t) }.map { cutEdit.outputTime(forSource: $0.t) }
        let assembled = try await Exporter.assemble(
            asset: asset, slices: cutEdit.layout, clickTimes: clickOut,
            clickSound: ClickSounds.url(for: .sharp), clickVolume: 0.8)
        let audioTracks = try await assembled.asset.loadTracks(withMediaType: .audio)
        print("click sound: \(clickOut.count) click(s) at \(clickOut), audio tracks in export: \(audioTracks.count), mix: \(assembled.sound.mix(edit) != nil)")
        print(String(format: "idle fade: opacity at 1.3s (click) %.2f, at 3.9s (still for 1.5s) %.2f", cutScenePreview(rec, cutEdit, sprites, cursorTrack, canvas).cursorOpacity(at: 1.3), cutScenePreview(rec, cutEdit, sprites, cursorTrack, canvas).cursorOpacity(at: 3.95)))
        let cutScene = RenderScene(
            rec: rec, edit: cutEdit, sprites: sprites, track: cursorTrack, canvas: canvas, timeMap: assembled.map)
        let outDuration = try await assembled.asset.load(.duration)
        let cutComp = makeVideoComposition(
            duration: outDuration, trackID: assembled.trackID, box: SceneBox(cutScene), fps: 60)

        // Pointer across the cut at 1.5s → 2.5s: sample it just before and just after.
        var path: [String] = []
        var maxStep = 0.0
        var prev: (x: Double, y: Double)?
        for i in 0...16 {
            let out = 1.1 + Double(i) * 0.05                      // finished-video time
            let p = cutScene.cursorPosition(at: cutEdit.sourceTime(forOutput: out))
            if let q = prev { maxStep = max(maxStep, hypot(p.x - q.x, p.y - q.y)) }
            prev = p
            if i % 2 == 0 { path.append(String(format: "%.2f:(%.2f,%.2f)", out, p.x, p.y)) }
        }
        print("pointer across cut:", path.joined(separator: " "))
        print(String(format: "largest pointer move between samples 0.05s apart: %.3f of the screen (a jump would be about 0.55)", maxStep))
        if maxStep > 0.2 {
            throw NSError(domain: "SelfTest", code: 7, userInfo: [NSLocalizedDescriptionKey: "pointer jumps at the cut"])
        }
        // A zoom that ends inside the removed part: the camera must ease out before the cut, not snap.
        var zoomCut = edit
        zoomCut.zooms = [ZoomSegment(start: 0.3, end: 2.0, scale: 2)]
        zoomCut.cuts = [CutRange(start: 1.5, end: 2.5)]
        let zcScene = RenderScene(rec: rec, edit: zoomCut, sprites: sprites, track: cursorTrack, canvas: canvas)
        var zoomSteps: [String] = []
        var biggestZoomStep = 0.0
        var lastScale: Double?
        var o = 1.0
        while o <= 2.0 {
            let sc = zcScene.camera(at: zoomCut.sourceTime(forOutput: o)).scale
            if let l = lastScale { biggestZoomStep = max(biggestZoomStep, abs(sc - l)) }
            lastScale = sc
            zoomSteps.append(String(format: "%.2f:%.2f", o, sc))
            o += 1.0 / 30
        }
        print("zoom level across the cut (finished-video time:level):", zoomSteps.enumerated().filter { $0.offset % 3 == 0 }.map(\.element).joined(separator: " "))
        print(String(format: "largest zoom change between frames: %.3f (a snap would be about 1.0)", biggestZoomStep))
        if biggestZoomStep > 0.15 {
            throw NSError(domain: "SelfTest", code: 8, userInfo: [NSLocalizedDescriptionKey: "zoom snaps at the cut"])
        }
        // Output 1.9s is 0.4s into the double-speed slice: recording time 3.3s (pointer is still there).
        let cutGen = AVAssetImageGenerator(asset: assembled.asset)
        cutGen.videoComposition = cutComp
        cutGen.requestedTimeToleranceBefore = .zero
        cutGen.requestedTimeToleranceAfter = .zero
        let (cutFrame, _) = try await cutGen.image(at: CMTime(seconds: 1.9, preferredTimescale: 600))
        try NSBitmapImageRep(cgImage: cutFrame).representation(using: .png, properties: [:])?
            .write(to: outDir.appendingPathComponent("cut-frame-out1.60.png"))
        let (refFrame, _) = try await gen.image(at: CMTime(seconds: 3.3, preferredTimescale: 600))
        try NSBitmapImageRep(cgImage: refFrame).representation(using: .png, properties: [:])?
            .write(to: outDir.appendingPathComponent("ref-frame-src2.70.png"))

        // New looks: a wallpaper with blur, the white arrow tilted, a rotated dot.
        if let wall = BackgroundLibrary.wallpapers.first {
            var look = edit
            look.style.background = "image"
            look.style.backgroundImage = wall.path
            look.style.backgroundBlur = 0.4
            look.style.cursorStyle = .white
            look.style.cursorRotation = 15
            look.style.tiltWhileMoving = true
            look.style.cursorSize = 3
            let lookScene = RenderScene(rec: rec, edit: look, sprites: sprites, track: cursorTrack, canvas: canvas)
            print("cursor angle while moving right at 0.5s: \(String(format: "%.1f", lookScene.cursorAngle(at: 0.5)))°, at rest 3.5s: \(String(format: "%.1f", lookScene.cursorAngle(at: 3.5)))°")
            let g = AVAssetImageGenerator(asset: asset)
            g.videoComposition = makeVideoComposition(duration: duration, trackID: track.trackID, box: SceneBox(lookScene), fps: 30)
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
            let (cg, _) = try await g.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
            try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?
                .write(to: outDir.appendingPathComponent("look.png"))
            print("look frame with \(wall.lastPathComponent): \(cg.width)x\(cg.height)")
        }

        let out = outDir.appendingPathComponent("export.mp4")
        let started = Date()
        try await Exporter.export(
            asset: assembled.asset, composition: cutComp,
            range: CMTimeRange(start: .zero, duration: outDuration), to: out, audioMix: assembled.sound.mix(edit))
        let exported = AVURLAsset(url: out)
        let exportedAudio = try await exported.loadTracks(withMediaType: .audio)
        print("audio tracks in exported file: \(exportedAudio.count)")
        let d = try await exported.load(.duration).seconds
        let size = (try fm.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        let natural = try await exported.loadTracks(withMediaType: .video).first?.load(.naturalSize) ?? .zero
        print(String(
            format: "export with cut and speed: %.2fs (expected 2.25), %d bytes, %.0fx%.0f, took %.1fs",
            d, size, natural.width, natural.height, Date().timeIntervalSince(started)))
        if abs(d - 2.25) > 0.1 {
            throw NSError(domain: "SelfTest", code: 5, userInfo: [NSLocalizedDescriptionKey: "cut export has wrong length \(d)"])
        }
    }

    private static func cutScenePreview(
        _ rec: RecordingInfo, _ edit: EditState, _ sprites: [Int: CursorSprite], _ track: CursorTrack, _ canvas: CGSize
    ) -> RenderScene {
        RenderScene(rec: rec, edit: edit, sprites: sprites, track: track, canvas: canvas)
    }

    private static func writeSyntheticMovie(to url: URL, width: Int, height: Int, fps: Int, seconds: Int) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for i in 0..<(fps * seconds) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let buffer = pb else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: Backdrop.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                drawFakeApp(ctx, w: CGFloat(width), h: CGFloat(height), frame: i)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(fps * seconds), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
    }

    private static func drawFakeApp(_ ctx: CGContext, w: CGFloat, h: CGFloat, frame: Int) {
        ctx.setFillColor(Backdrop.color(0xF7F7F9))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(Backdrop.color(0xE9EAEE))
        ctx.fill(CGRect(x: 0, y: 0, width: 300, height: h))
        ctx.setFillColor(Backdrop.color(0xFFFFFF))
        ctx.fill(CGRect(x: 300, y: h - 90, width: w - 300, height: 90))
        for r in 0..<8 {
            ctx.setFillColor(Backdrop.color(r == 2 ? 0x7C5CFF : 0xC9CCD6))
            ctx.fill(CGRect(x: 30, y: h - 160 - CGFloat(r) * 56, width: 220, height: 28))
        }
        let palette: [UInt32] = [0x38BDF8, 0xF472B6, 0x34D399, 0xFBBF24, 0xA78BFA, 0xFB7185]
        for i in 0..<6 {
            let col = CGFloat(i % 3), row = CGFloat(i / 3)
            ctx.setFillColor(Backdrop.color(palette[i]))
            let rect = CGRect(x: 350 + col * 410, y: h - 480 - row * 380, width: 370, height: 330)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 24, cornerHeight: 24, transform: nil))
            ctx.fillPath()
        }
        // A moving bar so motion is visible between frames.
        ctx.setFillColor(Backdrop.color(0x111827))
        ctx.fill(CGRect(x: 340 + CGFloat(frame) * 8, y: h - 60, width: 120, height: 24))

        let g = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = g
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 34, weight: .semibold),
            .foregroundColor: NSColor(white: 0.1, alpha: 1),
        ]
        NSAttributedString(string: "Dashboard — demo project", attributes: attrs)
            .draw(at: CGPoint(x: 350, y: h - 140))
        NSGraphicsContext.restoreGraphicsState()
    }
}

enum IconMaker {
    /// Draws the app icon: the logo on a white rounded plate, in the standard macOS icon shape.
    static func write(to url: URL, logo: URL?) {
        let size = CGSize(width: 1024, height: 1024)
        guard let ctx = Backdrop.makeContext(size) else { return }
        let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
        let path = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: Backdrop.color(0x000000, 0.35))
        ctx.addPath(path)
        ctx.setFillColor(Backdrop.color(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let logo,
           let source = CGImageSourceCreateWithURL(logo as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            // The artwork has a wide empty margin: use the middle of it so the mark fills the icon.
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let side = min(w, h) * 0.74
            let crop = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)
            ctx.interpolationQuality = .high
            ctx.draw(image.cropping(to: crop) ?? image, in: plate)
        } else {
            Backdrop.drawBackground(ctx, size: size, id: "aurora", solidHex: "")
        }
        ctx.restoreGState()
        guard let cg = ctx.makeImage() else { return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// Exports a project from the command line (used to make demo clips):
/// AdzStudio --export <project folder> <out.mp4> [short side] [fps]
enum ExportCLI {
    static func run(args: [String], at i: Int) {
        let dir = URL(fileURLWithPath: args[i + 1])
        let out = URL(fileURLWithPath: args[i + 2])
        let shortSide = args.count > i + 3 ? Int(args[i + 3]) ?? 1080 : 1080
        let fps = args.count > i + 4 ? Int32(args[i + 4]) ?? 30 : 30
        Task { @MainActor in
            do {
                _ = NSApplication.shared
                let rec = try ProjectStore.loadRecording(dir: dir)
                var canvas = CGSize.zero
                try await ProjectExport.run(dir: dir, to: out, fps: fps, canvas: { edit in
                    canvas = canvasSize(
                        aspect: edit.style.aspect.ratio(source: edit.style.croppedSize(CGSize(width: rec.sourceWidth, height: rec.sourceHeight))),
                        shortSide: shortSide)
                    return canvas
                })
                let duration = try await AVURLAsset(url: out).load(.duration)
                print("EXPORTED \(out.path) \(Int(canvas.width))x\(Int(canvas.height)) \(duration.seconds)s")
                exit(0)
            } catch {
                print("EXPORT FAILED: \(error)")
                exit(1)
            }
        }
        RunLoop.main.run()
    }
}
