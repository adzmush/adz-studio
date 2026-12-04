import AVFoundation
import CoreImage
import Foundation
import Vision

// MARK: - Model

enum BlurKind: String, Codable, CaseIterable, Identifiable {
    case blur, mosaic
    var id: String { rawValue }
    var label: String { self == .blur ? "Blur" : "Mosaic" }
}

/// Where a moving blur's centre is at a moment (recording time; position as a share of the picture).
struct BlurKey: Codable, Equatable {
    var t: Double
    var x: Double
    var y: Double
}

/// A box over private information. Times are recording times; the box is a share of the
/// recording's picture, measured from its top-left. A tracked box moves with what it covers.
struct BlurRegion: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var kind = BlurKind.mosaic
    /// 0…1
    var strength = 0.5
    /// Centre positions over time when the box follows movement; empty = it stays put.
    var track: [BlurKey] = []

    func isActive(at t: Double) -> Bool { t >= start - 1e-4 && t <= end + 1e-4 }

    /// The box at a moment, as a share of the picture (top-left origin).
    func rect(at t: Double) -> CGRect {
        guard let first = track.first, let last = track.last else { return CGRect(x: x, y: y, width: w, height: h) }
        var c: (Double, Double)
        if t <= first.t { c = (first.x, first.y) } else if t >= last.t { c = (last.x, last.y) } else {
            // Binary search for the two keys around t.
            var lo = 0, hi = track.count - 1
            while hi - lo > 1 { let mid = (lo + hi) / 2; if track[mid].t <= t { lo = mid } else { hi = mid } }
            let a = track[lo], b = track[hi]
            let f = (t - a.t) / max(b.t - a.t, 1e-6)
            c = (a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f)
        }
        return CGRect(x: c.0 - w / 2, y: c.1 - h / 2, width: w, height: h)
    }

    /// Moves the box (and its whole tracked path) by a share of the picture.
    mutating func move(dx: Double, dy: Double) {
        x += dx; y += dy
        for i in track.indices { track[i].x += dx; track[i].y += dy }
    }
}

// MARK: - Drawing

enum BlurRenderer {
    /// The blurred / pixelated patches only (see-through elsewhere), for a source picture W×H at time t.
    static func patches(_ img: CIImage, regions: [BlurRegion], t: Double, width W: CGFloat, height H: CGFloat) -> CIImage? {
        var out: CIImage?
        for r in regions where r.isActive(at: t) {
            let n = r.rect(at: t)
            var px = CGRect(x: n.minX * W, y: (1 - n.maxY) * H, width: n.width * W, height: n.height * H).integral
            px = px.intersection(CGRect(x: 0, y: 0, width: W, height: H))
            guard px.width >= 2, px.height >= 2 else { continue }
            let s = CGFloat(min(max(r.strength, 0), 1))
            let patch: CIImage
            switch r.kind {
            case .blur:
                let radius = max(W, H) * (0.004 + 0.018 * s)
                patch = img.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: px)
            case .mosaic:
                let cell = max(6, min(W, H) * (0.01 + 0.035 * s))
                patch = img.clampedToExtent()
                    .applyingFilter("CIPixellate", parameters: [
                        kCIInputScaleKey: cell, kCIInputCenterKey: CIVector(x: px.minX, y: px.minY),
                    ])
                    .cropped(to: px)
            }
            out = out.map { patch.composited(over: $0) } ?? patch
        }
        return out
    }

    static func apply(_ img: CIImage, regions: [BlurRegion], t: Double, width W: CGFloat, height H: CGFloat) -> CIImage {
        guard !regions.isEmpty, let p = patches(img, regions: regions, t: t, width: W, height: H) else { return img }
        return p.composited(over: img)
    }
}

// MARK: - Following movement

