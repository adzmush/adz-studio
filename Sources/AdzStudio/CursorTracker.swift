import AppKit
import CoreGraphics
import QuartzCore

struct CapturedCursor {
    let id: Int
    let png: Data
    let hotX: Double
    let hotY: Double
    let width: Double
    let height: Double
}

/// Samples the pointer position, button state and cursor shape while recording.
/// Runs on the main thread. Timestamps use the host clock (same clock as the
/// capture stream's presentation timestamps).
final class CursorTracker {
    struct RawSample {
        var host: Double
        var x: Double
        var y: Double
        var c: Int
    }

    private(set) var samples: [RawSample] = []
    private(set) var clicks: [RawSample] = []
    private(set) var cursors: [CapturedCursor] = []
    /// Keyboard shortcuts pressed (host time and how they read, e.g. "⌘ C").
    private(set) var keys: [(host: Double, label: String)] = []
    private(set) var keysOn = false
    private var keyMonitor: Any?

    private var timer: DispatchSourceTimer?
    private var rect: CGRect = .zero
    private var windowID: CGWindowID?
    private var tick = 0
    private var wasDown = false
    private var currentCursor = 0
    private var cursorKeys: [UInt64: Int] = [:]
    private var lastEmitted: RawSample?
    private var skipped: RawSample?

    func start(rect: CGRect, windowID: CGWindowID?, keys: Bool = false) {
        self.rect = rect
        self.windowID = windowID
        samples.removeAll()
        clicks.removeAll()
        self.keys.removeAll()
        keysOn = keys
        if keys {
            // Seeing keys pressed in other apps needs the Accessibility permission; without it this
            // simply records nothing.
            keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let label = Self.shortcutLabel(e) else { return }
                let now = CACurrentMediaTime()
                // A held key repeats; show it once.
                if e.isARepeat, let last = self?.keys.last, last.label == label, now - last.host < 1 { return }
                self?.keys.append((now, label))
            }
        }
        captureCursorShape()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let s = skipped { samples.append(s) }
        skipped = nil
    }

    private func sample() {
        tick += 1
        let now = CACurrentMediaTime()
        if let id = windowID, tick % 12 == 0 { refreshWindowRect(id) }
        if tick % 5 == 0 { captureCursorShape() }
        guard rect.width > 0, rect.height > 0,
              let loc = CGEvent(source: nil)?.location else { return }
        let s = RawSample(
            host: now,
            x: Double((loc.x - rect.minX) / rect.width),
            y: Double((loc.y - rect.minY) / rect.height),
            c: currentCursor)

        let down = CGEventSource.buttonState(.combinedSessionState, button: .left)
        if down && !wasDown { clicks.append(s) }
        wasDown = down

        // Skip repeats while the pointer is still, but keep the last still
        // sample so interpolation doesn't drift across the gap.
        if let last = lastEmitted, last.x == s.x, last.y == s.y, last.c == s.c, now - last.host < 0.25 {
            skipped = s
            return
        }
        if let sk = skipped { samples.append(sk) }
        skipped = nil
        samples.append(s)
        lastEmitted = s
    }

    /// How a shortcut reads ("⌥ ⌘ K", "Esc", "⇧ ↩"), or nil for normal typing, which is never kept.
    static func shortcutLabel(_ e: NSEvent) -> String? {
        let mods = e.modifierFlags.intersection([.control, .option, .shift, .command])
        let special: [UInt16: String] = [
            36: "↩", 76: "↩", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        let strong = !mods.intersection([.control, .option, .command]).isEmpty
        let key: String
        if let name = special[e.keyCode] {
            // Plain Space, Return, Tab and Delete are part of typing; arrows, Esc and F-keys are not.
            if !strong && [36, 76, 48, 49, 51, 117].contains(Int(e.keyCode)) { return nil }
            key = name
        } else {
            guard strong, let ch = e.charactersIgnoringModifiers, !ch.isEmpty else { return nil }
            key = ch.uppercased()
        }
        var parts: [String] = []
        if mods.contains(.control) { parts.append("⌃") }
        if mods.contains(.option) { parts.append("⌥") }
        if mods.contains(.shift) { parts.append("⇧") }
        if mods.contains(.command) { parts.append("⌘") }
        parts.append(key)
        return parts.joined(separator: " ")
    }

    private func refreshWindowRect(_ id: CGWindowID) {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              r.width > 0, r.height > 0 else { return }
        rect = r
    }

    private func captureCursorShape() {
        var cursor = NSCursor.currentSystem ?? NSCursor.arrow
        if cursor.image.size.width < 1 { cursor = NSCursor.arrow }
        guard let tiff = cursor.image.tiffRepresentation else { return }
        var h: UInt64 = 1469598103934665603
        tiff.withUnsafeBytes { buf in
            for b in buf { h = (h ^ UInt64(b)) &* 1099511628211 }
        }
        h ^= UInt64(bitPattern: Int64(cursor.hotSpot.x * 31 + cursor.hotSpot.y * 977))
        if let id = cursorKeys[h] {
            currentCursor = id
            return
        }
        let id = cursors.count
        guard let captured = Self.render(cursor: cursor, id: id) else { return }
        cursors.append(captured)
        cursorKeys[h] = id
        currentCursor = id
    }

    /// Renders a cursor into a 4x PNG so it stays sharp when enlarged.
    static func render(cursor: NSCursor, id: Int) -> CapturedCursor? {
        let image = cursor.image
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = 4
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * scale,
            pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current = ctx
        ctx?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return CapturedCursor(
            id: id, png: png,
            hotX: Double(cursor.hotSpot.x / size.width),
            hotY: Double(cursor.hotSpot.y / size.height),
            width: Double(size.width), height: Double(size.height))
    }
}
