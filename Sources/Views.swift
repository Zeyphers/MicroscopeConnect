import SwiftUI

struct VideoSurface: NSViewRepresentable {
    let view: FrameView
    func makeNSView(context: Context) -> FrameView { view }
    func updateNSView(_: FrameView, context: Context) {}
}

/// Two-finger scroll and mouse wheel, which SwiftUI doesn't offer on its own.
struct ScrollCatcher: NSViewRepresentable {
    var action: (NSEvent, CGPoint) -> Void
    final class Catcher: NSView {
        var action: ((NSEvent, CGPoint) -> Void)?
        override var isFlipped: Bool { true }
        override func scrollWheel(with e: NSEvent) { action?(e, convert(e.locationInWindow, from: nil)) }
    }
    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ v: Catcher, context: Context) { v.action = action }
}

struct Panel: ViewModifier {
    func body(content: Content) -> some View {
        content.background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.1)))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 5)
    }
}
extension View { func panel() -> some View { modifier(Panel()) } }

struct MainView: View {
    @ObservedObject var scope: Microscope
    @State private var showControls = true
    @State private var showInspector = false
    @State private var measuring = false
    @State private var line: (CGPoint, CGPoint)?
    @AppStorage("grid") private var grid = false
    @AppStorage("crosshair") private var crosshair = false
    @AppStorage("scaleBar") private var scaleBar = true
    @State private var dragStart: CGSize?
    @State private var pinchStart: Double?

