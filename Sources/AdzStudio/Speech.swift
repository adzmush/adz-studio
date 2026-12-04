import AVFoundation
import CoreImage
import Foundation
import Speech

/// The sound of a recording as plain numbers: mono, 16 000 samples a second.
struct RecordingSound {
    static let rate = 16_000.0
    let samples: [Float]
    var duration: Double { Double(samples.count) / Self.rate }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The audio track that most likely holds the voice: the microphone (one channel) if there is
    /// one, otherwise the computer sound.
    static func voiceTrack(of asset: AVAsset) async -> AVAssetTrack? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        for t in tracks {
            if let descs = try? await t.load(.formatDescriptions), let d = descs.first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee, asbd.mChannelsPerFrame == 1 {
                return t
            }
        }
        return tracks.first
    }

    /// The voice of each file in a project (the recording and every added video).
    private static func voiceTracks(of asset: AVAsset) async -> [AVAssetTrack] {
        guard asset is AVComposition, let tracks = try? await asset.loadTracks(withMediaType: .audio) else {
            return await voiceTrack(of: asset).map { [$0] } ?? []
        }
        var groups: [URL: [AVAssetTrack]] = [:]
        for t in tracks {
            let segments = (try? await t.load(.segments)) ?? []
            if let url = segments.compactMap({ ($0 as? AVCompositionTrackSegment)?.sourceURL }).first { groups[url, default: []].append(t) }
        }
        var out: [AVAssetTrack] = []
        for g in groups.values {
            var voice = g[0]
            for t in g {
                if let d = try? await t.load(.formatDescriptions).first,
                   CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee.mChannelsPerFrame == 1 { voice = t; break }
            }
            out.append(voice)
        }
        return out
    }

    static func read(asset: AVAsset) async throws -> RecordingSound {
        let tracks = await voiceTracks(of: asset)
        guard !tracks.isEmpty else { throw Failure(message: "This recording has no sound.") }
        var samples: [Float] = []
        for track in tracks {
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(out)
            guard reader.startReading() else { throw Failure(message: "Couldn't read the sound.") }
            var at = 0
            while let sb = out.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
                // Skip over stretches where this file isn't playing.
                let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                if pts.isFinite, Int(pts * rate) > at + 800 { at = Int(pts * rate) }
                let len = CMBlockBufferGetDataLength(block)
                var chunk = [Float](repeating: 0, count: len / 4)
                chunk.withUnsafeMutableBytes { raw in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: raw.baseAddress!)
                }
                if samples.count < at + chunk.count { samples.append(contentsOf: [Float](repeating: 0, count: at + chunk.count - samples.count)) }
                for i in chunk.indices { samples[at + i] += chunk[i] }
                at += chunk.count
            }
        }
        return RecordingSound(samples: samples)
    }

    /// Loudness in decibels for each `window` seconds.
    func levels(window: Double = 0.05) -> [Float] {
        let n = max(Int(window * Self.rate), 1)
        var out: [Float] = []
        out.reserveCapacity(samples.count / n + 1)
        var i = 0
        while i < samples.count {
            let end = min(i + n, samples.count)
            var sum: Float = 0
            for k in i..<end { sum += samples[k] * samples[k] }
            let rms = sqrt(sum / Float(max(end - i, 1)))
            out.append(20 * log10(max(rms, 1e-6)))
            i = end
        }
        return out
    }

    /// Writes part of the sound to a file the speech recogniser can read.
    func write(from a: Double, to b: Double, url: URL) throws {
        let s = max(Int(a * Self.rate), 0), e = min(Int(b * Self.rate), samples.count)
        guard e > s, let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(e - s)) else {
            throw Failure(message: "Couldn't prepare the sound.")
        }
        buf.frameLength = AVAudioFrameCount(e - s)
        samples.withUnsafeBufferPointer { src in
            buf.floatChannelData![0].update(from: src.baseAddress! + s, count: e - s)
        }
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buf)
    }
}

// MARK: - Captions

enum CaptionMaker {
    struct Word { let text: String; let start: Double; let end: Double }

