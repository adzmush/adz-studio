import AppKit
import AVFoundation
import SwiftUI

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--selftest"), args.count > i + 1 {
            SelfTest.run(outDir: URL(fileURLWithPath: args[i + 1]))
        } else if let i = args.firstIndex(of: "--track-blurs"), args.count > i + 1 {
            // Testing aid: follows the movement of every blur in a project and saves it.
            let dir = URL(fileURLWithPath: args[i + 1])
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    var edit = try ProjectStore.loadEdit(dir: dir)
                    for k in edit.blurs.indices {
                        edit.blurs[k].track = try await BlurTracker.track(asset: AVURLAsset(url: ProjectStore.movieURL(dir)), region: edit.blurs[k]) { _ in }
                        let kk = edit.blurs[k].track
                        print("blur \(k): \(kk.count) positions, from (\(String(format: "%.3f", kk.first?.x ?? 0)), \(String(format: "%.3f", kk.first?.y ?? 0))) to (\(String(format: "%.3f", kk.last?.x ?? 0)), \(String(format: "%.3f", kk.last?.y ?? 0)))")
                    }
                    try ProjectStore.saveEdit(edit, dir: dir)
                } catch { print("FAILED \(error.localizedDescription)") }
                sem.signal()
            }
            sem.wait()
        } else if let i = args.firstIndex(of: "--find-pauses"), args.count > i + 1 {
            // Testing aid: lists the pauses that "Remove pauses" would cut.
            let dir = URL(fileURLWithPath: args[i + 1])
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    let rec = try ProjectStore.loadRecording(dir: dir)
                    let found = try await PauseFinder.find(asset: AVURLAsset(url: ProjectStore.movieURL(dir)), rec: rec) { _ in }
                    for (a, b) in found { print(String(format: "pause %.2f – %.2f (%.2f s)", a, b, b - a)) }
                    print("PAUSES \(found.count)")
                } catch { print("FAILED \(error.localizedDescription)") }
                sem.signal()
            }
            sem.wait()
            exit(0)
        } else if let i = args.firstIndex(of: "--blur-layer"), args.count > i + 1 {
            BlurLayer.runCLI(args: args, at: i)
        } else if let i = args.firstIndex(of: "--cursor-layer"), args.count > i + 1 {
            CursorLayer.runCLI(args: args, at: i)
        } else if let i = args.firstIndex(of: "--rescue"), args.count > i + 4 {
            RecordingRescue.runCLI(args: args, at: i)
        } else if let i = args.firstIndex(of: "--export"), args.count > i + 2 {
            ExportCLI.run(args: args, at: i)
        } else if let i = args.firstIndex(of: "--add-clip"), args.count > i + 3 {
            // Testing aid: --add-clip <project> <video, sound or other project> <seconds>
            let dir = URL(fileURLWithPath: args[i + 1]), file = URL(fileURLWithPath: args[i + 2]), at = Double(args[i + 3]) ?? 0
            _ = NSApplication.shared
            Task { @MainActor in
                do {
                    var edit = try ProjectStore.loadEdit(dir: dir)
                    let media = try await ProjectMedia.load(dir: dir, edit: edit)
                    edit.duration = media.rec.duration
                    edit.trimEnd = edit.duration
                    if ["mp3", "m4a", "wav", "aiff"].contains(file.pathExtension) {
                        edit.sounds.append(try await ClipImporter.addSound(file, to: dir, at: at))
                    } else {
                        let a = try await ClipImporter.add(file, to: dir, source: CGSize(width: media.rec.sourceWidth, height: media.rec.sourceHeight))
                        edit.insert(a.part, at: at)
                        print("ADDED \(a.part.name) \(a.part.length)s")
                    }
                    try ProjectStore.saveEdit(edit, dir: dir)
                    exit(0)
                } catch { print("FAILED \(error.localizedDescription)"); exit(1) }
            }
            RunLoop.main.run()
        } else if let i = args.firstIndex(of: "--transcribe"), args.count > i + 3 {
            // Testing aid: --transcribe <video> <out.txt> <language>
            let movie = URL(fileURLWithPath: args[i + 1]), out = URL(fileURLWithPath: args[i + 2]), lang = args[i + 3]
            Task.detached {
                var text = ""
                do {
                    for c in try await CaptionMaker.make(asset: AVURLAsset(url: movie), language: lang, progress: { _ in }) {
                        text += String(format: "%5.1f  ", c.start) + c.text + "\n"
                    }
                } catch { text = "FAILED \(error.localizedDescription)" }
                try? text.write(to: out, atomically: true, encoding: .utf8)
                exit(0)
            }
            RunLoop.main.run()
        } else if let i = args.firstIndex(of: "--classify-cursors"), args.count > i + 1 {
            // Testing aid: says which shape (arrow, hand, text) each recorded pointer picture is.
            _ = NSApplication.shared
            CursorShapes.debug = ProcessInfo.processInfo.environment["ADZ_DEBUG"] != nil
            for path in args[(i + 1)...] {
                print(CursorShapes.classify(fileAt: URL(fileURLWithPath: path)).rawValue, path)
            }
        } else if let i = args.firstIndex(of: "--cursor-sheet"), args.count > i + 1 {
            // Testing aid: every drawn cursor style in every variant, on a light grey sheet.
            _ = NSApplication.shared
            // Rows: each drawn style as an arrow, a hand and a text cursor.
            let styles: [(CursorStyle, CursorKind)] = CursorStyle.allCases.filter { $0 != .system }
                .flatMap { st in CursorKind.allCases.map { (st, $0) } }
            // Columns: the four variants, picked colours (one half see-through), then picked fill + stroke.
            let looks: [(CursorVariant, String, String)] = CursorVariant.allCases.map { ($0, "", "") }
                + [(.light, "#FF453A", ""), (.light, "#FFD60A", ""), (.light, "#30D158", ""), (.light, "#111111", ""),
                   (.light, "#FF9F0A80", ""), (.light, "#FFD60A", "#7C5CFF"), (.dark, "", "#FF453A")]
            let cellW: CGFloat = 130, cellH: CGFloat = 140
            let size = CGSize(width: cellW * CGFloat(looks.count), height: cellH * CGFloat(styles.count))
            let ctx = Backdrop.makeContext(size)!
            ctx.setFillColor(Backdrop.color(0xE9EAEE))
            ctx.fill(CGRect(origin: .zero, size: size))
            let ci = CIContext()
            for (r, row) in styles.enumerated() {
                for (c, look) in looks.enumerated() {
                    var s = StyleSettings()
                    s.cursorStyle = row.0
                    s.cursorVariant = look.0
                    s.cursorColor = look.1
                    s.cursorStroke = look.2
                    guard let sp = SceneBuilder.styleSprite(for: s, kind: row.1),
                          let cg = ci.createCGImage(sp.image, from: sp.image.extent) else { continue }
                    let w = CGFloat(cg.width) / 4 * 4, h = CGFloat(cg.height) / 4 * 4
                    ctx.draw(cg, in: CGRect(x: CGFloat(c) * cellW + (cellW - w) / 2,
                                            y: size.height - CGFloat(r + 1) * cellH + (cellH - h) / 2, width: w, height: h))
                }
            }
            if let img = ctx.makeImage() {
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: args[i + 1]))
            }
        } else if let i = args.firstIndex(of: "--make-icon"), args.count > i + 1 {
            IconMaker.write(
                to: URL(fileURLWithPath: args[i + 1]),
                logo: args.count > i + 2 ? URL(fileURLWithPath: args[i + 2]) : nil)
        } else {
            AdzStudioApp.main()
        }
    }
}