    var body: some View {
        ZStack {
            Color.black
            if let scan = scope.scan {
                ScanScreen(scope: scope, scan: scan)
            } else if let stack = scope.stack {
                StackScreen(scope: scope, stack: stack)
            } else {
                live
            }
            if showControls || scope.capturing { controls }
        }
        .ignoresSafeArea()
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.space) { scope.photo(); return .handled }
        .onKeyPress("h") { withAnimation { showControls.toggle() }; return .handled }
        .onKeyPress("i") { withAnimation { showInspector.toggle() }; return .handled }
        .onKeyPress("m") { guard !scope.capturing else { return .ignored }; measuring.toggle(); line = nil; return .handled }
        .onKeyPress(.escape) { guard measuring else { return .ignored }; measuring = false; line = nil; return .handled }
    }

    // MARK: Live picture

    private var live: some View {
        GeometryReader { geo in
            let r = scope.frame(in: geo.size)
            ZStack {
                VideoSurface(view: scope.display)
                Canvas { c, _ in overlays(&c, r) }.allowsHitTesting(false)
                ScrollCatcher { e, at in
                    if e.hasPreciseScrollingDeltas, !e.modifierFlags.contains(.command) {
                        guard scope.zoom > 1 else { return }
                        scope.pan.width += e.scrollingDeltaX; scope.pan.height += e.scrollingDeltaY
                    } else { scope.zoom(by: pow(2, Double(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 0.015 : 0.12)), at: at, in: geo.size) }
                }
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    if measuring { line = (unit(g.startLocation, r), unit(g.location, r)); return }
                    guard scope.zoom > 1 else { return }
                    let s = dragStart ?? scope.pan
                    dragStart = s
                    scope.pan = CGSize(width: s.width + g.translation.width, height: s.height + g.translation.height)
                }.onEnded { _ in dragStart = nil })
                .simultaneousGesture(MagnifyGesture().onChanged { g in
                    let s = pinchStart ?? scope.zoom
                    pinchStart = s
                    scope.zoom(by: s * g.magnification / scope.zoom, at: g.startLocation, in: geo.size)
                }.onEnded { _ in pinchStart = nil })
                .onTapGesture(count: 2) { if !measuring { scope.zoom = 1; scope.pan = .zero } }
                if let status = scope.status { waiting(status) }
            }
        }
    }

    private func waiting(_ text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(text).font(.title3.weight(.medium)).multilineTextAlignment(.center)
            Text("USB gives the best picture and leaves your Wi-Fi alone.").foregroundStyle(.secondary)
        }
        .padding(30).panel()
    }

    /// Lines are stored as fractions of the picture, so they stay put while zooming.
    private func unit(_ p: CGPoint, _ r: CGRect) -> CGPoint { CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height) }
    private func screen(_ p: CGPoint, _ r: CGRect) -> CGPoint { CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height) }

    private func overlays(_ c: inout GraphicsContext, _ r: CGRect) {
        if grid {
            var p = Path()
            for i in 1..<3 {
                let x = r.minX + r.width * Double(i) / 3, y = r.minY + r.height * Double(i) / 3
                p.move(to: .init(x: x, y: r.minY)); p.addLine(to: .init(x: x, y: r.maxY))
                p.move(to: .init(x: r.minX, y: y)); p.addLine(to: .init(x: r.maxX, y: y))
            }
            c.stroke(p, with: .color(.white.opacity(0.35)), lineWidth: 1)
        }
        if crosshair {
            var p = Path()
            p.move(to: .init(x: r.midX - 26, y: r.midY)); p.addLine(to: .init(x: r.midX + 26, y: r.midY))
            p.move(to: .init(x: r.midX, y: r.midY - 26)); p.addLine(to: .init(x: r.midX, y: r.midY + 26))
            c.stroke(p, with: .color(.yellow), lineWidth: 1.5)
        }
        if let (a, b) = line {
            var p = Path()
            p.move(to: screen(a, r)); p.addLine(to: screen(b, r))
            c.stroke(p, with: .color(.black.opacity(0.6)), lineWidth: 5)
            c.stroke(p, with: .color(.yellow), lineWidth: 2)
        }
    }

    /// Length of the drawn line as a fraction of the picture's width.
    private var lineLength: Double {
        guard let (a, b) = line, scope.size.width > 0 else { return 0 }
        return hypot(a.x - b.x, (a.y - b.y) * scope.size.height / scope.size.width)
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top) {
                if !scope.capturing { info }
                Spacer()
                if !scope.capturing {
                    Button { withAnimation { showInspector.toggle() } } label: { Label("Adjust", systemImage: "slider.horizontal.3").padding(.horizontal, 12).padding(.vertical, 9) }
                        .buttonStyle(.plain).panel().help("Picture options (I)")
                }
            }
            HStack(alignment: .top) {
                Spacer()
                if showInspector, !scope.capturing { inspector }
            }
            Spacer(minLength: 0)
            if scope.saving {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Saving…") }
                    .padding(.horizontal, 14).padding(.vertical, 9).panel().padding(.bottom, !scope.capturing ? 0 : 76)
            } else if let toast = scope.toast {
                HStack(spacing: 10) {
                    Text(toast.text)
                    if let f = toast.file { Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
                }
                .padding(.horizontal, 14).padding(.vertical, 9).panel().transition(.opacity)
                .padding(.bottom, !scope.capturing ? 0 : 76)
            }
            if scope.findingUp {
                HStack(spacing: 14) {
                    Label("Slide the microscope slowly away from you", systemImage: "arrow.up").font(.title3.weight(.semibold))
                    Button("Cancel") { scope.findingUp = false }
                }
                .padding(.horizontal, 18).padding(.vertical, 12).panel()
            }
            if measuring, !scope.capturing { MeasureBar(scope: scope, fraction: lineLength) { measuring = false; line = nil } }
            if !scope.capturing {
                ZStack(alignment: .bottom) {
                    toolbar
                    HStack { if scaleBar, scope.millimetresWide > 0 { ScaleBar(scope: scope) }; Spacer() }
                }
            }
        }
        .padding(16).padding(.top, 18)
    }

    private var info: some View {
        HStack(spacing: 8) {
            Circle().fill(scope.status == nil ? .green : .orange).frame(width: 8, height: 8)
            Text(scope.sourceName).fontWeight(.semibold)
            if scope.status == nil { Text("\(Int(scope.size.width)) × \(Int(scope.size.height))  ·  \(scope.fps) fps").foregroundStyle(.secondary).monospacedDigit() }
            if scope.zoom > 1.01 { Text(String(format: "%.1f×", scope.zoom)).foregroundStyle(.secondary).monospacedDigit() }
            if let b = scope.battery { Image(systemName: ["battery.0", "battery.25", "battery.50", "battery.100"][min(3, b)]) }
            if scope.frozen { Text("Frozen").foregroundStyle(.cyan) }
            if let since = scope.recordingSince { Image(systemName: "record.circle").foregroundStyle(.red); Text(since, style: .timer).monospacedDigit() }
        }
        .padding(.horizontal, 12).padding(.vertical, 9).panel()
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            tool("Photo", "camera.fill", "Take a photo (Space)") { scope.photo() }
            tool(scope.recordingSince == nil ? "Record" : "Stop", scope.recordingSince == nil ? "record.circle" : "stop.circle.fill", "Record video (⌘R)", tint: scope.recordingSince == nil ? nil : .red) { scope.toggleRecording() }
            tool("Freeze", scope.frozen ? "play.fill" : "pause.fill", "Freeze the picture (⌘F)", tint: scope.frozen ? .cyan : nil) { scope.frozen.toggle() }
            tool("Measure", "ruler", "Measure or set the scale (M)", tint: measuring ? .yellow : nil) { measuring.toggle(); line = nil }
            tool("Scan", "square.grid.3x3.square", "Build a large picture from many (⌘N)") { scope.startScan() }.disabled(scope.status != nil)
            tool("Focus Stack", "square.3.layers.3d", "One picture that's sharp all over (⌘T)") { scope.startStack() }.disabled(scope.status != nil)
            Divider().frame(height: 34)
            tool("Captures", "folder", "Open saved files (⌘O)") { openCaptures() }
            tool("Full Screen", "arrow.up.left.and.arrow.down.right", "Fill the screen") { NSApp.keyWindow?.toggleFullScreen(nil) }
        }
        .padding(6).panel()
    }

    private func tool(_ name: String, _ icon: String, _ help: String, tint: Color? = nil, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) { Image(systemName: icon).font(.system(size: 18)).frame(height: 21); Text(name).font(.caption) }
                .foregroundStyle(tint ?? .primary).frame(width: 74, height: 50).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help)
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Look").font(.headline)
                Picker("Look", selection: $scope.picture.look) { ForEach(Look.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden()
                slider("Brightness", $scope.picture.brightness, -0.4...0.4)
                slider("Contrast", $scope.picture.contrast, 0.5...2)
                slider("Colour", $scope.picture.saturation, 0...2)
                slider("Warmth", $scope.picture.warmth, -1...1)
                slider("Sharpen", $scope.picture.sharpen, 0...1)
                slider("Noise reduction", $scope.picture.denoise, 0...1)
                Divider()
                HStack {
                    Button { scope.picture.turns = (scope.picture.turns + 1) % 4 } label: { Label("Rotate", systemImage: "rotate.right") }
                    Toggle(isOn: $scope.picture.mirror) { Label("Mirror", systemImage: "arrow.left.and.right") }.toggleStyle(.button)
                    Toggle(isOn: $scope.picture.flip) { Label("Flip", systemImage: "arrow.up.and.down") }.toggleStyle(.button)
                }
                Button { scope.frozen = false; scope.findingUp = true } label: { Label("Set which way is up", systemImage: "location.north.fill") }
                    .disabled(scope.findingUp || scope.recordingSince != nil || scope.size == .zero)
                Divider()
                Toggle("Grid", isOn: $grid)
                Toggle("Crosshair", isOn: $crosshair)
                Toggle("Scale bar", isOn: $scaleBar)
                if scope.sizes.count > 1 {
                    Divider()
                    Picker("Camera size", selection: Binding(get: { scope.chosenWidth }, set: { scope.setCameraWidth($0) })) {
                        ForEach(scope.sizes, id: \.width) { Text(verbatim: "\($0.width) × \($0.height)").tag(Int($0.width)) }
                    }
                    .disabled(scope.recordingSince != nil)
                    Text("1920 is sharpest. 1280 is smoothest but shows a smaller area. 3840 is slow and adds no real detail.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if scope.hasButton {
                    Divider()
                    Toggle("Use the microscope's capture button", isOn: Binding(get: { scope.usingButton }, set: { scope.connect(button: $0) }))
                        .disabled(scope.recordingSince != nil || scope.capturing)
                    Text("Asks for your Mac password. Other apps can't use the microscope while this is on.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Button("Reset picture") { scope.picture = Picture() }.disabled(scope.picture == Picture())
                Text("Space photo · H hide controls · M measure").font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
        }
        .frame(width: 290).frame(maxHeight: 700).panel()
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.callout).foregroundStyle(.secondary)
            Slider(value: value, in: range).accessibilityLabel(name)
        }
    }
}

