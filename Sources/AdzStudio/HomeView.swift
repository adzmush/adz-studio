import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

struct HomeView: View {
    @EnvironmentObject var state: AppState
    /// Picking several recordings (to move them to the Trash together).
    @Local private var selecting = false
    @Local private var picked: Set<URL> = []

    var body: some View {
        HStack(spacing: 0) {
            recordPanel
                .frame(width: 380)
                .background(Theme.panel)
            Rectangle().fill(Theme.stroke).frame(width: 1)
            library
        }
        .sheet(isPresented: $state.showRegionPicker) { RegionPicker() }
        .task {
            await state.refreshContent()
            state.refreshProjects()
            await state.openLaunchProjectIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await state.refreshContent() }
        }
    }

    // MARK: Left: new recording

    private var recordPanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 40, height: 40)
                Text("Adz Studio").font(.system(size: 22, weight: .bold))
            }
            .padding(.top, 44)

            Text("New recording").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.dim)

            if !state.hasPermission {
                permissionCard
            } else {
                Picker("", selection: $state.mode) {
                    ForEach(AppState.SourceMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                sourceList

                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $state.microphone) {
                        Label("Record microphone", systemImage: "mic.fill")
                    }
                    Toggle(isOn: $state.systemAudio) {
                        Label("Record computer sound", systemImage: "speaker.wave.2.fill")
                    }
                    Toggle(isOn: $state.recordCamera) {
                        Label("Record camera", systemImage: "person.crop.circle")
                    }
                    Toggle(isOn: $state.recordKeys) {
                        Label("Show keys pressed", systemImage: "command")
                    }
                    .help("Shows shortcuts like ⌘C on the video. Normal typing is never recorded.")
                    if state.recordKeys && !state.keyAccess {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Allow Adz Studio in System Settings › Privacy & Security › Accessibility to see keys pressed.")
                                .font(.system(size: 11)).foregroundStyle(Theme.dim)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Button("Open Settings") {
                                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                                }
                                Button("Check again") { state.keyAccess = AXIsProcessTrusted() }
                            }
                            .controlSize(.small)
                        }
                        .padding(.leading, 22)
                        .frame(maxWidth: 260, alignment: .leading)
                    }
                    if state.recordCamera {
                        Picker("Camera", selection: Binding(
                            get: { state.cameraID ?? state.cameras.first?.id ?? "" },
                            set: { state.cameraID = $0.isEmpty ? nil : $0 })) {
                            if state.cameras.isEmpty { Text("No camera found").tag("") }
                            ForEach(state.cameras) { c in Text(c.name).tag(c.id) }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: 260)
                        .padding(.leading, 22)
                        .onAppear { state.refreshCameras() }
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Button {
                    state.startTapped()
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(.white).frame(width: 10, height: 10)
                        Text("Start recording").font(.system(size: 15, weight: .semibold))
                        // The shortcut for the source picked above, so it's always in sight.
                        KeyCap(text: state.mode.shortcut)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.record))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(state.selectedTarget == nil || state.isStarting)
                .opacity(state.selectedTarget == nil ? 0.5 : 1)
                .help("Start recording (\(state.mode.shortcut) from any app; press it again to stop)")

                Text(state.mode == .area
                     ? "Shows the part of the screen that will be recorded first. Drag it to move it, drag its edges to resize it, or type an exact size. The shortcut on the button works from any app; press it again to stop."
                     : "A 3-second countdown runs first. The shortcut on the button works from any app; press it again to stop. ⌥⌘P pauses and resumes.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Screen recording access needed", systemImage: "lock.shield")
                .font(.system(size: 14, weight: .semibold))
            Text("macOS asks every screen recorder for this. Click the button, switch Adz Studio on in System Settings, then quit and reopen Adz Studio.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            Button("Allow screen recording") { state.requestPermission() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            Button("Quit Adz Studio") { NSApp.terminate(nil) }
                .buttonStyle(.link)
                .font(.system(size: 12))
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.raised))
    }

    private var sourceList: some View {
        ScrollView {
            VStack(spacing: 6) {
                if state.mode == .display || state.mode == .area {
                    ForEach(state.content?.displays ?? [], id: \.displayID) { d in
                        SourceRow(
                            icon: "display", title: state.displayName(d),
                            subtitle: "\(d.width) × \(d.height)",
                            selected: state.displayID == d.displayID
                        ) { state.displayID = d.displayID }
                    }
                } else if state.windows.isEmpty {
                    Text("No open windows found.")
                        .font(.system(size: 12)).foregroundStyle(Theme.dim).padding(.vertical, 20)
                } else {
                    ForEach(state.windows, id: \.windowID) { w in
                        SourceRow(
                            icon: "macwindow", title: w.title ?? "Window",
                            subtitle: w.owningApplication?.applicationName ?? "",
                            selected: state.windowID == w.windowID
                        ) { state.windowID = w.windowID }
                    }
                }
            }
        }
        .frame(maxHeight: 250)
    }

    // MARK: Right: library

    private var library: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text("Your recordings")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                if !state.projects.isEmpty { selectionBar }
            }
            .frame(height: 32)
            .padding(.top, 40)
            if state.projects.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack").font(.system(size: 40)).foregroundStyle(Theme.dim)
                    Text("Nothing here yet").font(.system(size: 15, weight: .semibold))
                    Text("Recordings you make will show up here, ready to edit.")
                        .font(.system(size: 12)).foregroundStyle(Theme.dim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 16)], spacing: 16) {
                        ForEach(state.projects) { p in
                            ProjectCard(project: p, selecting: selecting, isPicked: picked.contains(p.dir))
                                .onTapGesture { cardTapped(p) }
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(selecting && picked.contains(p.dir) ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { cardTapped(p) }
                                .contextMenu {
                                    Button("Open") { Task { await state.open(p.dir) } }
                                    Button("Show in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([p.dir])
                                    }
                                    Divider()
                                    Button("Move to Trash", role: .destructive) { state.trash(p) }
                                }
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: state.projects.map(\.dir)) { _, dirs in
            // Forget picks for recordings that are gone.
            picked = picked.intersection(dirs)
        }
    }

    /// In Select mode (or with ⌘ held) a click ticks the recording instead of opening it.
    private func cardTapped(_ p: ProjectSummary) {
        if selecting || NSEvent.modifierFlags.contains(.command) {
            selecting = true
            if picked.contains(p.dir) { picked.remove(p.dir) } else { picked.insert(p.dir) }
        } else {
            Task { await state.open(p.dir) }
        }
    }

    /// "Select" to start picking; while picking: how many, Select all, Move to Trash, Done.
    @ViewBuilder private var selectionBar: some View {
        if selecting {
            let all = Set(state.projects.map(\.dir))
            Text(picked.isEmpty ? "Click recordings to select them" : "\(picked.count) selected")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.dim)
            Button(picked == all ? "Deselect all" : "Select all") {
                picked = picked == all ? [] : all
            }
            .buttonStyle(SoftButtonStyle())
            Button(role: .destructive) {
                let chosen = state.projects.filter { picked.contains($0.dir) }
                if state.trash(chosen) {
                    picked = []
                    selecting = false
                }
            } label: {
                Label(picked.isEmpty ? "Move to Trash" : "Move \(picked.count) to Trash", systemImage: "trash")
            }
            .buttonStyle(SoftButtonStyle())
            .disabled(picked.isEmpty)
            Button("Done") {
                picked = []
                selecting = false
            }
            .buttonStyle(SoftButtonStyle())
            .keyboardShortcut(.cancelAction)
        } else {
            Button {
                selecting = true
            } label: {
                Label("Select", systemImage: "checkmark.circle")
            }
            .buttonStyle(SoftButtonStyle())
            .help("Pick several recordings to move them to the Trash together (or ⌘-click a recording)")
        }
    }
}

