import AVFoundation
import CoreImage
import Foundation

/// Renders only the mouse pointer, on a see-through background, for a recording that was cut
/// in another editor (Premiere Pro). The editor sends the pieces it kept; the pointer follows the
/// real mouse in each piece and glides smoothly across every cut instead of jumping.
///
/// `--cursor-layer <job.json>`; the job is written by the Premiere panel:
/// {"project": "<…/X.adzstudio>", "out": "<file.mov>", "fps": 30, "width": 1920, "height": 1080,
///  "segments": [{"t0": 0, "t1": 4.5, "src": 12.0, "speed": 1}, …]}
/// Times are seconds from the start of the layer; `src` is where that piece starts in the recording.
enum CursorLayer {
    struct Segment: Codable {
        var t0: Double
        var t1: Double
        var src: Double
        var speed: Double?
    }

    struct Job: Codable {
        var project: String
        var out: String
        var fps: Double
        var width: Int
        var height: Int
        var segments: [Segment]
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Length of the glide across a cut (half before it, half after).
    static let glide = 0.8

    static func render(_ job: Job, progress: (Double) -> Void) async throws {
        let dir = URL(fileURLWithPath: job.project)
        let rec = try ProjectStore.loadRecording(dir: dir)
        let edit = try ProjectStore.loadEdit(dir: dir)
        guard edit.parts.isEmpty else { throw Failure(message: "This recording has added clips. Export it from Adz Studio instead.") }
        let style = edit.style
        guard !rec.samples.isEmpty else { throw Failure(message: "This recording has no mouse data.") }
        let segs = job.segments.filter { $0.t1 > $0.t0 }.sorted { $0.t0 < $1.t0 }
        guard let last = segs.last else { throw Failure(message: "No clips to follow.") }

        let track = CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: style.cursorSmoothing)
        let sprites = SceneBuilder.loadSprites(dir: dir, rec: rec)
        var styled: [CursorKind: CursorSprite] = [:]
        if SceneBuilder.styleSprite(for: style) != nil {
            for k in CursorKind.allCases { styled[k] = SceneBuilder.styleSprite(for: style, kind: k) }
        }
        func sprite(atSource s: Double) -> CursorSprite? {
            let recorded = sprites[track.cursorID(at: s)] ?? sprites[0]
            guard !styled.isEmpty else { return recorded }
            return styled[recorded?.kind ?? .arrow] ?? styled[.arrow]
        }

        func source(_ seg: Segment, _ t: Double) -> Double {
            min(max(seg.src + (t - seg.t0) * (seg.speed ?? 1), 0), rec.duration)
        }
        /// Pointer position at layer time `t`, gliding across cuts. Nil where no clip is.
        func position(_ t: Double) -> (x: Double, y: Double, src: Double)? {
            guard let i = segs.firstIndex(where: { t >= $0.t0 && t < $0.t1 }) ?? (t >= last.t1 - 1e-6 ? segs.count - 1 : nil) else { return nil }
            let seg = segs[i]
            let s = source(seg, t)
            var p = track.position(at: s)
            // Glide from the previous piece / into the next one when they meet and the recording jumps.
            func blend(from a: Segment, to b: Segment, at cut: Double) -> (Double, Double)? {
                let half = min(glide / 2, (a.t1 - a.t0) / 2, (b.t1 - b.t0) / 2)
                guard half > 0.01, abs(t - cut) < half else { return nil }
                let aEnd = source(a, a.t1), bStart = source(b, b.t0)
                guard abs(bStart - aEnd) > 0.05 else { return nil }            // no real jump
                let pa = t < cut ? track.position(at: source(a, t)) : track.position(at: aEnd)
                let pb = t < cut ? track.position(at: bStart) : track.position(at: source(b, t))
                let x = (t - (cut - half)) / (2 * half)
                let f = x * x * x * (x * (6 * x - 15) + 10)
                return (pa.x + (pb.x - pa.x) * f, pa.y + (pb.y - pa.y) * f)
            }
            if i > 0, abs(segs[i - 1].t1 - seg.t0) < 0.05, let b = blend(from: segs[i - 1], to: seg, at: seg.t0) { p = b }
            if i + 1 < segs.count, abs(seg.t1 - segs[i + 1].t0) < 0.05, let b = blend(from: seg, to: segs[i + 1], at: seg.t1) { p = b }
            return (p.x, p.y, s)
        }

