import AppKit
import AVFoundation
import CoreImage
import Foundation
import UniformTypeIdentifiers

// MARK: - Models

/// One stretch of the clip row's material: part of the recording itself, or part of an added video.
/// Laid end to end, the parts make up the project's own clock ("recording time").
struct MediaPart: Codable, Equatable {
    /// "" = the recording itself; otherwise a file inside the project folder ("clips/….mp4").
    var file = ""
    var name = ""
    /// Where this part starts in its own file.
    var start: Double
    var length: Double
    var isClip: Bool { !file.isEmpty }
}

/// Where an added video sits on the project's clock.
struct ClipRange: Equatable {
    var start: Double
    var end: Double
    var name: String
    func contains(_ t: Double) -> Bool { t >= start - 1e-4 && t < end - 1e-4 }
}

/// Music, a voice-over or any other sound laid under the video.
struct SoundClip: Codable, Identifiable, Equatable {
    var id = UUID()
    /// A file inside the project folder ("sounds/….m4a").
    var file: String
    var name: String
    /// The moment of the recording it starts at, so it stays with what is on screen.
    var start: Double
    /// How much of the beginning of the file is skipped.
    var offset = 0.0
    /// How long it plays (seconds of the finished video).
    var length: Double
    /// How long the whole file is.
    var fileLength: Double
    /// 0…1.5
    var volume = 1.0
    var fadeIn = 0.0
    var fadeOut = 0.0
    var isVoice = false
}

extension EditState {
    var clipRanges: [ClipRange] {
        var out: [ClipRange] = []
        var t = 0.0
        for p in parts {
            if p.isClip {
                if let last = out.last, abs(last.end - t) < 1e-6, last.name == p.name { out[out.count - 1].end = t + p.length }
                else { out.append(ClipRange(start: t, end: t + p.length, name: p.name)) }
            }
            t += p.length
        }
        return out
    }

    func clip(at t: Double) -> ClipRange? { clipRanges.first { $0.contains(t) } }

    /// Puts a video in at `p`; everything after it moves along. With `splitting`, anything that runs
    /// across that moment (a zoom, a blur…) pauses during the added video instead of covering it.
    mutating func insert(_ part: MediaPart, at p: Double, splitting: Bool = true) {
        let d = part.length
        var next: [MediaPart] = []
        var t = 0.0, placed = false
        for old in parts.isEmpty ? [MediaPart(start: 0, length: duration)] : parts {
            if !placed, p < t + old.length - 1e-6 {
                var a = old, b = old
                a.length = p - t
                b.start += p - t
                b.length -= p - t
                if a.length > 1e-6 { next.append(a) }
                next.append(part)
                next.append(b)
                placed = true
            } else {
                next.append(old)
            }
            t += old.length
        }
        if !placed { next.append(part) }
        parts = next

        /// The new range (or two) for something that was shown from `a` to `b`.
        func moved(_ a: Double, _ b: Double) -> [(start: Double, end: Double, shifted: Bool)] {
            if b <= p { return [(a, b, false)] }
            if a >= p { return [(a + d, b + d, true)] }
            return splitting ? [(a, p, false), (p + d, b + d, true)] : [(a, b + d, false)]
        }
        func after(_ t: Double) -> Double { t >= p ? t + d : t }

        zooms = zooms.flatMap { z -> [ZoomSegment] in
            let r = moved(z.start, z.end)
            return r.enumerated().compactMap { i, m -> ZoomSegment? in
                if r.count > 1, m.end - m.start < 0.4 { return nil }
                var n = z
                if i > 0 { n.id = UUID() }
                n.start = m.start; n.end = m.end
                return n
            }
        }
        blurs = blurs.flatMap { b in
            moved(b.start, b.end).enumerated().map { i, m in
                var n = b
                if i > 0 { n.id = UUID() }
                n.start = m.start; n.end = m.end
                // The path it follows moves with it.
                if m.shifted { for k in n.track.indices { n.track[k].t += d } }
                else if !splitting { for k in n.track.indices { n.track[k].t = after(n.track[k].t) } }
                return n
            }
        }
        notes = notes.flatMap { o -> [Note] in
            let r = moved(o.start, o.end)
            return r.enumerated().compactMap { i, m -> Note? in
                if r.count > 1, m.end - m.start < 0.3 { return nil }
                var n = o
                if i > 0 { n.id = UUID() }
                n.start = m.start; n.end = m.end
                return n
            }
        }
        cameraSegments = cameraSegments.flatMap { o -> [CameraSegment] in
            let r = moved(o.start, o.end)
            return r.enumerated().compactMap { i, m -> CameraSegment? in
                if r.count > 1, m.end - m.start < 0.1 { return nil }
                var n = o
                if i > 0 { n.id = UUID() }
                n.start = m.start; n.end = m.end
                return n
            }
        }
        captions = captions.map { c in
            // A line being said right there stays in one piece, on its longer side.
            var n = c
            let r = moved(c.start, c.end).max { $0.end - $0.start < $1.end - $1.start }!
            n.start = r.start; n.end = r.end
            return n
        }
        cuts = cuts.flatMap { c in moved(c.start, c.end).map { CutRange(start: $0.start, end: $0.end) } }
        speeds = speeds.flatMap { s in moved(s.start, s.end).map { SpeedRange(start: $0.start, end: $0.end, speed: s.speed) } }
        splits = splits.map(after)
        for i in sounds.indices where sounds[i].start > p + 0.01 { sounds[i].start += d }
        duration += d
        trimEnd += d
        if splitting { splits += [p, p + d] } else { addCut(from: p, to: p + d) }
    }
}