func length(_ mm: Double) -> String { mm >= 1 ? String(format: "%.2f mm", mm) : String(format: "%.0f µm", mm * 1000) }

struct MeasureBar: View {
    @ObservedObject var scope: Microscope
    let fraction: Double
    let close: () -> Void
    @State private var known = ""

    var body: some View {
        HStack(spacing: 12) {
            if fraction == 0 {
                Text(scope.millimetresWide > 0 ? "Drag across something to measure it" : "To set the scale, drag along something of known length, like 1 mm on a ruler")
            } else {
                if scope.millimetresWide > 0 { Text(length(fraction * scope.millimetresWide)).font(.title3.weight(.semibold)).monospacedDigit() }
                Text("This line is").foregroundStyle(.secondary)
                TextField("1.0", text: $known).frame(width: 60).textFieldStyle(.roundedBorder).onSubmit(calibrate)
                Text("mm").foregroundStyle(.secondary)
                Button("Set scale", action: calibrate).disabled(value == nil)
            }
            Button("Done", action: close)
        }
        .padding(.horizontal, 14).padding(.vertical, 9).panel()
        .help("The scale changes when you turn the microscope's zoom or focus wheel, so set it again after that.")
    }
    private var value: Double? { (try? Double(known, format: .number)).flatMap { $0 > 0 && $0.isFinite ? $0 : nil } }
    private func calibrate() { if let value, fraction > 0 { scope.millimetresWide = value / fraction; scope.objectWillChange.send() } }
}

