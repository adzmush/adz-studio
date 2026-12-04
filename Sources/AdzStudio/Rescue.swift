import AVFoundation
import Foundation

/// Rebuilds a recording whose movie was never finished (the app stopped while recording, so the
/// file holds the frames but not the index that says what they are and when they play).
///
/// The frames are read one by one from the file. The missing details (frame size and encoder
/// settings) come from another recording made by this app at the same size. Exact frame times
/// are gone, so they are worked out from the keyframes: this app's encoder starts a new keyframe
/// at least once a second, so each keyframe group is about a second long, and quiet stretches
/// (few frames) share out the rest of the recording's real length. The cursor was kept in memory
/// and is lost, so the rescued project has none.
enum RecordingRescue {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// One picture: its encoded bytes (length-prefixed units, as stored) and whether it is a keyframe.
    private struct Picture {
        var bytes = Data()
        var key = false
        var hasSlice = false
    }

    static func rescue(broken: URL, reference: URL, out: URL, seconds: Double) async throws -> Int {
        let data = try Data(contentsOf: broken, options: .alwaysMapped)
        guard let mdat = findMediaData(data) else { throw Failure(message: "No video data found in the file.") }
        let pictures = splitPictures(data, from: mdat)
        guard let first = pictures.firstIndex(where: \.key) else { throw Failure(message: "No keyframe found.") }
        let usable = Array(pictures[first...])

        // Frame size and encoder settings from the reference recording.
        let refAsset = AVURLAsset(url: reference)
        guard let refTrack = try await refAsset.loadTracks(withMediaType: .video).first,
              let format = try await refTrack.load(.formatDescriptions).first else {
            throw Failure(message: "The reference recording has no video.")
        }
        let size = try await refTrack.load(.naturalSize)
        let times = frameTimes(usable, total: seconds)

        try FileManager.default.createDirectory(at: out.appendingPathComponent("cursors"), withIntermediateDirectories: true)
        let movieURL = ProjectStore.movieURL(out)
        try? FileManager.default.removeItem(at: movieURL)
        let writer = try AVAssetWriter(outputURL: movieURL, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else { throw Failure(message: writer.error?.localizedDescription ?? "Could not write.") }
        writer.startSession(atSourceTime: .zero)

        let scale: CMTimeScale = 600
        for (i, p) in usable.enumerated() {
            let pts = CMTime(seconds: times[i], preferredTimescale: scale)
            let next = i + 1 < usable.count ? times[i + 1] : seconds
            let dur = CMTime(seconds: max(next - times[i], 1.0 / 60), preferredTimescale: scale)
            guard let sample = makeSample(p, format: format, pts: pts, duration: dur) else { continue }
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            if !input.append(sample) { throw Failure(message: writer.error?.localizedDescription ?? "Could not add a frame.") }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: scale))
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure(message: writer.error?.localizedDescription ?? "Could not finish.") }