// MARK: - Putting the material together

/// Everything the editor and the exporter need to show a project, with its added videos in place.
struct ProjectMedia {
    var rec: RecordingInfo
    var asset: AVAsset
    var camera: AVAsset?

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The real end of a movie's picture. (A movie saved during a crash reports only its first block.)
    static func length(of asset: AVAsset) async throws -> CMTime {
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure(message: "This recording has no video.")
        }
        let trackEnd = (try? await video.load(.timeRange))?.end ?? .zero
        let movie = try await asset.load(.duration)
        return CMTimeCompare(trackEnd, movie) > 0 ? trackEnd : movie
    }

    static func load(dir: URL, edit: EditState) async throws -> ProjectMedia {
        var rec = try ProjectStore.loadRecording(dir: dir)
        let base = AVURLAsset(url: ProjectStore.movieURL(dir))
        let seconds = try await length(of: base).seconds
        // A recording that was stopped unexpectedly can be a little shorter than its saved data says.
        if seconds > 0.1, seconds < rec.duration - 0.05 {
            rec.duration = seconds
            rec.samples = rec.samples.filter { $0.t <= seconds + 0.5 }
            rec.clicks = rec.clicks.filter { $0.t <= seconds }
        }
        let camURL = rec.camera.map { dir.appendingPathComponent($0) }
        let cam = camURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? AVURLAsset(url: $0) : nil }
        guard !edit.parts.isEmpty else { return ProjectMedia(rec: rec, asset: base, camera: cam) }

        // The picture is one track; each file's sound gets its own, so different kinds never mix.
        let comp = AVMutableComposition()
        guard let picture = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure(message: "Could not put the clips together.")
        }
        var sources: [String: (video: AVAssetTrack, audio: [(from: AVAssetTrack, to: AVMutableCompositionTrack, range: CMTimeRange)], asset: AVURLAsset)] = [:]
        let camSource = try await cam?.loadTracks(withMediaType: .video).first
        let camRange = try await camSource?.load(.timeRange)
        let camComp = AVMutableComposition()
        let camTrack = camSource == nil ? nil : camComp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)

        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }
        var merged = rec
        merged.samples = []; merged.clicks = []; merged.keys = rec.keys == nil ? nil : []
        var t = 0.0
        for part in edit.parts {
            if sources[part.file] == nil {
                let asset = part.isClip ? AVURLAsset(url: dir.appendingPathComponent(part.file)) : base
                guard let video = try? await asset.loadTracks(withMediaType: .video).first else {
                    throw Failure(message: "The added clip “\(part.name)” is missing from this project.")
                }
                var audio: [(from: AVAssetTrack, to: AVMutableCompositionTrack, range: CMTimeRange)] = []
                for a in try await asset.loadTracks(withMediaType: .audio) {
                    if let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                        audio.append((a, track, try await a.load(.timeRange)))
                    }
                }
                sources[part.file] = (video, audio, asset)
            }
            let source = sources[part.file]!
            let at = time(t)
            let range = CMTimeRange(start: time(part.start), end: time(part.start + part.length))
            try picture.insertTimeRange(range, of: source.video, at: at)
            for a in source.audio {
                let r = range.intersection(a.range)
                if r.duration > .zero { try a.to.insertTimeRange(r, of: a.from, at: at + (r.start - range.start)) }
            }
            if !part.isClip {
                if let camSource, let camTrack, let camRange {
                    let r = range.intersection(camRange)
                    if r.duration > .zero { try camTrack.insertTimeRange(r, of: camSource, at: at + (r.start - range.start)) }
                }
                let end = part.start + part.length, shift = t - part.start
                let last = end >= rec.duration - 0.01
                func inside(_ s: Double) -> Bool { s >= part.start && (s < end || last) }
                merged.samples += rec.samples.filter { inside($0.t) }.map { var s = $0; s.t += shift; return s }
                merged.clicks += rec.clicks.filter { inside($0.t) }.map { var c = $0; c.t += shift; return c }
                merged.keys? += (rec.keys ?? []).filter { inside($0.t) }.map { var k = $0; k.t += shift; return k }
            }
            t += part.length
        }
        merged.duration = t
        return ProjectMedia(rec: merged, asset: comp, camera: camTrack == nil ? nil : camComp)
    }
}