    static var language: String {
        get {
            if let saved = UserDefaults.standard.string(forKey: "captionLanguage") { return saved }
            let mine = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
            return languages.contains { $0.code == mine } ? mine : "en-US"
        }
        set { UserDefaults.standard.set(newValue, forKey: "captionLanguage") }
    }

    /// Languages the Mac can write captions for, as (code, name), common ones first.
    static var languages: [(code: String, name: String)] {
        let all = SFSpeechRecognizer.supportedLocales().map { $0.identifier.replacingOccurrences(of: "_", with: "-") }
        let named = all.map { ($0, Locale.current.localizedString(forIdentifier: $0) ?? $0) }
        return named.sorted { $0.1 < $1.1 }
    }

    static func authorize() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        if status != .notDetermined { return false }
        return await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
    }

    /// Listens to the recording and returns subtitle lines (recording time).
    static func make(asset: AVAsset, language: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [CaptionLine] {
        guard await authorize() else {
            throw RecordingSound.Failure(message: "Adz Studio isn't allowed to use speech recognition. Allow it in System Settings › Privacy & Security › Speech Recognition, then try again.")
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)), recognizer.isAvailable else {
            throw RecordingSound.Failure(message: "Captions aren't available for this language right now.")
        }
        progress(0.02)
        let sound = try await RecordingSound.read(asset: asset)
        guard sound.duration > 0.3 else { return [] }
        // Listen in pieces of about 50 seconds, cut at the quietest moment so no word is split.
        let levels = sound.levels(window: 0.05)
        var bounds: [Double] = [0]
        while sound.duration - bounds.last! > 58 {
            let a = bounds.last! + 42, b = bounds.last! + 55
            let ia = Int(a / 0.05), ib = min(Int(b / 0.05), levels.count - 1)
            var best = ia
            if ia < ib { for k in ia...ib where levels[k] < levels[best] { best = k } }
            bounds.append(Double(best) * 0.05)
        }
        bounds.append(sound.duration)

        var words: [Word] = []
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("adz-captions-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        for i in 0..<(bounds.count - 1) {
            try Task.checkCancellation()
            let a = bounds[i], b = bounds[i + 1]
            try sound.write(from: a, to: b, url: tmp)
            let request = SFSpeechURLRecognitionRequest(url: tmp)
            request.shouldReportPartialResults = false
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
            let segs = try await recognize(recognizer, request)
            for s in segs {
                let w = s.substring.trimmingCharacters(in: .whitespaces)
                guard !w.isEmpty else { continue }
                words.append(Word(text: w, start: a + s.timestamp, end: a + s.timestamp + max(s.duration, 0.12)))
            }
            progress(0.05 + 0.95 * b / sound.duration)
        }
        return lines(from: words)
    }

    private static func recognize(_ r: SFSpeechRecognizer, _ request: SFSpeechURLRecognitionRequest) async throws -> [SFTranscriptionSegment] {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[SFTranscriptionSegment], Error>) in
                var done = false
                box.task = r.recognitionTask(with: request) { result, error in
                    guard !done else { return }
                    if let result, result.isFinal {
                        done = true
                        c.resume(returning: result.bestTranscription.segments)
                    } else if let error {
                        done = true
                        // "No speech detected" is not a failure: that piece is just quiet.
                        let ns = error as NSError
                        if ns.domain == "kAFAssistantErrorDomain" || ns.code == 1110 || ns.code == 203 {
                            c.resume(returning: [])
                        } else {
                            c.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private final class TaskBox: @unchecked Sendable { var task: SFSpeechRecognitionTask? }

    /// Groups words into short lines that are easy to read.
    static func lines(from words: [Word]) -> [CaptionLine] {
        var out: [CaptionLine] = []
        var cur: [Word] = []
        func flush() {
            guard let f = cur.first, let l = cur.last else { return }
            out.append(CaptionLine(start: f.start, end: l.end + 0.25, text: cur.map(\.text).joined(separator: " ")))
            cur = []
        }
        for w in words {
            if let last = cur.last {
                let chars = cur.map(\.text).joined(separator: " ").count + w.text.count + 1
                let gap = w.start - last.end
                let ended = last.text.hasSuffix(".") || last.text.hasSuffix("?") || last.text.hasSuffix("!")
                if gap > 0.7 || chars > 44 || w.end - cur[0].start > 4 || (ended && chars > 18) { flush() }
            }
            cur.append(w)
        }
        flush()
        // A line of one or two words right after another reads badly: join it to the one before.
        var k = 1
        while k < out.count {
            let words = out[k].text.split(separator: " ").count
            if words <= 2, out[k].start - out[k - 1].end < 0.6, out[k - 1].text.count + out[k].text.count < 60 {
                out[k - 1].text += " " + out[k].text
                out[k - 1].end = out[k].end
                out.remove(at: k)
            } else {
                k += 1
            }
        }
        // Lines never overlap.
        for i in 0..<max(out.count - 1, 0) where out[i].end > out[i + 1].start - 0.02 {
            out[i].end = max(out[i].start + 0.3, out[i + 1].start - 0.02)
        }
        return out
    }
}

// MARK: - Pauses

enum PauseFinder {
    /// Stretches (recording time) where nobody speaks, the pointer is still, nothing is clicked and the
    /// screen doesn't change, at least `minimum` seconds long. Each keeps `keep` seconds at both ends.
    static func find(asset: AVAsset, rec: RecordingInfo, minimum: Double = 1.2, keep: Double = 0.3,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> [(Double, Double)] {
        let step = 0.1
        let n = Int(rec.duration / step) + 1
        var busy = [Bool](repeating: false, count: n)
        func mark(_ a: Double, _ b: Double) {
            let ia = max(Int(a / step), 0), ib = min(Int(b / step), n - 1)
            if ia <= ib { for k in ia...ib { busy[k] = true } }
        }

        // 1. Speech or other sound.
        if let sound = try? await RecordingSound.read(asset: asset), sound.duration > 0.2 {
            let lv = sound.levels(window: step)
            let sorted = lv.sorted()
            let floor = sorted.isEmpty ? -80 : sorted[Int(Double(sorted.count) * 0.15)]
            let threshold = max(floor + 14, -50)
            for (k, v) in lv.enumerated() where v > threshold { mark(Double(k) * step - 0.15, Double(k) * step + step + 0.15) }
        }
        progress(0.3)

        // 2. The pointer moving or clicking.
        let s = rec.samples
        if s.count > 1 {
            for i in 1..<s.count {
                let dx = (s[i].x - s[i - 1].x) * Double(rec.sourceWidth), dy = (s[i].y - s[i - 1].y) * Double(rec.sourceHeight)
                if hypot(dx, dy) > 3 { mark(s[i - 1].t, s[i].t) }
            }
        }
        for c in rec.clicks { mark(c.t - 0.3, c.t + 0.5) }

        // 3. The screen changing (small, grey pictures compared a few times a second).
        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 96, height: 54)
        gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)
        let shotStep = 0.25
        var prev: [UInt8]?
        var t = 0.0
        while t < rec.duration {
            try Task.checkCancellation()
            if let (cg, _) = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)), let px = gray(cg) {
                if let p = prev {
                    var diff = 0
                    for k in 0..<min(p.count, px.count) where abs(Int(p[k]) - Int(px[k])) > 10 { diff += 1 }
                    if Double(diff) / Double(max(px.count, 1)) > 0.004 { mark(t - shotStep - 0.1, t + 0.1) }
                }
                prev = px
            }
            t += shotStep
            progress(0.3 + 0.65 * t / rec.duration)
        }

        // Quiet runs long enough to remove.
        var out: [(Double, Double)] = []
        var k = 0
        while k < n {
            if busy[k] { k += 1; continue }
            var e = k
            while e < n && !busy[e] { e += 1 }
            let a = Double(k) * step, b = min(Double(e) * step, rec.duration)
            if b - a >= minimum { out.append((a + keep, b - keep)) }
            k = e
        }
        progress(1)
        return out
    }

    private static func gray(_ cg: CGImage) -> [UInt8]? {
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }
}
