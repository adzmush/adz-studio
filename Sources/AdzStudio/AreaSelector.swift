import AppKit

/// Shows the recording area directly on the screen before recording starts: the area is lit,
/// everything else dimmed, and a small panel inside it gives exact size, position, shape and
/// saved sizes. Coordinates are the display's own, in points, measured from its top-left.
@MainActor
final class AreaSelector {
    private var panel: NSPanel?
    /// The area as it was when the panel last closed (recorded or cancelled), so it opens there next time.
    private(set) var lastSelection: CGRect?
    /// For tests.
    var view: AreaSelectionView? { panel?.contentView as? AreaSelectionView }

    /// `ratio` is width ÷ height to keep while resizing, or nil for any shape.
    func show(on screen: NSScreen, initial: CGRect, ratio: CGFloat?, onDone: @escaping (CGRect?) -> Void) {
        close()
        let p = SelectorPanel(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = AreaSelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
        // Keep "Largest" below the menu bar.
        view.topInset = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        view.setRatio(ratio, adjust: false)
        view.selection = initial
        view.onDone = { [weak self] rect in
            self?.close()
            onDone(rect)
        }
        p.contentView = view
        p.setFrame(screen.frame, display: true)
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        panel = p
    }

    func close() {
        if let v = view { lastSelection = v.selection }
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class SelectorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Sizes the user saved in the area panel's "Saved" menu.
enum SavedAreaSizes {
    private static let key = "savedAreaSizes"

    static var all: [CGSize] {
        let raw = UserDefaults.standard.array(forKey: key) as? [[Double]] ?? []
        return raw.compactMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil }
    }

    static func add(_ size: CGSize) {
        var list = all.filter { abs($0.width - size.width) > 0.5 || abs($0.height - size.height) > 0.5 }
        list.insert(size, at: 0)
        UserDefaults.standard.set(Array(list.prefix(10)).map { [Double($0.width), Double($0.height)] }, forKey: key)
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

final class AreaSelectionView: NSView, NSTextFieldDelegate {
    var selection = CGRect.zero {
        didSet {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            layoutPanel()
            refreshFields()
        }
    }
    var onDone: ((CGRect?) -> Void)?
    /// Width ÷ height kept while resizing, or nil for any shape.
    private(set) var ratio: CGFloat?

    private enum Grip { case move, create, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight }
    private var grip: Grip?
    private var dragStart = CGPoint.zero
    private var startSelection = CGRect.zero
    private let minSize: CGFloat = 100
    private let red = NSColor(red: 1, green: 0.25, blue: 0.3, alpha: 1)

    // The panel inside the area.
    private let panel = NSVisualEffectView()
    private let wField = NSTextField(), hField = NSTextField(), xField = NSTextField(), yField = NSTextField()
    private let ratioPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let savedPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let recordButton = NSButton(title: "Start recording   ↩", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let fullButton = NSButton(title: "Whole screen", target: nil, action: nil)
    /// Grows or shrinks the area around its middle, keeping its shape (as a share of the largest that fits).
    private let sizeSlider = NSSlider(value: 1, minValue: 0.2, maxValue: 1, target: nil, action: nil)
    private let largestButton = NSButton(title: "Largest", target: nil, action: nil)
    /// Height of the menu bar at the top of this screen; "Largest" stays below it.
    var topInset: CGFloat = 0
    private static let ratios: [(String, CGFloat?)] = [
        ("Any", nil), ("16:9", 16.0 / 9), ("4:3", 4.0 / 3), ("1:1", 1), ("3:4", 3.0 / 4), ("9:16", 9.0 / 16),
    ]

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        panel.material = .hudWindow
        panel.state = .active
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 12
        panel.layer?.masksToBounds = true
        addSubview(panel)

        func label(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = .systemFont(ofSize: 11, weight: .medium)
            l.textColor = NSColor.white.withAlphaComponent(0.55)
            return l
        }
        for f in [wField, hField, xField, yField] {
            f.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            f.alignment = .center
            f.bezelStyle = .roundedBezel
            f.delegate = self
            f.target = self
            f.action = #selector(fieldCommitted(_:))
            f.formatter = {
                let n = NumberFormatter()
                n.numberStyle = .none
                n.minimum = 0
                n.maximumFractionDigits = 0
                return n
            }()
        }
        ratioPopup.addItems(withTitles: Self.ratios.map(\.0))
        ratioPopup.target = self
        ratioPopup.action = #selector(ratioChosen)
        ratioPopup.toolTip = "Shape of the area. Any lets you resize freely."
        savedPopup.target = self
        savedPopup.action = #selector(savedChosen(_:))
        savedPopup.toolTip = "Sizes you saved"
        rebuildSavedMenu()

        recordButton.bezelStyle = .rounded
        recordButton.keyEquivalent = "\r"
        recordButton.bezelColor = NSColor(red: 0.29, green: 0.33, blue: 1, alpha: 1)
        recordButton.target = self
        recordButton.action = #selector(confirm)
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        fullButton.bezelStyle = .rounded
        fullButton.target = self
        fullButton.action = #selector(selectAllScreen)
        sizeSlider.target = self
        sizeSlider.action = #selector(sizeSlid)
        sizeSlider.isContinuous = true
        sizeSlider.controlSize = .small
        sizeSlider.toolTip = "Drag to make the area bigger or smaller. Its shape stays the same."
        largestButton.bezelStyle = .rounded
        largestButton.controlSize = .small
        largestButton.target = self
        largestButton.action = #selector(makeLargest)
        largestButton.toolTip = "The biggest area of this shape that fits the screen"

        let views: [NSView] = [
            label("Size"), wField, label("×"), hField,
            label("Position"), xField, yField,
            label("Scale"), sizeSlider, largestButton,
            ratioPopup, savedPopup,
            recordButton, fullButton, cancelButton,
        ]
        views.forEach { panel.addSubview($0) }
        sizeLabels = (views[0] as! NSTextField, views[2] as! NSTextField, views[4] as! NSTextField)
        scaleLabel = views[7] as? NSTextField
    }

    private var sizeLabels: (NSTextField, NSTextField, NSTextField)!
    private var scaleLabel: NSTextField?

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Shape

    /// Sets the shape to keep. With `adjust`, the area is reshaped now (around its middle).
    func setRatio(_ r: CGFloat?, adjust: Bool) {
        ratio = r
        if let i = Self.ratios.firstIndex(where: { a in
            if let r, let b = a.1 { return abs(b - r) < 0.01 }
            return r == nil && a.1 == nil
        }) {
            ratioPopup.selectItem(at: i)
        } else if let r {
            // A shape that isn't in the list (e.g. from a typed size): show it as Any but keep it.
            ratioPopup.selectItem(at: 0)
            ratio = r
        }
        guard adjust, let r else { return }
        var w = selection.width, h = w / r
        if h > bounds.height { h = bounds.height; w = h * r }
        if w > bounds.width { w = bounds.width; h = w / r }
        selection = clamped(CGRect(x: selection.midX - w / 2, y: selection.midY - h / 2, width: w, height: h))
    }

    @objc private func ratioChosen() {
        window?.makeFirstResponder(self)                 // finish any number being typed
        let r = Self.ratios[max(ratioPopup.indexOfSelectedItem, 0)].1
        setRatio(r, adjust: true)
        UserDefaults.standard.set(ratioPopup.titleOfSelectedItem, forKey: "areaRatio")
    }

    // MARK: Saved sizes

    private func rebuildSavedMenu() {
        savedPopup.removeAllItems()
        savedPopup.addItem(withTitle: "Saved")                       // the button's own title
        let saved = SavedAreaSizes.all
        for s in saved {
            let current = abs(s.width - selection.width) < 1 && abs(s.height - selection.height) < 1
            savedPopup.addItem(withTitle: "\(Int(s.width)) × \(Int(s.height))\(current ? "  (current)" : "")")
            savedPopup.lastItem?.representedObject = NSValue(size: s)
        }
        if !saved.isEmpty { savedPopup.menu?.addItem(.separator()) }
        savedPopup.addItem(withTitle: "Save current size")
        savedPopup.lastItem?.tag = 1
        if !saved.isEmpty {
            savedPopup.addItem(withTitle: "Delete saved sizes")
            savedPopup.lastItem?.tag = 2
        }
    }

    @objc private func savedChosen(_ sender: NSPopUpButton) {
        window?.makeFirstResponder(self)
        guard let item = sender.selectedItem else { return }
        if item.tag == 1 {
            SavedAreaSizes.add(CGSize(width: selection.width.rounded(), height: selection.height.rounded()))
        } else if item.tag == 2 {
            SavedAreaSizes.clear()
        } else if let v = item.representedObject as? NSValue {
            let s = v.sizeValue
            setRatio(nil, adjust: false)
            selection = clamped(CGRect(x: selection.midX - s.width / 2, y: selection.midY - s.height / 2,
                                       width: min(s.width, bounds.width), height: min(s.height, bounds.height)))
        }
        rebuildSavedMenu()
    }

    // MARK: Number fields

    private func refreshFields() {
        let pairs: [(NSTextField, CGFloat)] = [
            (wField, selection.width), (hField, selection.height), (xField, selection.minX), (yField, selection.minY),
        ]
        for (f, v) in pairs where f.currentEditor() == nil {
            f.stringValue = "\(Int(v.rounded()))"
        }
        if !slidingSize {
            sizeSlider.doubleValue = Double(selection.width / max(largestRect().width, 1))
        }
    }

    // MARK: Scale

    private var slidingSize = false

    /// The shape kept: the chosen one, or the area's own shape when "Any" is picked.
    private var keptRatio: CGFloat { ratio ?? selection.width / max(selection.height, 1) }

    /// The biggest area of the kept shape that fits below the menu bar, centred.
    private func largestRect() -> CGRect {
        let r = keptRatio
        let room = CGRect(x: 0, y: topInset, width: bounds.width, height: bounds.height - topInset)
        var w = room.width, h = w / r
        if h > room.height { h = room.height; w = h * r }
        w = w.rounded(.down); h = (w / r).rounded()
        return CGRect(x: ((room.width - w) / 2).rounded(), y: (room.minY + (room.height - h) / 2).rounded(), width: w, height: h)
    }

    @objc private func sizeSlid() {
        window?.makeFirstResponder(self)                 // finish any number being typed
        let big = largestRect(), f = CGFloat(sizeSlider.doubleValue)
        let w = max(minSize * max(keptRatio, 1), (big.width * f).rounded()), h = (w / keptRatio).rounded()
        slidingSize = true
        // Grow or shrink around the middle, then nudge back onto the screen if needed.
        var next = CGRect(x: (selection.midX - w / 2).rounded(), y: (selection.midY - h / 2).rounded(), width: w, height: h)
        next.origin.y = max(next.minY, min(topInset, bounds.height - h))
        selection = clamped(next)
        slidingSize = false
        rebuildSavedMenu()
    }

    @objc private func makeLargest() {
        window?.makeFirstResponder(self)
        selection = largestRect()
        rebuildSavedMenu()
    }

    @objc private func fieldCommitted(_ sender: NSTextField) { applyField(sender) }

    func controlTextDidEndEditing(_ obj: Notification) {
        if let f = obj.object as? NSTextField { applyField(f) }
    }

    private func applyField(_ f: NSTextField) {
        guard let v = Double(f.stringValue.filter(\.isNumber)) else { refreshFields(); return }
        let value = CGFloat(v)
        var r = selection
        switch f {
        case wField:
            r.size.width = max(minSize, min(value, bounds.width))
            if let ratio { r.size.height = r.width / ratio }
        case hField:
            r.size.height = max(minSize, min(value, bounds.height))
            if let ratio { r.size.width = r.height * ratio }
        case xField: r.origin.x = value
        case yField: r.origin.y = value
        default: break
        }
        if r.width > bounds.width || r.height > bounds.height {
            // Too big for the screen with this shape: shrink to fit.
            let s = min(bounds.width / r.width, bounds.height / r.height)
            r.size = CGSize(width: r.width * s, height: r.height * s)
        }
        selection = clamped(r)
        rebuildSavedMenu()
        // Leave the box so every box shows the final numbers (the area may have been fitted to the screen).
        if window?.firstResponder is NSTextView, f.currentEditor() != nil {
            window?.makeFirstResponder(self)
        }
        refreshFields()
    }

    private func clamped(_ r: CGRect) -> CGRect {
        var r = r
        r.size.width = min(max(r.width, minSize), bounds.width)
        r.size.height = min(max(r.height, minSize), bounds.height)
        r.origin.x = min(max(r.minX, 0), bounds.width - r.width)
        r.origin.y = min(max(r.minY, 0), bounds.height - r.height)
        return r
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        // Dim everything except the selected area.
        let dim = NSBezierPath(rect: bounds)
        dim.append(NSBezierPath(rect: selection))
        dim.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.5).setFill()
        dim.fill()
        // An almost invisible fill inside the area. Fully clear pixels let clicks fall through to
        // the app underneath, which made the area impossible to drag from its middle.
        NSColor.black.withAlphaComponent(0.012).setFill()
        selection.fill()

        let border = NSBezierPath(rect: selection.insetBy(dx: -1.5, dy: -1.5))
        border.lineWidth = 3
        red.setStroke()
        border.stroke()

        NSColor.white.setFill()
        for p in handlePoints().values {
            let r = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
            NSBezierPath(ovalIn: r).fill()
            red.setStroke()
            let ring = NSBezierPath(ovalIn: r)
            ring.lineWidth = 2
            ring.stroke()
        }
    }

    private func handlePoints() -> [Grip: CGPoint] {
        let s = selection
        return [
            .topLeft: CGPoint(x: s.minX, y: s.minY), .topRight: CGPoint(x: s.maxX, y: s.minY),
            .bottomLeft: CGPoint(x: s.minX, y: s.maxY), .bottomRight: CGPoint(x: s.maxX, y: s.maxY),
            .top: CGPoint(x: s.midX, y: s.minY), .bottom: CGPoint(x: s.midX, y: s.maxY),
            .left: CGPoint(x: s.minX, y: s.midY), .right: CGPoint(x: s.maxX, y: s.midY),
        ]
    }

    /// Lays out the panel's controls and puts the panel in the middle of the area
    /// (or just below/above it when the area is too small to hold it).
    private func layoutPanel() {
        guard let labels = sizeLabels else { return }
        let pad: CGFloat = 12, rowH: CGFloat = 24, gap: CGFloat = 8, fieldW: CGFloat = 64
        let width: CGFloat = 300
        var y: CGFloat = pad
        // Panel content is laid out top-down; NSVisualEffectView isn't flipped, so convert.
        func place(_ v: NSView, x: CGFloat, w: CGFloat, row: CGFloat, h: CGFloat = 24) {
            v.frame = CGRect(x: x, y: row, width: w, height: h)
        }
        let rows: CGFloat = 6
        let height = pad * 2 + rowH * rows + gap * (rows - 1) + 8
        func rowY(_ i: CGFloat) -> CGFloat { height - pad - rowH * (i + 1) - gap * i }
        labels.0.sizeToFit(); labels.1.sizeToFit(); labels.2.sizeToFit()
        place(labels.0, x: pad, w: 62, row: rowY(0) + 3, h: 18)
        place(wField, x: pad + 70, w: fieldW, row: rowY(0))
        place(labels.1, x: pad + 70 + fieldW + 8, w: 12, row: rowY(0) + 3, h: 18)
        place(hField, x: pad + 70 + fieldW + 24, w: fieldW, row: rowY(0))
        place(labels.2, x: pad, w: 62, row: rowY(1) + 3, h: 18)
        place(xField, x: pad + 70, w: fieldW, row: rowY(1))
        place(yField, x: pad + 70 + fieldW + 24, w: fieldW, row: rowY(1))
        if let scaleLabel {
            scaleLabel.sizeToFit()
            place(scaleLabel, x: pad, w: 62, row: rowY(2) + 3, h: 18)
        }
        place(sizeSlider, x: pad + 70, w: width - pad * 2 - 70 - 78, row: rowY(2) + 1, h: 22)
        place(largestButton, x: width - pad - 72, w: 74, row: rowY(2), h: 24)
        let half = (width - pad * 2 - 8) / 2
        place(ratioPopup, x: pad, w: half, row: rowY(3) - 2, h: 26)
        place(savedPopup, x: pad + half + 8, w: half, row: rowY(3) - 2, h: 26)
        // Start recording gets a row of its own, the full width of the panel.
        place(recordButton, x: pad - 2, w: width - pad * 2 + 4, row: rowY(4) - 6, h: 32)
        place(fullButton, x: pad - 2, w: half + 2, row: rowY(5) - 2, h: 26)
        place(cancelButton, x: pad + half + 8, w: half + 2, row: rowY(5) - 2, h: 26)
        _ = y
        y = 0

        let size = CGSize(width: width, height: height)
        var origin: CGPoint
        if selection.width >= size.width + 16 && selection.height >= size.height + 16 {
            origin = CGPoint(x: selection.midX - size.width / 2, y: selection.midY - size.height / 2)
        } else {
            origin = CGPoint(x: selection.midX - size.width / 2, y: selection.maxY + 12)
            if origin.y + size.height > bounds.height - 8 { origin.y = selection.minY - size.height - 12 }
        }
        origin.x = min(max(origin.x, 8), bounds.width - size.width - 8)
        origin.y = min(max(origin.y, 8), bounds.height - size.height - 8)
        panel.frame = CGRect(origin: origin, size: size)
    }

    override func layout() {
        super.layout()
        layoutPanel()
        refreshFields()
    }

    // MARK: Mouse

    private func grip(at p: CGPoint) -> Grip {
        for (g, hp) in handlePoints() where abs(hp.x - p.x) <= 9 && abs(hp.y - p.y) <= 9 { return g }
        let s = selection
        let nearX = p.x > s.minX - 6 && p.x < s.maxX + 6, nearY = p.y > s.minY - 6 && p.y < s.maxY + 6
        if nearY && abs(p.x - s.minX) <= 6 { return .left }
        if nearY && abs(p.x - s.maxX) <= 6 { return .right }
        if nearX && abs(p.y - s.minY) <= 6 { return .top }
        if nearX && abs(p.y - s.maxY) <= 6 { return .bottom }
        return s.contains(p) ? .move : .create
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)                 // finish any number being typed
        let p = convert(event.locationInWindow, from: nil)
        grip = grip(at: p)
        dragStart = p
        startSelection = selection
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grip else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = p.x - dragStart.x, dy = p.y - dragStart.y
        var minX = startSelection.minX, maxX = startSelection.maxX
        var minY = startSelection.minY, maxY = startSelection.maxY
        switch grip {
        case .move:
            let x = min(max(startSelection.minX + dx, 0), bounds.width - startSelection.width)
            let y = min(max(startSelection.minY + dy, 0), bounds.height - startSelection.height)
            selection = CGRect(x: x, y: y, width: startSelection.width, height: startSelection.height)
            return
        case .create:
            guard abs(dx) > 4 || abs(dy) > 4 else { return }
            if let ratio {
                // Drawing a new area: same shape, growing from where the drag started.
                var w = max(abs(dx), abs(dy) * ratio)
                let roomX = dx >= 0 ? bounds.width - dragStart.x : dragStart.x
                let roomY = dy >= 0 ? bounds.height - dragStart.y : dragStart.y
                w = max(min(w, roomX, roomY * ratio), max(minSize, minSize * ratio))
                let h = w / ratio
                selection = CGRect(x: dx >= 0 ? dragStart.x : dragStart.x - w, y: dy >= 0 ? dragStart.y : dragStart.y - h,
                                   width: w, height: h)
                return
            }
            minX = min(dragStart.x, p.x); maxX = max(dragStart.x, p.x)
            minY = min(dragStart.y, p.y); maxY = max(dragStart.y, p.y)
        case .left: minX += dx
        case .right: maxX += dx
        case .top: minY += dy
        case .bottom: maxY += dy
        case .topLeft: minX += dx; minY += dy
        case .topRight: maxX += dx; minY += dy
        case .bottomLeft: minX += dx; maxY += dy
        case .bottomRight: maxX += dx; maxY += dy
        }
        if let ratio, grip != .create {
            selection = ratioLocked(grip: grip, ratio: ratio, minX: minX, maxX: maxX, minY: minY, maxY: maxY)
            return
        }
        minX = max(0, minX); minY = max(0, minY)
        maxX = min(bounds.width, maxX); maxY = min(bounds.height, maxY)
        // Keep a sensible minimum, growing away from the edge being dragged.
        if maxX - minX < minSize {
            if [.left, .topLeft, .bottomLeft].contains(grip) { minX = maxX - minSize } else { maxX = minX + minSize }
        }
        if maxY - minY < minSize {
            if [.top, .topLeft, .topRight].contains(grip) { minY = maxY - minSize } else { maxY = minY + minSize }
        }
        minX = max(0, min(minX, bounds.width - minSize)); minY = max(0, min(minY, bounds.height - minSize))
        selection = CGRect(x: minX, y: minY, width: min(maxX - minX, bounds.width - minX), height: min(maxY - minY, bounds.height - minY))
    }

    /// Resizes from the dragged edge or corner while keeping the shape.
    /// The opposite corner (or the middle of the opposite edge) stays put.
    private func ratioLocked(grip: Grip, ratio: CGFloat, minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat) -> CGRect {
        let s = startSelection
        let minW = max(minSize, minSize * ratio)
        var w: CGFloat
        switch grip {
        case .top, .bottom: w = (maxY - minY) * ratio
        case .left, .right: w = maxX - minX
        default: w = max(maxX - minX, (maxY - minY) * ratio)
        }
        let anchorX: CGFloat, anchorY: CGFloat, fx: CGFloat, fy: CGFloat
        switch grip {
        case .topLeft: (anchorX, anchorY, fx, fy) = (s.maxX, s.maxY, 1, 1)
        case .topRight: (anchorX, anchorY, fx, fy) = (s.minX, s.maxY, 0, 1)
        case .bottomLeft: (anchorX, anchorY, fx, fy) = (s.maxX, s.minY, 1, 0)
        case .bottomRight: (anchorX, anchorY, fx, fy) = (s.minX, s.minY, 0, 0)
        case .left: (anchorX, anchorY, fx, fy) = (s.maxX, s.midY, 1, 0.5)
        case .right: (anchorX, anchorY, fx, fy) = (s.minX, s.midY, 0, 0.5)
        case .top: (anchorX, anchorY, fx, fy) = (s.midX, s.maxY, 0.5, 1)
        default: (anchorX, anchorY, fx, fy) = (s.midX, s.minY, 0.5, 0)
        }
        func room(_ before: CGFloat, _ after: CGFloat, _ f: CGFloat) -> CGFloat {
            if f == 0 { return after }
            if f == 1 { return before }
            return min(before, after) * 2
        }
        let maxW = min(room(anchorX, bounds.width - anchorX, fx), room(anchorY, bounds.height - anchorY, fy) * ratio)
        w = min(max(w, minW), maxW)
        let h = w / ratio
        return CGRect(x: anchorX - w * fx, y: anchorY - h * fy, width: w, height: h)
    }

    override func mouseUp(with event: NSEvent) {
        grip = nil
        // Whole points, even sizes: video encoders need even dimensions.
        var s = selection.integral
        s.size.width = (s.width / 2).rounded(.down) * 2
        s.size.height = (s.height / 2).rounded(.down) * 2
        selection = s
        rebuildSavedMenu()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
        addCursorRect(selection.insetBy(dx: 8, dy: 8), cursor: .openHand)
        // Resize arrows on the edges.
        let s = selection, e: CGFloat = 6
        addCursorRect(CGRect(x: s.minX - e, y: s.minY + e, width: 2 * e, height: s.height - 2 * e), cursor: .resizeLeftRight)
        addCursorRect(CGRect(x: s.maxX - e, y: s.minY + e, width: 2 * e, height: s.height - 2 * e), cursor: .resizeLeftRight)
        addCursorRect(CGRect(x: s.minX + e, y: s.minY - e, width: s.width - 2 * e, height: 2 * e), cursor: .resizeUpDown)
        addCursorRect(CGRect(x: s.minX + e, y: s.maxY - e, width: s.width - 2 * e, height: 2 * e), cursor: .resizeUpDown)
        addCursorRect(panel.frame, cursor: .arrow)
    }

    // MARK: Keys and buttons

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 53: cancel()
        case 36, 76: confirm()
        case 123, 124, 125, 126:
            // Arrow keys move the area (hold Shift for bigger steps).
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 20 : 2
            var r = selection
            switch Int(event.keyCode) {
            case 123: r.origin.x -= step
            case 124: r.origin.x += step
            case 125: r.origin.y += step
            default: r.origin.y -= step
            }
            selection = clamped(r)
        default: super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) { cancel() }

    @objc private func confirm() {
        // Return while typing a number applies the number; it doesn't start recording.
        if let editor = window?.firstResponder as? NSTextView,
           let field = editor.delegate as? NSTextField,
           [wField, hField, xField, yField].contains(field) {
            applyField(field)
            return
        }
        onDone?(selection)
    }
    @objc private func cancel() { onDone?(nil) }
    @objc private func selectAllScreen() {
        setRatio(nil, adjust: false)
        selection = bounds
    }
}