struct ScaleBar: View {
    @ObservedObject var scope: Microscope
    var body: some View {
        GeometryReader { _ in EmptyView() }.frame(width: 0, height: 0)
        let view = scope.display.bounds.size
        let perMM = scope.frame(in: view).width / scope.millimetresWide
        // Largest round length that fits in 180 points.
        let steps = [0.001, 0.002, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 20, 50]
        let mm = steps.last { $0 * perMM <= 180 } ?? 0.001
        VStack(spacing: 4) {
            Text(mm >= 1 ? "\(Int(mm)) mm" : "\(Int((mm * 1000).rounded())) µm").font(.caption.weight(.semibold)).monospacedDigit()
            Rectangle().fill(.white).frame(width: max(2, mm * perMM), height: 3)
        }
        .padding(10).panel()
    }
}

// MARK: - Focus stack

struct StackScreen: View {
    @ObservedObject var scope: Microscope
    let stack: StackView

    private var guide: (text: String, icon: String, color: Color) {
        switch stack.state {
        case .stacking: return ("Turn the focus wheel slowly, all the way through", "dial.medium", .green)
        case .moved: return ("The microscope moved. Slide it back", "arrow.uturn.backward", .orange)
        case .lost: return ("Can't match this. Turn the focus back a little", "arrow.uturn.backward", .orange)
        }
    }