        // Project files, as a normal recording would have (without cursor data).
        let pixelScale = (try? ProjectStore.loadRecording(dir: reference.deletingLastPathComponent()).pixelScale) ?? 2
        let created = (try? FileManager.default.attributesOfItem(atPath: broken.path)[.creationDate] as? Date) ?? Date()
        let rec = RecordingInfo(
            createdAt: created, sourceWidth: Int(size.width), sourceHeight: Int(size.height),
            pixelScale: pixelScale, duration: seconds, samples: [], clicks: [], cursors: [])
        var edit = EditState(
            name: ProjectStore.defaultName(for: created) + " (rescued)", createdAt: created,
            duration: seconds, trimEnd: seconds)
        if var style = PresetStore.defaultStyle ?? PresetStore.lastStyle {
            style.clickEffect = .none
            style.clickSound = .none
            style.setCrop(CGRect(x: 0, y: 0, width: 1, height: 1))   // crop belongs to one recording
            edit.style = style
        }
        try ProjectStore.saveRecording(rec, dir: out)
        try ProjectStore.saveEdit(edit, dir: out)
        return usable.count
    }

    /// Where the media data starts and ends inside the file.
    private static func findMediaData(_ d: Data) -> Range<Int>? {
        var pos = 0
        while pos + 8 <= d.count {
            var size = Int(d.readUInt32(pos))
            let type = String(bytes: d[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""
            var header = 8
            if size == 1, pos + 16 <= d.count { size = Int(d.readUInt64(pos + 8)); header = 16 }
            if size == 0 { size = d.count - pos }                      // runs to the end: never finished
            if type == "mdat" { return (pos + header)..<min(pos + size, d.count) }
            guard size >= 8 else { return nil }
            pos += size
        }
        return nil
    }

    /// Cuts the data into pictures. Each unit is a 4-byte length then the unit itself; a picture
    /// starts at an info unit (SEI) or at the first slice of a new frame.
    private static func splitPictures(_ d: Data, from range: Range<Int>) -> [Picture] {
        var out: [Picture] = []
        var cur = Picture()
        var pos = range.lowerBound
        while pos + 6 <= range.upperBound {
            let len = Int(d.readUInt32(pos))
            guard len >= 2, pos + 4 + len <= range.upperBound else { break }   // cut off mid-write
            let type = (d[pos + 4] >> 1) & 0x3F
            let isSlice = type < 32
            let firstSlice = isSlice && (d[pos + 6] & 0x80) != 0
            let startsNew = (type == 39 && cur.hasSlice) || (firstSlice && cur.hasSlice)
            if startsNew { out.append(cur); cur = Picture() }
            cur.bytes.append(d[pos..<(pos + 4 + len)])
            if isSlice {
                cur.hasSlice = true
                if (16...21).contains(type) { cur.key = true }
            }
            pos += 4 + len
        }
        if cur.hasSlice { out.append(cur) }
        return out
    }

    /// Start time of each picture, spreading them over `total` seconds (see the type's note).
    private static func frameTimes(_ pics: [Picture], total: Double) -> [Double] {
        var groups: [Int] = []                                   // pictures per keyframe group
        for p in pics { if p.key || groups.isEmpty { groups.append(0) }; groups[groups.count - 1] += 1 }
        let base = groups.map { max(Double($0) / 60, 1.0) }
        let weights = groups.map { 1 - min(Double($0), 60) / 60 }
        let extra = max(0, total - base.reduce(0, +))
        let wSum = weights.reduce(0, +)
        var lengths = base.enumerated().map { i, b in
            b + (wSum > 0 ? extra * weights[i] / wSum : extra / Double(base.count))
        }
        // Never longer than the recording.
        let sum = lengths.reduce(0, +)
        if sum > total { lengths = lengths.map { $0 * total / sum } }
        var times: [Double] = []
        var start = 0.0
        for (g, n) in groups.enumerated() {
            for k in 0..<n { times.append(start + lengths[g] * Double(k) / Double(n)) }
            start += lengths[g]
        }
        return times
    }

    private static func makeSample(_ p: Picture, format: CMFormatDescription, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let n = p.bytes.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let ok = p.bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
        }
        guard ok == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: pts)
        var size = n
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if !p.key, let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let a = atts.first {
            a[kCMSampleAttachmentKey_NotSync] = true
        }
        return sample
    }

    /// `--rescue <broken recording.mov> <reference recording.mov> <new project folder> <seconds>`
    static func runCLI(args: [String], at i: Int) {
        let broken = URL(fileURLWithPath: args[i + 1]), ref = URL(fileURLWithPath: args[i + 2])
        let out = URL(fileURLWithPath: args[i + 3]), secs = Double(args[i + 4]) ?? 60
        let sem = DispatchSemaphore(value: 0)
        Task {
            do {
                let n = try await rescue(broken: broken, reference: ref, out: out, seconds: secs)
                print("RESCUED \(n) frames, \(secs)s -> \(out.path)")
            } catch {
                print("FAILED \(error.localizedDescription)")
            }
            sem.signal()
        }
        sem.wait()
    }
}

private extension Data {
    func readUInt32(_ at: Int) -> UInt32 {
        (UInt32(self[at]) << 24) | (UInt32(self[at + 1]) << 16) | (UInt32(self[at + 2]) << 8) | UInt32(self[at + 3])
    }
    func readUInt64(_ at: Int) -> UInt64 { (UInt64(readUInt32(at)) << 32) | UInt64(readUInt32(at + 4)) }
}