struct SourceRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22).foregroundStyle(selected ? .white : Theme.dim)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.dim).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Theme.accent.opacity(0.18) : Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Theme.accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ProjectCard: View {
    let project: ProjectSummary
    var selecting = false
    var isPicked = false
    @Local private var thumb: NSImage?
    @Local private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Theme.raised
                if let thumb {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "film").font(.system(size: 26)).foregroundStyle(Theme.dim)
                }
            }
            .frame(height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) {
                Text(formatTime(project.duration, tenths: false))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Capsule().fill(.black.opacity(0.65)))
                    .padding(8)
            }
            .overlay(alignment: .topLeading) {
                if selecting {
                    // Tick circle: filled when picked.
                    ZStack {
                        Circle().fill(isPicked ? AnyShapeStyle(Theme.brandGradient) : AnyShapeStyle(Color.black.opacity(0.45)))
                        Circle().strokeBorder(Color.white, lineWidth: 2)
                        if isPicked {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy)).foregroundStyle(.white)
                        }
                    }
                    .frame(width: 24, height: 24)
                    .padding(8)
                }
            }
            .opacity(selecting && !isPicked ? 0.75 : 1)
            Text(project.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(project.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.system(size: 11)).foregroundStyle(Theme.dim)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14).fill(isPicked ? Theme.accent.opacity(0.14) : (hovering ? Theme.raised : Theme.panel)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(isPicked ? Theme.accent : Theme.stroke, lineWidth: isPicked ? 2 : 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .task(id: project.dir) { thumb = await Self.loadThumb(project) }
    }

    static func loadThumb(_ p: ProjectSummary) async -> NSImage? {
        let url = ProjectStore.thumbURL(p.dir)
        if let img = NSImage(contentsOf: url) { return img }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: ProjectStore.movieURL(p.dir)))
        gen.maximumSize = CGSize(width: 640, height: 640)
        gen.appliesPreferredTrackTransform = true
        let t = CMTime(seconds: min(1, p.duration / 2), preferredTimescale: 600)
        guard let (cg, _) = try? await gen.image(at: t) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        try? rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])?.write(to: url)
        return NSImage(cgImage: cg, size: .zero)
    }
}