    var body: some View {
        ZStack {
            if let i = stack.image { Image(decorative: i, scale: 1).resizable().scaledToFit().accessibilityLabel("Focus stack so far") }
            VStack {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Focus stack").font(.headline)
                        Text(stack.count == 1 ? "1 picture" : "\(stack.count) pictures").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .padding(12).panel()
                    Spacer()
                    Label(guide.text, systemImage: guide.icon).font(.title2.weight(.semibold)).foregroundStyle(guide.color)
                        .padding(.horizontal, 20).padding(.vertical, 12).panel()
                    Spacer()
                    if let live = stack.live {
                        Image(decorative: live, scale: 1).resizable().scaledToFit().frame(width: 300).clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(guide.color, lineWidth: 2)).accessibilityLabel("Live camera")
                    }
                }
                Spacer()
                HStack(spacing: 14) {
                    Button("Discard", role: .destructive) { scope.endStack(save: false) }
                    Button { scope.endStack(save: true) } label: { Text("Save picture") }
                        .buttonStyle(.borderedProminent).disabled(stack.count == 0)
                }
                .controlSize(.large).padding(12).panel()
            }
            .padding(16).padding(.top, 18)
        }
    }
}

// MARK: - Surface scan

struct ScanScreen: View {
    @ObservedObject var scope: Microscope
    let scan: ScanView
    @State private var confirmDiscard = false

    private let w = Double(Stitcher.width)
    private var h: Double { w * scan.aspect }

    /// Grid cells in back-and-forth order, starting from the top left.
    private var cells: [Pose] {
        let n = scope.scanGrid
        return (0..<n * n).map { i in
            let row = i / n, col = row % 2 == 0 ? i % n : n - 1 - i % n
            return Pose(x: Double(col) * w * 0.6, y: Double(row) * h * 0.6)
        }
    }
    private func isDone(_ c: Pose) -> Bool { scan.kept.contains { $0.distance(c) < h * 0.3 } }
    private var target: Pose? { cells.first { !isDone($0) } }

    private var guide: (text: String, icon: String, color: Color) {
        switch scan.state {
        case .tooFast: return ("Slow down", "tortoise.fill", .orange)
        case .blurry: return ("Blurry. Hold still or refocus", "camera.metering.unknown", .orange)
        case .plain: return ("Not enough detail here to track", "circle.dashed", .orange)
        case .lost: return ("Lost my place. Go back to the outlined spot", "arrow.uturn.backward", .red)
        case .tracking: break
        }
        // The map still works when twisted, but hand and screen no longer move the same way.
        if abs(scan.pose.a) > 0.2 {
            let back = (scan.pose.a < 0) != (scope.picture.mirror != scope.picture.flip)
            return ("Twisted \(Int(abs(scan.pose.a) * 180 / .pi))°. Turn it back \(back ? "clockwise" : "anticlockwise")", back ? "arrow.clockwise" : "arrow.counterclockwise", .yellow)
        }
        guard scope.scanGrid > 0 else { return ("Move slowly in any direction", "arrow.up.and.down.and.arrow.left.and.right", .green) }
        guard let t = target else { return ("Area covered. Save it, or keep going", "checkmark.circle.fill", .green) }
        let dx = t.x - scan.pose.x, dy = t.y - scan.pose.y
        if abs(dx) > abs(dy) { return dx > 0 ? ("Move the view right", "arrow.right", .green) : ("Move the view left", "arrow.left", .green) }
        return dy > 0 ? ("Move the view down", "arrow.down", .green) : ("Move the view up", "arrow.up", .green)
    }

    private func box(_ p: Pose) -> [CGPoint] {
        [(-w / 2, -h / 2), (w / 2, -h / 2), (w / 2, h / 2), (-w / 2, h / 2)].map { let q = p.apply($0.0, $0.1); return CGPoint(x: q.0, y: q.1) }
    }