enum BlurTracker {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Follows what is inside the box from its start to its end, frame by frame (about 30 a second).
    /// The box keeps its size; only its position moves.
    static func track(asset: AVAsset, region: BlurRegion, progress: @escaping @Sendable (Double) -> Void) async throws -> [BlurKey] {
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(message: "No video.") }
        let reader = try AVAssetReader(asset: asset)
        let span = max(region.end - region.start, 0.05)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: region.start, preferredTimescale: 600),
                                       duration: CMTime(seconds: span + 0.05, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        // Frames are kept as references for a while, so each needs its own memory.
        output.alwaysCopiesSampleData = true
        reader.add(output)
        guard reader.startReading() else { throw Failure(message: reader.error?.localizedDescription ?? "Could not read the video.") }

        // Screen content moves by sliding (scrolling, panels opening), so instead of guessing what
        // the box looks like, measure exactly how far the picture under it shifted since the last
        // frame and move the box by that much. Nothing moving measures as zero, so it never drifts.
        let size = try await video.load(.naturalSize)
        let W = size.width, H = size.height
        var box = region.rect(at: region.start)                  // share of the picture, top-left origin
        var keys: [BlurKey] = [BlurKey(t: region.start, x: box.midX, y: box.midY)]
        var lastT = -1.0
        // Each frame is compared with a reference picture (not just the frame before), so the small
        // rounding of each measurement can't add up. The reference is a snapshot of the area around
        // the box; it is retaken once the content has shifted a long way.
        let snapshots = CIContext(options: [.cacheIntermediates: false])
        var window = CGRect.zero                                    // pixels, bottom-left origin
        var reference: CIImage?
        var referenceBox = box
        // The area searched around the box. It must be much bigger than a small box: a quick scroll
        // can move the page a fifth of the screen between two frames, and a move bigger than the
        // area can't be measured. So it is at least a third of the screen tall and a quarter wide.
        func windowFor(_ b: CGRect) -> CGRect {
            let w = max(b.width * W * 1.6, W * 0.25), h = max(b.height * H * 3, H * 0.34)
            return CGRect(x: b.midX * W - w / 2, y: (1 - b.midY) * H - h / 2, width: w, height: h).integral
                .intersection(CGRect(x: 0, y: 0, width: W, height: H))
        }
        /// How different two pictures are where they overlap (0 = identical).
        func difference(_ a: CIImage, _ b: CIImage) -> Double {
            let area = a.extent.intersection(b.extent)
            guard area.width >= 4, area.height >= 4 else { return .infinity }
            let diff = a.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: b])
                .cropped(to: area)
                .applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: area)])
            var px = [Float](repeating: 0, count: 4)
            snapshots.render(diff, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                             format: .RGBAf, colorSpace: nil)
            return Double(px[0] + px[1] + px[2])
        }
        func snapshot(_ frame: CIImage, _ area: CGRect? = nil) -> CIImage? {
            let a = area ?? window
            guard a.width >= 16, a.height >= 16,
                  let cg = snapshots.createCGImage(frame, from: a) else { return nil }
            return CIImage(cgImage: cg)
        }
        // For the fine adjustment: a small area around the box, as it looked when the box was placed.
        func fineArea(_ b: CGRect) -> CGRect {
            let px = CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H)
            let pad = max(px.height * 0.8, 24)
            return px.insetBy(dx: -pad, dy: -pad).integral
        }
        var original: CIImage?
        var originalSize = CGSize.zero
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let t = sample.presentationTimeStamp.seconds
            // Every frame (up to 60 a second): the smaller each step, the more reliably a fast scroll is measured.
            guard t >= region.start - 0.02, t <= region.end + 0.02, t - lastT >= 1.0 / 60 - 0.002 else { continue }
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            lastT = t
            let frame = CIImage(cvPixelBuffer: pb)
            guard let ref = reference else {
                referenceBox = box
                window = windowFor(box)
                reference = snapshot(frame)
                let fa = fineArea(box)
                if fa == fa.intersection(CGRect(x: 0, y: 0, width: W, height: H)) {
                    original = snapshot(frame, fa)
                    originalSize = fa.size
                }
                continue
            }
            // Once the box has left the screen (its content slid or scrolled away), it stays there.
            let gone = box.minX >= 1 || box.maxX <= 0 || box.minY >= 1 || box.maxY <= 0
            if !gone, let current = snapshot(frame) {
                let req = VNTranslationalImageRegistrationRequest(targetedCIImage: current)
                try? VNImageRequestHandler(ciImage: ref).perform([req])
                if let obs = req.results?.first as? VNImageTranslationAlignmentObservation {
                    // The measurement is the opposite of how far the content moved.
                    let dx = -obs.alignmentTransform.tx, dy = -obs.alignmentTransform.ty
                    // Only believe a move that really lines the pictures up: if the content changed
                    // (a row lit up, a dialog opened) instead of sliding, the box stays where it is.
                    let moved = abs(dx) + abs(dy) >= 1
                    let aligned = current.transformed(by: obs.alignmentTransform)
                    // A real slide lines up almost perfectly once shifted (what's left is near zero);
                    // a fade, a dialog opening or a page changing doesn't, whatever shift is tried.
                    let before = difference(current, ref), after = difference(aligned, ref)
                    let believable = !moved || (abs(dx) < window.width * 0.6 && abs(dy) < window.height * 0.6
                        && after < 0.05 && after < 0.25 * before)
                    if moved && believable {
                        box.origin.x = referenceBox.minX + dx / W
                        box.origin.y = referenceBox.minY - dy / H
                        if abs(dx) > window.width * 0.3 || abs(dy) > window.height * 0.3 {
                            referenceBox = box
                            window = windowFor(box)
                            reference = snapshot(frame)
                        }
                    }
                }
            }
            // Fine adjustment: line the box up exactly with what it covered at the start, so the
            // small errors of the big search don't show. It is worked out afresh each frame on top
            // of the big search's position and kept small, so it can never wander off; and it is
            // used only while that content still looks the same.
            var fine = box
            if let orig = original, !(box.minX >= 1 || box.maxX <= 0 || box.minY >= 1 || box.maxY <= 0) {
                let fa = fineArea(box)
                if fa.size == originalSize, fa == fa.intersection(CGRect(x: 0, y: 0, width: W, height: H)),
                   let here = snapshot(frame, fa) {
                    let req = VNTranslationalImageRegistrationRequest(targetedCIImage: here)
                    try? VNImageRequestHandler(ciImage: orig).perform([req])
                    if let obs = req.results?.first as? VNImageTranslationAlignmentObservation {
                        let dx = -obs.alignmentTransform.tx, dy = -obs.alignmentTransform.ty
                        let limit = max(40, min(fa.width, fa.height) * 0.2)
                        let small = abs(dx) <= limit && abs(dy) <= limit && abs(dx) + abs(dy) >= 1
                        let before = difference(here, orig), after = difference(here.transformed(by: obs.alignmentTransform), orig)
                        if small, after < 0.05, after < 0.3 * before {
                            fine.origin.x += dx / W
                            fine.origin.y -= dy / H
                        }
                    }
                }
            }
            keys.append(BlurKey(t: t, x: fine.midX, y: fine.midY))
            progress(min(1, (t - region.start) / span))
        }
        reader.cancelReading()
        if let last = keys.last, last.t < region.end { keys.append(BlurKey(t: region.end, x: last.x, y: last.y)) }
        progress(1)
        return keys
    }
}