// MARK: - Adding files

@MainActor
enum ClipImporter {
    struct Added {
        var part: MediaPart
        /// Subtitles of an added Adz Studio recording (from its start), so they stay editable.
        var captions: [CaptionLine] = []
    }

    /// The size added videos are saved at: the recording's shape, at least Full HD, at most 4K.
    static func clipSize(for source: CGSize) -> CGSize {
        let long = max(source.width, source.height, 1)
        let k = min(max(long, 1920), 3840) / long
        return CGSize(width: evenInt(source.width * k), height: evenInt(source.height * k))
    }

    private static func newFile(_ folder: String, ext: String, dir: URL) throws -> (name: String, url: URL) {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true)
        let name = "\(folder)/\(UUID().uuidString).\(ext)"
        return (name, dir.appendingPathComponent(name))
    }

    /// Copies a video (or another recording, with all its edits) into a project, fitted to its picture.
    static func add(_ url: URL, to dir: URL, source: CGSize, onSession: @escaping (AVAssetExportSession) -> Void = { _ in }) async throws -> Added {
        let size = clipSize(for: source)
        let file = try newFile("clips", ext: "mp4", dir: dir)
        do {
            var captions: [CaptionLine] = []
            let name: String
            if url.pathExtension == ProjectStore.ext {
                let edit = try await ProjectExport.run(dir: url, to: file.url, fps: 60, canvas: { _ in size }, change: { e in
                    // Its own background isn't needed: the clip gets this project's look.
                    captions = e.captions.compactMap { c in
                        let a = e.outputTime(forSource: c.start), b = e.outputTime(forSource: c.end)
                        return b - a > 0.1 ? CaptionLine(start: a, end: b, text: c.text) : nil
                    }
                    e.style.padding = 0
                    e.style.cornerRadius = 0
                    e.style.shadow = 0
                    e.style.captionsVisible = false
                }, onSession: onSession)
                name = edit.name
            } else {
                try await fit(url, into: size, to: file.url, onSession: onSession)
                name = url.deletingPathExtension().lastPathComponent
            }
            try Task.checkCancellation()
            let length = try await ProjectMedia.length(of: AVURLAsset(url: file.url)).seconds
            // Whole steps of the timeline's clock, so nothing is off by a frame.
            return Added(part: MediaPart(file: file.name, name: name, start: 0, length: floor(length * 600) / 600), captions: captions)
        } catch {
            try? FileManager.default.removeItem(at: file.url)
            throw error
        }
    }

    /// Saves a video at the recording's shape. If the shapes differ, the edges are filled with a soft blur.
    private static func fit(_ url: URL, into size: CGSize, to out: URL, onSession: @escaping (AVAssetExportSession) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let video = try? await asset.loadTracks(withMediaType: .video).first else {
            throw ProjectMedia.Failure(message: "“\(url.lastPathComponent)” can't be opened. MP4, MOV and M4V videos work.")
        }
        let rate = (try? await video.load(.nominalFrameRate)) ?? 30
        let bounds = CGRect(origin: .zero, size: size)
        let comp = try await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { req in
            let img = req.sourceImage
            let e = img.extent
            func placed(_ k: CGFloat) -> CIImage {
                img.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
                    .concatenating(CGAffineTransform(scaleX: k, y: k))
                    .concatenating(CGAffineTransform(translationX: bounds.midX, y: bounds.midY)), highQualityDownsample: true)
            }
            let fitK = min(size.width / e.width, size.height / e.height), fillK = max(size.width / e.width, size.height / e.height)
            var result = placed(fitK)
            if fillK / fitK > 1.005 {
                let fill = placed(fillK).cropped(to: bounds).clampedToExtent().applyingGaussianBlur(sigma: size.height / 14)
                    .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -1.2])
                result = result.composited(over: fill)
            }
            req.finish(with: result.cropped(to: bounds), context: nil)
        })
        comp.renderSize = size
        comp.frameDuration = CMTime(value: 1, timescale: Int32(min(max(rate.rounded(), 24), 60)))
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let length = try await ProjectMedia.length(of: asset)
        try await Exporter.export(asset: asset, composition: comp, range: CMTimeRange(start: .zero, duration: length), to: out, onSession: onSession)
    }

    /// Copies a sound (or the sound of a video) into a project.
    static func addSound(_ url: URL, to dir: URL, at start: Double) async throws -> SoundClip {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            throw ProjectMedia.Failure(message: "“\(url.lastPathComponent)” has no sound that can be opened. MP3, M4A, WAV and AIFF work.")
        }
        let range = try await track.load(.timeRange)
        guard range.duration.seconds > 0.05 else { throw ProjectMedia.Failure(message: "“\(url.lastPathComponent)” is empty.") }
        let file = try newFile("sounds", ext: url.pathExtension.lowercased(), dir: dir)
        try await Task.detached { try FileManager.default.copyItem(at: url, to: file.url) }.value
        return SoundClip(file: file.name, name: url.deletingPathExtension().lastPathComponent, start: start,
                         length: range.duration.seconds, fileLength: range.duration.seconds)
    }

    static func newVoiceFile(dir: URL) throws -> (name: String, url: URL) { try newFile("sounds", ext: "m4a", dir: dir) }
}

