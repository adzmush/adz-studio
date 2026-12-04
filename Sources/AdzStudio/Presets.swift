import AppKit
import Foundation

/// A named set of look settings (background, padding, corners, shadow, pointer…).
struct StylePreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var style: StyleSettings
}

enum PresetStore {
    private static let presetsKey = "stylePresets"
    private static let defaultKey = "defaultStyle"

    static var presets: [StylePreset] {
        get {
            guard let data = UserDefaults.standard.data(forKey: presetsKey) else { return [] }
            return (try? JSONDecoder().decode([StylePreset].self, from: data)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: presetsKey) }
    }

    /// The look every new recording starts with, if one was chosen.
    static var defaultStyle: StyleSettings? {
        get {
            guard let data = UserDefaults.standard.data(forKey: defaultKey) else { return nil }
            return try? JSONDecoder().decode(StyleSettings.self, from: data)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: defaultKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultKey)
            }
        }
    }

    /// The look of the recording edited most recently.
    static var lastStyle: StyleSettings? {
        get {
            guard let data = UserDefaults.standard.data(forKey: "lastStyle") else { return nil }
            return try? JSONDecoder().decode(StyleSettings.self, from: data)
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "lastStyle") }
    }

    static func save(name: String, style: StyleSettings) {
        var all = presets
        if let i = all.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            all[i].style = style
        } else {
            all.append(StylePreset(name: name, style: style))
        }
        presets = all
    }

    static func delete(_ preset: StylePreset) {
        presets = presets.filter { $0.id != preset.id }
    }

    /// Asks for a preset name. Returns nil if cancelled.
    @MainActor
    static func askName(suggested: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Save preset"
        alert.informativeText = "Saves the current background, padding, corners, shadow, shape and pointer settings."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = suggested
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

// MARK: - What part of the screen to record

struct RegionChoice: Codable, Equatable, Identifiable {
    /// `area` is an exact rectangle the user placed on the screen.
    enum Kind: String, Codable { case full, ratio, size, area }
    var kind: Kind
    var width: Double = 0
    var height: Double = 0
    var x: Double?
    var y: Double?

    var id: String { "\(kind.rawValue)-\(width)-\(height)-\(x ?? -1)-\(y ?? -1)" }

    static let full = RegionChoice(kind: .full)
    static let ratios: [RegionChoice] = [
        RegionChoice(kind: .ratio, width: 16, height: 9),
        RegionChoice(kind: .ratio, width: 4, height: 3),
        RegionChoice(kind: .ratio, width: 1, height: 1),
        RegionChoice(kind: .ratio, width: 9, height: 16),
    ]

    var label: String {
        switch kind {
        case .full: return "Full screen"
        case .ratio: return "\(Int(width)):\(Int(height))"
        case .size: return "\(Int(width)) × \(Int(height))"
        case .area: return "Area \(Int(width)) × \(Int(height))"
        }
    }

    /// The part of a display (given in points) to record, centred; nil means all of it.
    func rect(in display: CGSize) -> CGRect? {
        var w = display.width, h = display.height
        switch kind {
        case .full:
            return nil
        case .ratio:
            let r = width / max(height, 0.01)
            w = min(display.width, display.height * r)
            h = w / r
        case .size, .area:
            w = min(width, display.width)
            h = min(height, display.height)
        }
        w = (w / 2).rounded(.down) * 2
        h = (h / 2).rounded(.down) * 2
        guard w >= 100, h >= 100 else { return nil }
        if w >= display.width - 1 && h >= display.height - 1 { return nil }
        if kind == .area, let x, let y {
            return CGRect(
                x: min(max(x, 0), display.width - w).rounded(), y: min(max(y, 0), display.height - h).rounded(),
                width: w, height: h)
        }
        return CGRect(
            x: ((display.width - w) / 2).rounded(), y: ((display.height - h) / 2).rounded(), width: w, height: h)
    }
}

enum RegionHistory {
    private static let key = "regionHistory"

    static var items: [RegionChoice] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RegionChoice].self, from: data)) ?? []
    }

    static func remember(_ choice: RegionChoice) {
        var all = items.filter { $0 != choice }
        all.insert(choice, at: 0)
        UserDefaults.standard.set(try? JSONEncoder().encode(Array(all.prefix(8))), forKey: key)
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}