    var body: some View {
        ZStack {
            Canvas { c, size in draw(&c, size) }
                .accessibilityLabel("Scan map, \(scan.kept.count) pictures")
            VStack(spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Surface scan").font(.headline)
                        Text(scan.kept.count == 1 ? "1 picture" : "\(scan.kept.count) pictures").foregroundStyle(.secondary).monospacedDigit()
                        if scope.millimetresWide > 0, let r = area(scan.kept) {
                            Text("\(length(r.width / w * scope.millimetresWide)) × \(length(r.height / w * scope.millimetresWide))").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .padding(12).panel()
                    Spacer()
                    Label(guide.text, systemImage: guide.icon).font(.title2.weight(.semibold)).foregroundStyle(guide.color)
                        .padding(.horizontal, 20).padding(.vertical, 12).panel()
                    Spacer()
                    inset
                }
                Spacer()
                HStack(spacing: 14) {
                    Picker("Guide", selection: $scope.scanGrid) {
                        Text("Free").tag(0)
                        ForEach([3, 5, 8, 12], id: \.self) { Text("\($0) × \($0)").tag($0) }
                    }
                    .pickerStyle(.segmented).frame(width: 330)
                    Button("Discard", role: .destructive) { if scan.kept.count > 1 { confirmDiscard = true } else { scope.endScan(save: false) } }
                    Button { scope.endScan(save: true) } label: { Text("Save scan") }
                        .buttonStyle(.borderedProminent).disabled(scan.kept.isEmpty)
                }
                .controlSize(.large).padding(12).panel()
            }
            .padding(16).padding(.top, 18)
        }
        .confirmationDialog("Discard this scan?", isPresented: $confirmDiscard) {
            Button("Discard scan", role: .destructive) { scope.endScan(save: false) }
        } message: { Text("The \(scan.kept.count) pictures in it will be lost.") }
    }

    /// Live camera with the points being tracked.
    private var inset: some View {
        Canvas { c, size in
            if let live = scan.live { c.draw(Image(decorative: live, scale: 1), in: CGRect(origin: .zero, size: size)) }
            for p in scan.points {
                let r = CGRect(x: p.x * size.width - 2.5, y: p.y * size.height - 2.5, width: 5, height: 5)
                c.fill(Path(ellipseIn: r), with: .color(p.good ? .green : .red.opacity(0.7)))
            }
        }
        .frame(width: 300, height: 300 * scan.aspect).clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(guide.color, lineWidth: 2))
        .accessibilityLabel("Live camera")
    }

    private func area(_ poses: [Pose]) -> CGRect? {
        let r = poses.flatMap(box).reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        return r.isNull ? nil : r
    }

    private func draw(_ c: inout GraphicsContext, _ size: CGSize) {
        let shown = scan.kept.isEmpty ? [Pose()] : scan.kept
        guard let r = area(shown + cells + [scan.pose]) else { return }
        // Leave room for the panels at the top and bottom.
        let room = CGRect(x: 40, y: 210, width: max(100, size.width - 80), height: max(100, size.height - 310))
        let k = min(room.width / r.width, room.height / r.height, 1.4)
        func at(_ p: CGPoint) -> CGPoint { CGPoint(x: room.midX + (p.x - r.midX) * k, y: room.midY + (p.y - r.midY) * k) }
        func outline(_ p: Pose) -> Path { Path { $0.addLines(box(p).map(at)); $0.closeSubpath() } }

        if let map = scan.map {
            let o = at(scan.rect.origin)
            c.draw(Image(decorative: map, scale: 1), in: CGRect(x: o.x, y: o.y, width: scan.rect.width * k, height: scan.rect.height * k))
        }
        for cell in cells where !isDone(cell) { c.stroke(outline(cell), with: .color(.white.opacity(0.15)), lineWidth: 1) }
        if let target { c.stroke(outline(target), with: .color(.cyan), style: .init(lineWidth: 2, dash: [8, 6])) }
        if let live = scan.live, scan.state != .lost {
            var d = c
            let o = at(CGPoint(x: scan.pose.x, y: scan.pose.y))
            d.translateBy(x: o.x, y: o.y); d.rotate(by: .radians(scan.pose.a))
            d.draw(Image(decorative: live, scale: 1), in: CGRect(x: -w / 2 * k, y: -h / 2 * k, width: w * k, height: h * k))
        }
        c.stroke(outline(scan.pose), with: .color(guide.color), lineWidth: 3)
    }
}