// MARK: - Size prompt

/// Asked before a screen recording starts: which shape or size to record.
struct RegionPicker: View {
    @EnvironmentObject var state: AppState
    @Local private var customWidth = "1280"
    @Local private var customHeight = "720"

    var body: some View {
        let display = state.selectedDisplaySize
        VStack(alignment: .leading, spacing: 18) {
            Text("What size do you want to record?").font(.system(size: 17, weight: .bold))
            Text("Your screen is \(Int(display.width)) × \(Int(display.height)). After you pick, the area appears on your screen: drag it to move it, drag its edges or corners to resize it, or draw a new one, then press Start recording.")
                .font(.system(size: 12)).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)

            if !state.regionHistory.isEmpty {
                group("Recently used — same size and place as before") {
                    ForEach(state.regionHistory) { choice in option(choice, display: display) }
                    Button("Clear") { state.clearRegionHistory() }
                        .buttonStyle(.link).font(.system(size: 11))
                }
            }
            group("Shape") {
                option(.full, display: display)
                ForEach(RegionChoice.ratios) { choice in option(choice, display: display) }
            }
            group("Any part of the screen") {
                Button {
                    choose(RegionChoice(kind: .area, width: display.width * 0.6, height: display.height * 0.6))
                } label: {
                    Label("Choose area on screen…", systemImage: "rectangle.dashed")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.raised))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.stroke))
                }
                .buttonStyle(.plain)
            }
            group("Exact size") {
                TextField("Width", text: $customWidth).frame(width: 70)
                Text("×").foregroundStyle(Theme.dim)
                TextField("Height", text: $customHeight).frame(width: 70)
                Button("Record this size") {
                    guard let w = Double(customWidth), let h = Double(customHeight), w >= 100, h >= 100 else { return }
                    choose(RegionChoice(kind: .size, width: w, height: h))
                }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
            }
            HStack {
                Spacer()
                Button("Cancel") { state.showRegionPicker = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 560)
        .preferredColorScheme(.dark)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.dim)
            HStack(spacing: 8) { content() }
        }
    }

    private func option(_ choice: RegionChoice, display: CGSize) -> some View {
        let rect = choice.rect(in: display)
        let size = rect?.size ?? display
        return Button {
            choose(choice)
        } label: {
            VStack(spacing: 3) {
                Text(choice.label).font(.system(size: 13, weight: .semibold))
                Text("\(Int(size.width)) × \(Int(size.height))").font(.system(size: 10)).foregroundStyle(Theme.dim)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.stroke))
        }
        .buttonStyle(.plain)
    }

    private func choose(_ choice: RegionChoice) {
        state.showRegionPicker = false
        Task {
            // Let the sheet close before the window is hidden for the countdown.
            try? await Task.sleep(nanoseconds: 350_000_000)
            if choice.kind == .full {
                await state.startRecording(region: choice)
            } else {
                // Show the area on screen so it can be moved and resized first.
                state.adjustArea(startingFrom: choice)
            }
        }
    }
}