// MARK: - Layer for Premiere

/// Renders only the blurred patches (see-through elsewhere) for a recording cut in Premiere,
/// following the same job format as the cursor layer. Patches come from the recording's own
/// pixels, so placed above the clip they hide what is under them.
enum BlurLayer {
    static func render(_ job: CursorLayer.Job, progress: (Double) -> Void) async throws {
        let dir = URL(fileURLWithPath: job.project)
        let edit = try ProjectStore.loadEdit(dir: dir)
        let rec = try ProjectStore.loadRecording(dir: dir)
        guard edit.parts.isEmpty else { throw CursorLayer.Failure(message: "This recording has added clips. Export it from Adz Studio instead.") }
        let regions = edit.blurs
        guard !regions.isEmpty else { throw CursorLayer.Failure(message: "This recording has no blurs.") }
        let segs = job.segments.filter { $0.t1 > $0.t0 }.sorted { $0.t0 < $1.t0 }
        guard let lastSeg = segs.last else { throw CursorLayer.Failure(message: "No clips to follow.") }
        let asset = AVURLAsset(url: ProjectStore.movieURL(dir))
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw CursorLayer.Failure(message: "No video.")
        }

        let url = URL(fileURLWithPath: job.out)
        try? FileManager.default.removeItem(at: url)
        let W = job.width - job.width % 2, H = job.height - job.height % 2
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes4444, AVVideoWidthKey: W, AVVideoHeightKey: H,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw CursorLayer.Failure(message: writer.error?.localizedDescription ?? "Could not write.") }
        writer.startSession(atSourceTime: .zero)
        let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])
        let bounds = CGRect(x: 0, y: 0, width: W, height: H)
        let clear = CIImage(color: .clear).cropped(to: bounds)
        let fps = max(job.fps, 1)
        let frames = Int((lastSeg.t1 * fps).rounded(.up))

        // One reader per piece, read forward; the newest frame at or before the wanted moment is used.
        var readerSeg = -1
        var reader: AVAssetReader?
        var output: AVAssetReaderTrackOutput?
        var current: CMSampleBuffer?, upcoming: CMSampleBuffer?
        func open(_ i: Int) throws {
            reader?.cancelReading()
            let s = segs[i]
            let src0 = s.src, src1 = s.src + (s.t1 - s.t0) * (s.speed ?? 1)
            let r = try AVAssetReader(asset: asset)
            r.timeRange = CMTimeRange(start: CMTime(seconds: max(0, src0 - 0.5), preferredTimescale: 600),
                                      end: CMTime(seconds: min(rec.duration + 1, src1 + 0.2), preferredTimescale: 600))
            let o = AVAssetReaderTrackOutput(track: video, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ])
            o.alwaysCopiesSampleData = false
            r.add(o)
            guard r.startReading() else { throw CursorLayer.Failure(message: "Could not read the recording.") }
            reader = r; output = o; readerSeg = i
            current = o.copyNextSampleBuffer(); upcoming = o.copyNextSampleBuffer()
        }
        func frame(at srcT: Double) -> CIImage? {
            while let u = upcoming, u.presentationTimeStamp.seconds <= srcT + 1e-4 {
                current = u
                upcoming = output?.copyNextSampleBuffer()
            }
            guard let c = current, let pb = CMSampleBufferGetImageBuffer(c) else { return nil }
            var img = CIImage(cvPixelBuffer: pb)
            if abs(img.extent.width - CGFloat(W)) > 1 || abs(img.extent.height - CGFloat(H)) > 1 {
                img = img.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / img.extent.width, y: CGFloat(H) / img.extent.height))
            }
            return img
        }

        for f in 0..<frames {
            let t = Double(f) / fps
            var img = clear
            if let i = segs.firstIndex(where: { t >= $0.t0 && t < $0.t1 }) {
                let s = segs[i]
                let srcT = min(max(s.src + (t - s.t0) * (s.speed ?? 1), 0), rec.duration)
                if regions.contains(where: { $0.isActive(at: srcT) }) {
                    if readerSeg != i { try open(i) }
                    if let src = frame(at: srcT),
                       let p = BlurRenderer.patches(src, regions: regions, t: srcT, width: CGFloat(W), height: CGFloat(H)) {
                        img = p.composited(over: clear).cropped(to: bounds)
                    }
                }
            }
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw CursorLayer.Failure(message: "Could not prepare frames.") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw CursorLayer.Failure(message: "Out of memory.") }
            ctx.render(img, to: pb, bounds: bounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            if !adaptor.append(pb, withPresentationTime: CMTime(seconds: t, preferredTimescale: 90000)) {
                throw CursorLayer.Failure(message: writer.error?.localizedDescription ?? "Could not add a frame.")
            }
            if f % 30 == 0 { progress(Double(f) / Double(max(frames, 1))) }
        }
        reader?.cancelReading()
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: Double(frames) / fps, preferredTimescale: 90000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw CursorLayer.Failure(message: writer.error?.localizedDescription ?? "Could not finish.") }
        progress(1)
    }

    static func runCLI(args: [String], at i: Int) {
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let job = try JSONDecoder().decode(CursorLayer.Job.self, from: Data(contentsOf: URL(fileURLWithPath: args[i + 1])))
                try await render(job) { p in print("PROGRESS \(Int(p * 100))"); fflush(stdout) }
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