// MARK: - Editor actions

extension EditorModel {
    static func isSound(_ url: URL) -> Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true }

    /// The closest sensible place for a clip: between two slices, at the start or at the end when near one.
    func clipPoint(near t: Double, dropped: Bool = false) -> Double {
        // A drop is aimed by eye, so it snaps from a little further away (about 30 points on screen).
        let reach = dropped ? max(0.15, edit.finalDuration * 30 / max(timelineVisibleWidth * timelineZoom, 1)) : 0.15
        let o = edit.outputTime(forSource: t)
        var best = t, distance = reach
        for s in edit.layout {
            for (at, source) in [(s.outStart, s.piece.start), (s.outEnd, s.piece.end)] where abs(at - o) < distance {
                best = source
                distance = abs(at - o)
            }
        }
        return (best * 600).rounded() / 600
    }

    /// Adds dropped or chosen files: videos and recordings go into the clip row, sounds into the sound row.
    func add(files: [URL], at t: Double? = nil) {
        guard !files.isEmpty, clipTask == nil else { return }
        let place = t ?? playhead.time
        addError = nil
        clipTask = Task { [weak self] in
            guard let self else { return }
            var point: Double? = nil
            do {
                for url in files {
                    if Self.isSound(url) {
                        let sound = try await ClipImporter.addSound(url, to: self.dir, at: place)
                        self.put(sound)
                        continue
                    }
                    self.clipProgress = 0
                    let timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated {
                            if let s = self?.clipSession { self?.clipProgress = Double(s.progress) }
                        }
                    }
                    defer { timer.invalidate(); self.clipSession = nil }
                    let added = try await ClipImporter.add(url, to: self.dir, source: self.sourceSize) { self.clipSession = $0 }
                    let at = point ?? self.clipPoint(near: place, dropped: t != nil)
                    try await self.insert(added, at: at)
                    point = at + added.part.length
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.addError = error.localizedDescription }
            }
            self.clipProgress = nil
            self.clipTask = nil
        }
    }

    func stopAdding() { clipTask?.cancel() }

    func put(_ sound: SoundClip) {
        beginChange()
        edit.sounds.append(sound)
        select(sound: sound.id)
    }

    func select(sound id: UUID) {
        selectedPiece = nil
        selectedZoom = nil
        selectedBlur = nil
        selectedCameraPart = nil
        selectedNote = nil
        selectedSound = id
        inspectorTab = .sound
    }

    func updateSound(_ id: UUID, _ change: (inout SoundClip) -> Void) {
        guard let i = edit.sounds.firstIndex(where: { $0.id == id }) else { return }
        change(&edit.sounds[i])
    }

    func deleteSound(_ id: UUID) {
        beginChange()
        edit.sounds.removeAll { $0.id == id }
        if selectedSound == id { selectedSound = nil }
    }

    func chooseVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = true
        panel.message = "Choose a video to add at the playhead"
        if panel.runModal() == .OK { add(files: panel.urls) }
    }

    func chooseSound() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.message = "Choose music or a voice recording"
        if panel.runModal() == .OK { add(files: panel.urls) }
    }

    // MARK: Voice-over

    /// Plays the video (silently) from the playhead and records the microphone until it is stopped or ends.
    func startVoice() {
        guard voice == nil else { return }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                addError = "Adz Studio isn't allowed to use the microphone. Allow it in System Settings › Privacy & Security › Microphone, then try again."
                return
            }
            do {
                let file = try ClipImporter.newVoiceFile(dir: dir)
                let r = try AVAudioRecorder(url: file.url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000,
                ])
                guard r.record() else { throw ProjectMedia.Failure(message: "The microphone couldn't be started.") }
                if isPlaying { togglePlay() }
                player.isMuted = true
                togglePlay()
                voice = (r, file.name, playhead.time)
                recordingVoice = true
            } catch { addError = error.localizedDescription }
        }
    }

    func stopVoice() {
        guard let v = voice else { return }
        voice = nil
        let length = v.recorder.currentTime
        v.recorder.stop()
        recordingVoice = false
        player.isMuted = false
        if isPlaying { togglePlay() }
        guard length > 0.3 else { v.recorder.deleteRecording(); return }
        let n = edit.sounds.filter(\.isVoice).count + 1
        var s = SoundClip(file: v.file, name: "Voice \(n)", start: v.start, length: length, fileLength: length)
        s.isVoice = true
        put(s)
    }
}