        // Writer: ProRes 4444 keeps the see-through background.
        let url = URL(fileURLWithPath: job.out)
        try? FileManager.default.removeItem(at: url)
        let W = job.width - job.width % 2, H = job.height - job.height % 2
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes4444, AVVideoWidthKey: W, AVVideoHeightKey: H,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw Failure(message: writer.error?.localizedDescription ?? "Could not write.") }
        writer.startSession(atSourceTime: .zero)

        let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])
        let clear = CIImage(color: .clear).cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        // The layer covers the recording's full picture at W×H, so one recording pixel is this big.
        let toLayer = Double(W) / Double(rec.sourceWidth)
        let fps = max(job.fps, 1)
        let frames = Int((last.t1 * fps).rounded(.up))
        let timescale: CMTimeScale = 90000
        var lastPos: (x: Double, y: Double)?

        for f in 0..<frames {
            let t = Double(f) / fps
            var img = clear
            if let p = position(t), let sp = sprite(atSource: p.src) {
                // Lean while moving, as in Adz Studio.
                var angle = style.cursorRotation
                if style.tiltWhileMoving, let lp = lastPos {
                    let vx = (p.x - lp.x) * fps
                    angle -= max(-28, min(28, vx * 40 * style.tiltAmount))
                }
                lastPos = (p.x, p.y)
                let alpha = style.hideIdleCursor ? track.idleOpacity(at: p.src) : 1
                if style.showCursor, alpha > 0.01 {
                    let k = CGFloat(rec.pixelScale * style.cursorSize * sp.pointWidth * toLayer) / sp.image.extent.width
                    let hx = CGFloat(sp.hotX) * sp.image.extent.width * k
                    let hy = CGFloat(1 - sp.hotY) * sp.image.extent.height * k
                    var tf = CGAffineTransform(scaleX: k, y: k).concatenating(CGAffineTransform(translationX: -hx, y: -hy))
                    if abs(angle) > 0.05 { tf = tf.concatenating(CGAffineTransform(rotationAngle: CGFloat(angle * .pi / 180))) }
                    tf = tf.concatenating(CGAffineTransform(translationX: CGFloat(p.x) * CGFloat(W), y: CGFloat(1 - p.y) * CGFloat(H)))
                    var pointer = sp.image.transformed(by: tf, highQualityDownsample: true)
                    if alpha < 0.99 {
                        pointer = pointer.applyingFilter("CIColorMatrix", parameters: [
                            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha)),
                        ])
                    }
                    img = pointer.composited(over: clear).cropped(to: clear.extent)
                }
            } else {
                lastPos = nil
            }
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw Failure(message: "Could not prepare frames.") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw Failure(message: "Out of memory.") }
            ctx.render(img, to: pb, bounds: clear.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            if !adaptor.append(pb, withPresentationTime: CMTime(seconds: Double(f) / fps, preferredTimescale: timescale)) {
                throw Failure(message: writer.error?.localizedDescription ?? "Could not add a frame.")
            }
            if f % 30 == 0 { progress(Double(f) / Double(max(frames, 1))) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: Double(frames) / fps, preferredTimescale: timescale))
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure(message: writer.error?.localizedDescription ?? "Could not finish.") }
        progress(1)
    }

    static func runCLI(args: [String], at i: Int) {
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let job = try JSONDecoder().decode(Job.self, from: Data(contentsOf: URL(fileURLWithPath: args[i + 1])))
                try await render(job) { p in
                    print("PROGRESS \(Int(p * 100))")
                    fflush(stdout)
                }
                print("DONE \(job.out)")
            } catch {
                print("FAILED \(error.localizedDescription)")
            }
            fflush(stdout)
            sem.signal()
        }
        sem.wait()
    }
}