/// Quitting while recording first stops and saves the recording, so it is never left unfinished.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = AppState.current, state.isRecording else { return .terminateNow }
        Task { @MainActor in
            await state.stopRecording()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct AdzStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()

    var body: some Scene {
        Window("Adz Studio", id: "main") {
            RootView()
                .environmentObject(state)
                .frame(minWidth: 1100, minHeight: 720)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            switch state.phase {
            case .home:
                HomeView()
            case .recording:
                StatusView(title: "Recording…", detail: "Use the Stop button at the bottom of your screen.")
            case .processing:
                StatusView(title: "Finishing your recording…", detail: nil)
            case .editor(let model):
                EditorView(model: model)
            }
        }
        .ignoresSafeArea()
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { state.errorMessage != nil }, set: { if !$0 { state.errorMessage = nil } })
        ) {
            Button("OK") { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
    }
}

struct StatusView: View {
    let title: String
    let detail: String?

    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(title).font(.system(size: 17, weight: .semibold))
            if let detail { Text(detail).foregroundStyle(Theme.dim) }
        }
    }
}

enum Theme {
    static let bg = Color(hex: 0x0F1012)
    static let panel = Color(hex: 0x17181C)
    static let raised = Color(hex: 0x202228)
    static let stroke = Color.white.opacity(0.08)
    /// The brand colours from the logo: golden yellow, orange and hot pink.
    static let accent = Color(hex: 0xFF3D9A)
    static let brandYellow = Color(hex: 0xFFB400)
    static let brandOrange = Color(hex: 0xFF8B42)
    static let brandPink = Color(hex: 0xFF33A5)
    /// The logo's orange-to-pink sweep, for the most visible controls.
    static let brandGradient = LinearGradient(colors: [Color(hex: 0xFF8B42), Color(hex: 0xFF3D9A)],
                                              startPoint: .leading, endPoint: .trailing)
    static let record = Color(hex: 0xFF4D6D)
    static let dim = Color.white.opacity(0.55)
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let (r, g, b) = rgbComponents(hex)
        self.init(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: alpha)
    }
}

/// Stand-in for SwiftUI's `@State`, which needs a compiler plugin that only ships with full Xcode.
@propertyWrapper
struct Local<Value>: DynamicProperty {
    private var storage: SwiftUI.State<Value>

    init(wrappedValue: Value) {
        storage = SwiftUI.State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