// MARK: - Exporting a project without opening it

@MainActor
enum ProjectExport {
    @discardableResult
    static func run(
        dir: URL, to out: URL, fps: Int32, canvas: (EditState) -> CGSize,
        change: (inout EditState) -> Void = { _ in },
        onSession: @escaping (AVAssetExportSession) -> Void = { _ in }
    ) async throws -> EditState {
        var edit = try ProjectStore.loadEdit(dir: dir)
        let media = try await ProjectMedia.load(dir: dir, edit: edit)
        let rec = media.rec
        if abs(edit.trimEnd - edit.duration) < 0.02 { edit.trimEnd = rec.duration }
        edit.duration = rec.duration
        edit.normalize()
        edit.style.clickEffect = .none
        change(&edit)
        let sprites = SceneBuilder.loadSprites(dir: dir, rec: rec)
        let track = CursorTrack(samples: rec.samples, duration: rec.duration, smoothing: edit.style.cursorSmoothing)
        let assembled = try await Exporter.assemble(
            asset: media.asset, slices: edit.layout, camera: media.camera, sounds: Exporter.placed(edit, dir: dir))
        let scene = RenderScene(rec: rec, edit: edit, sprites: sprites, track: track, canvas: canvas(edit), timeMap: assembled.map)
        let duration = try await assembled.asset.load(.duration)
        let comp = makeVideoComposition(duration: duration, trackID: assembled.trackID, box: SceneBox(scene), fps: fps,
                                        cameraTrackID: assembled.cameraTrackID)
        try await Exporter.export(
            asset: assembled.asset, composition: comp, range: CMTimeRange(start: .zero, duration: duration), to: out,
            audioMix: assembled.sound.mix(edit), onSession: onSession)
        return edit
    }
}

