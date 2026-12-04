import AppKit
import ImageIO

/// Wallpapers that come with macOS, and pictures the user has added.
enum BackgroundLibrary {
    /// Full-size wallpapers shipped with macOS on this Mac.
    static let wallpapers: [URL] = {
        let dir = URL(fileURLWithPath: "/System/Library/Desktop Pictures", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items
            .filter { ["heic", "jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }()

    /// Where uploaded pictures are kept, so projects keep working if the original is moved.
    static var uploadsDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Adz Studio/Backgrounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func uploads() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: uploadsDir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return items
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return a > b
            }
    }

    /// Asks for a picture and copies it into the library. Returns the copy.
    @MainActor
    static func chooseAndAdd() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a picture to use as the background"
        guard panel.runModal() == .OK, let src = panel.url else { return nil }
        let dest = uploadsDir.appendingPathComponent(UUID().uuidString + "." + src.pathExtension.lowercased())
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Images

    private static let cache = NSCache<NSString, CGImage>()

    /// A picture scaled down so its longer side is at most `maxSide` pixels.
    static func image(at path: String, maxSide: Int) -> CGImage? {
        let key = "\(path)|\(maxSide)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}