/// Which tracks of an assembled video carry which sound, so volumes can change without rebuilding it.
struct AssembledSound {
    var recording: [CMPersistentTrackID] = []
    var added: [(id: UUID, track: CMPersistentTrackID, start: Double, length: Double)] = []
    var clicks: (track: CMPersistentTrackID, volume: Double)?

    func mix(_ edit: EditState) -> AVAudioMix? {
        var all: [AVAudioMixInputParameters] = []
        func params(_ track: CMPersistentTrackID) -> AVMutableAudioMixInputParameters {
            let p = AVMutableAudioMixInputParameters()
            p.trackID = track
            p.audioTimePitchAlgorithm = .spectral
            return p
        }
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }
        if abs(edit.recordingVolume - 1) > 0.001 {
            for t in recording {
                let p = params(t)
                p.setVolume(Float(edit.recordingVolume), at: .zero)
                all.append(p)
            }
        }
        for a in added {
            guard let s = edit.sounds.first(where: { $0.id == a.id }) else { continue }
            let p = params(a.track), v = Float(s.volume)
            let fi = min(s.fadeIn, a.length / 2), fo = min(s.fadeOut, a.length / 2)
            if fi > 0.01 {
                p.setVolumeRamp(fromStartVolume: 0, toEndVolume: v, timeRange: CMTimeRange(start: time(a.start), end: time(a.start + fi)))
            } else { p.setVolume(v, at: .zero) }
            if fo > 0.01 {
                p.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                                timeRange: CMTimeRange(start: time(a.start + a.length - fo), end: time(a.start + a.length)))
            }
            all.append(p)
        }
        if let clicks {
            let p = params(clicks.track)
            p.setVolume(Float(clicks.volume), at: .zero)
            all.append(p)
        }
        guard !all.isEmpty else { return nil }
        let m = AVMutableAudioMix()
        m.inputParameters = all
        return m
    }
}

struct PlacedSound {
    var id: UUID
    var url: URL
    /// Position in the finished video.
    var at: Double
    var offset: Double
    var length: Double
}

extension Exporter {
    static func placed(_ edit: EditState, dir: URL) -> [PlacedSound] {
        edit.sounds.map {
            PlacedSound(id: $0.id, url: dir.appendingPathComponent($0.file), at: edit.outputTime(forSource: $0.start),
                        offset: $0.offset, length: $0.length)
        }
    }
}
