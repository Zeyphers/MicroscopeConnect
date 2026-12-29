import AppKit
import AVFoundation
import CoreImage
import SwiftUI

enum Look: String, CaseIterable, Identifiable {
    case natural = "Natural", mono = "Mono", invert = "Invert", peaking = "Focus peaking"
    var id: Self { self }
}

struct Picture: Equatable {
    var brightness = 0.0, contrast = 1.0, saturation = 1.0, warmth = 0.0, sharpen = 0.0, denoise = 0.0
    var look = Look.natural
    var turns = 0, mirror = false, flip = false

    /// Quarter turns that make a move of the microscope by (x, y) on screen, y down, point up instead.
    /// `off` is how many degrees clockwise it still points away from straight up.
    func turned(up x: Double, _ y: Double) -> (picture: Picture, off: Double) {
        let angle = atan2(x, -y) * 180 / .pi, quarter = Int((angle / 90).rounded())
        var p = self
        // Turns happen before mirroring, and one mirror reverses their direction.
        p.turns = ((turns + (mirror != flip ? quarter : -quarter)) % 4 + 4) % 4
        return (p, angle - Double(quarter) * 90)
    }

    func apply(_ source: CIImage, overlays: Bool = true) -> CIImage {
        var i = source
        if turns != 0 { i = i.oriented([.up, .right, .down, .left][turns]) }
        if mirror { i = i.oriented(.upMirrored) }
        if flip { i = i.oriented(.downMirrored) }
        let extent = i.extent
        if denoise > 0 { i = i.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": denoise * 0.1, "inputSharpness": 0.4]) }
        if warmth != 0 {
            i = i.applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500 + warmth * 3000, y: 0), "inputTargetNeutral": CIVector(x: 6500, y: 0)])
        }
        if brightness != 0 || contrast != 1 || saturation != 1 || look == .mono {
            i = i.applyingFilter("CIColorControls", parameters: ["inputBrightness": brightness, "inputContrast": contrast, "inputSaturation": look == .mono ? 0 : saturation])
        }
        if sharpen > 0 { i = i.applyingFilter("CIUnsharpMask", parameters: ["inputRadius": extent.width / 900, "inputIntensity": sharpen * 2]) }
        if look == .invert { i = i.applyingFilter("CIColorInvert") }
        if look == .peaking, overlays {
            let edges = i.applyingFilter("CIEdges", parameters: ["inputIntensity": 6])
                .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 0, y: 0, z: 0), "inputGVector": CIVector(x: 1.5, y: 1.5, z: 1.5),
                                                              "inputBVector": CIVector(x: 0, y: 0, z: 0), "inputBiasVector": CIVector(x: 0, y: -0.5, z: 0)])
                .applyingFilter("CIColorClamp")
            i = edges.applyingFilter("CIAdditionCompositing", parameters: ["inputBackgroundImage": i])
        }
        return i.cropped(to: extent).transformed(by: .init(translationX: -extent.minX, y: -extent.minY))
    }
}

/// Everything the scan screen needs to draw one moment of a scan.
struct ScanView {
    var map: CGImage?
    var rect = CGRect.zero
    var live: CGImage?
    var pose = Pose()
    var points: [TrackPoint] = []
    var state = Stitcher.State.tracking
    var kept: [Pose] = []
    var aspect = 9.0 / 16
}

/// Everything the focus stack screen shows.
struct StackView {
    var image: CGImage?, live: CGImage?
    var count = 0
    var state = FocusStack.State.stacking
}

/// Saves finished scans and focus stacks in the background, one at a time. Anything that fails is kept and tried again.
final class Saver {
    private let queue = DispatchQueue(label: "save", qos: .utility)
    private var waiting: [() -> Bool] = []
    /// Whether it's busy, and how many are still unsaved because of a failure.
    var onChange: (Bool, Int) -> Void = { _, _ in }

    /// Runs `job`, and earlier ones that failed. A job returns whether it worked.
    func save(_ job: (() -> Bool)? = nil) {
        queue.async { [self] in
            if let job { waiting.append(job) }
            guard !waiting.isEmpty else { return }
            onChange(true, 0)
            waiting = waiting.filter { job in autoreleasepool { !job() } }
            onChange(false, waiting.count)
        }
    }

    /// Waits until everything has been tried.
    func finish() { save(); queue.sync {} }
}

final class Microscope: ObservableObject {
    static let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("MicroscopeConnect")

    @Published var status: String? = "Looking for the microscope…"
    @Published var sourceName = ""
    @Published var size = CGSize.zero
    @Published var fps = 0
    @Published var battery: Int?
    @Published var picture = Picture() { didSet { let p = picture; queue.async { self.current = p; self.show() } } }
    @Published var frozen = false { didSet { let f = frozen; queue.async { self.paused = f } } }
    @Published var recordingSince: Date?
    @Published var zoom = 1.0 { didSet { place() } }
    @Published var pan = CGSize.zero { didSet { place() } }
    @Published var scan: ScanView?
    @Published var stack: StackView?
    /// A scan or focus stack fills the screen.
    var capturing: Bool { scan != nil || stack != nil }
    @Published var scanGrid = 0
    /// Waiting for the microscope to be slid away from the person, to learn which way is up.
    @Published var findingUp = false { didSet { let f = findingUp; scanQueue.async { self.stitcher = f ? Stitcher() : nil }; queue.async { self.seekingUp = f } } }
    @Published var saving = false
    /// Finished pictures that couldn't be saved yet.
    @Published var unsaved = 0
    let saver = Saver()
    @Published var toast: (text: String, file: URL?)?
    @Published var sizes: [CMVideoDimensions] = []
    /// Whether this microscope's own capture button can be used, and whether it is.
    @Published var hasButton = false
    @Published var usingButton = false
    /// Width of the picture in millimetres, once calibrated.
    @AppStorage("millimetresWide") var millimetresWide = 0.0
    @AppStorage("cameraWidth") private var cameraWidth = 0
    /// 1080p unless changed. This microscope's 4K is a stretched 1080p picture at half the frame rate.
    var chosenWidth: Int {
        let widths = sizes.map { Int($0.width) }
        return [cameraWidth, 1920].first(where: widths.contains) ?? widths.first ?? 0
    }

    let display = FrameView()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "frames", qos: .userInteractive)
    private let scanQueue = DispatchQueue(label: "scan", qos: .userInitiated)
    private var source: VideoSource?

    // Used only on `queue`.
    private var current = Picture()
    private var raw: CIImage?
    private var paused = false
    private var times: [Date] = []
    private var recorder: Recorder?
    private var scanning = false, stacking = false, seekingUp = false, scanBusy = false
    // Used only on `scanQueue`.
    private var stitcher: Stitcher?
    private var focus: FocusStack?

    init() {
        saver.onChange = { [weak self] busy, failed in DispatchQueue.main.async { self?.saving = busy; self?.unsaved = failed } }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let d = note.object as? AVCaptureDevice, d.modelID.hasPrefix("UVC") else { return }
                // The helper taking over looks like an unplug.
                if !usingButton { connect() }
            }
        }
        connect()
    }

    // MARK: Video

    /// USB when it's plugged in, otherwise the microscope's Wi-Fi.
    func connect(button: Bool = false) {
        source?.stop()
        usingButton = false
        let new: VideoSource
        if let camera = USBSource.cameras().first {
            sizes = USBSource.sizes(camera)
            sourceName = "USB"
            battery = nil
            hasButton = ButtonSource.supports(camera.modelID)
            if button {
                usingButton = true
                let b = ButtonSource(width: chosenWidth)
                b.onPress = { [weak self] in DispatchQueue.main.async { self?.photo() } }
                b.onEnd = { [weak self, weak b] problem in DispatchQueue.main.async {
                    guard let self, let b, self.source === b else { return }
                    if let problem { self.report(problem) }
                    self.connect()
                } }
                new = b
            } else {
                new = USBSource(camera, width: Int32(chosenWidth))
            }
        } else {
            sizes = []
            hasButton = false
            sourceName = "Wi-Fi"
            let wifi = WiFiSource()
            wifi.onBattery = { b in DispatchQueue.main.async { self.battery = b } }
            new = wifi
        }
        status = "Connecting…"
        new.onStatus = { [weak self, weak new] text in DispatchQueue.main.async { if self?.source === new { self?.status = text } } }
        new.onFrame = { [weak self, weak new] image in self?.queue.async { if self?.source === new { self?.receive(image) } } }
        source = new
        new.start()
    }

    func setCameraWidth(_ w: Int) {
        cameraWidth = w
        objectWillChange.send()
        if let b = source as? ButtonSource { b.setWidth(w) } else { connect() }
    }

    private func receive(_ image: CIImage) {
        guard !paused else { return }
        raw = image
        let now = Date()
        times = times.filter { now.timeIntervalSince($0) < 1 } + [now]
        show()
        let out = current.apply(image)
        recorder?.add(out)
        if scanning, !scanBusy { scanBusy = true; feedScan(current.apply(image, overlays: false)) }
        if stacking, !scanBusy { scanBusy = true; feedStack(current.apply(image, overlays: false)) }
        if seekingUp, !scanBusy { scanBusy = true; feedUp(current.apply(image, overlays: false)) }
        let rate = times.count, size = out.extent.size
        DispatchQueue.main.async {
            if self.status != nil { self.status = nil }
            if self.size != size { self.size = size }
            if abs(self.fps - rate) > 1 { self.fps = rate }
        }
    }

    private func show() { if let raw { display.show(current.apply(raw)) } }
    private func place() { display.place(zoom: zoom, pan: pan); queue.async { self.show() } }

    /// Where the picture sits in a view of this size.
    func frame(in view: CGSize) -> CGRect { FrameView.fit(size, in: view, zoom: zoom, pan: pan) }

    func zoom(by factor: Double, at point: CGPoint? = nil, in view: CGSize = .zero) {
        let new = min(20, max(1, zoom * factor)), change = new / zoom
        if let point {
            let dx = point.x - view.width / 2, dy = point.y - view.height / 2
            pan = CGSize(width: dx - (dx - pan.width) * change, height: dy - (dy - pan.height) * change)
        } else { pan = CGSize(width: pan.width * change, height: pan.height * change) }
        zoom = new
        if new == 1 { pan = .zero }
    }

    // MARK: Photos and video

    private func newFile(_ kind: String, _ ext: String) throws -> URL {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        return Self.folder.appendingPathComponent("\(kind) \(f.string(from: Date())).\(ext)")
    }

    func report(_ text: String, _ file: URL? = nil) {
        DispatchQueue.main.async {
            withAnimation { self.toast = (text, file) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { withAnimation { if self.toast?.text == text { self.toast = nil } } }
        }
    }

    func photo() {
        queue.async { [self] in
            guard let raw else { return report("No picture yet") }
            let image = current.apply(raw)
            guard let cg = context.createCGImage(image, from: image.extent), let data = encode(cg, "public.png") else { return report("Couldn't take the photo") }
            do {
                let url = try newFile("Photo", "png")
                try data.write(to: url)
                report("Photo saved", url)
            } catch { report("Couldn't save: \(error.localizedDescription)") }
        }
    }

    func toggleRecording() {
        queue.async { [self] in
            if let r = recorder {
                recorder = nil
                DispatchQueue.main.async { self.recordingSince = nil }
                r.finish { self.report($0 == nil ? "Video saved" : "Recording failed: \($0!)", $0 == nil ? r.url : nil) }
            } else if let raw {
                do {
                    recorder = try Recorder(newFile("Video", "mp4"), current.apply(raw).extent.size, context)
                    DispatchQueue.main.async { self.recordingSince = Date() }
                } catch { report("Couldn't start recording: \(error.localizedDescription)") }
            }
        }
    }

    // MARK: Scanning

    func startScan() {
        guard !capturing, size != .zero else { return }
        frozen = false
        if findingUp { findingUp = false }
        scan = ScanView(aspect: size.height / size.width)
        scanQueue.async { self.stitcher = Stitcher() }
        queue.async { self.scanning = true }
    }

    private func feedUp(_ image: CIImage) {
        let s = 640 / image.extent.width
        guard let small = context.createCGImage(image.transformed(by: .init(scaleX: s, y: s)), from: CGRect(x: 0, y: 0, width: 640, height: (image.extent.height * s).rounded(.down)))
        else { scanBusy = false; return }
        scanQueue.async { [self] in
            defer { queue.async { self.scanBusy = false } }
            guard let u = stitcher?.add(small), hypot(u.pose.x, u.pose.y) > 160 else { return }
            DispatchQueue.main.async {
                guard self.findingUp else { return }
                self.findingUp = false
                let (picture, off) = self.picture.turned(up: u.pose.x, u.pose.y)
                self.picture = picture
                let clockwise = (off > 0) != (picture.mirror != picture.flip)
                self.report(abs(off) < 10 ? "Up is set" : "Up is set. To match exactly, turn the microscope \(Int(abs(off)))° \(clockwise ? "clockwise" : "anticlockwise")")
            }
        }
    }

    private func feedScan(_ image: CIImage) {
        let extent = image.extent, s = min(1, 1280 / extent.width)
        let small = image.transformed(by: .init(scaleX: s, y: s))
        guard let live = context.createCGImage(small, from: CGRect(x: 0, y: 0, width: 1280 * min(1, extent.width / 1280), height: (extent.height * s).rounded(.down)))
        else { scanBusy = false; return }
        scanQueue.async { [self] in
            defer { queue.async { self.scanBusy = false } }
            guard let stitcher else { return }
            let u = stitcher.add(live, fullSize: extent.size) { self.context.createCGImage(image, from: extent) }
            let map = u.added ? stitcher.canvas?.makeImage() : nil
            let rect = stitcher.canvasRect, kept = stitcher.frames.map(\.pose)
            DispatchQueue.main.async {
                guard self.scan != nil else { return }
                if let map { self.scan!.map = map; self.scan!.rect = rect }
                self.scan!.live = live; self.scan!.pose = u.pose; self.scan!.points = u.points; self.scan!.state = u.state; self.scan!.kept = kept
            }
        }
    }

    func endScan(save: Bool) {
        queue.async { self.scanning = false }
        scan = nil
        scanQueue.async { [self] in
            if save, let stitcher { saver.save { self.writeScan(stitcher) } }
            stitcher = nil
        }
    }

    // MARK: Focus stack

    func startStack() {
        guard !capturing, size != .zero else { return }
        frozen = false
        if findingUp { findingUp = false }
        stack = StackView()
        let s = size
        scanQueue.async { self.focus = FocusStack(width: Int(s.width), height: Int(s.height)) }
        queue.async { self.stacking = true }
    }

    private func feedStack(_ image: CIImage) {
        guard let frame = context.createCGImage(image, from: image.extent) else { scanBusy = false; return }
        scanQueue.async { [self] in
            defer { queue.async { self.scanBusy = false } }
            guard let focus else { return }
            let state = focus.add(frame), result = focus.image, count = focus.count
            DispatchQueue.main.async { if self.stack != nil { self.stack = StackView(image: result, live: frame, count: count, state: state) } }
        }
    }

    func endStack(save: Bool) {
        queue.async { self.stacking = false }
        stack = nil
        scanQueue.async { [self] in
            if save, let focus { saver.save { self.writeStack(focus) } }
            focus = nil
        }
    }

    private static let kept = "It's kept until you quit: choose Microscope > Try Saving Again."

    private func writeStack(_ focus: FocusStack) -> Bool {
        guard let image = focus.image, let data = encode(image, "public.png") else { report("Couldn't build the focus stack. \(Self.kept)"); return false }
        do {
            let url = try newFile("Focus stack", "png")
            try data.write(to: url)
            report("Focus stack saved", url)
            return true
        } catch { report("Couldn't save: \(error.localizedDescription) \(Self.kept)"); return false }
    }

    private func writeScan(_ stitcher: Stitcher) -> Bool {
        guard let result = stitcher.render(), let data = encode(result.image, "public.jpeg", quality: 0.95) else { report("Couldn't build the scan. \(Self.kept)"); return false }
        do {
            let url = try newFile("Scan", "jpg")
            try data.write(to: url)
            let shrunk = result.scale < 0.99 ? ", shrunk to \(Int(result.scale * 100))% to fit in memory" : ""
            report("Scan saved: \(result.image.width) × \(result.image.height)\(shrunk)", url)
            return true
        } catch { report("Couldn't save: \(error.localizedDescription) \(Self.kept)"); return false }
    }

    /// Quitting must not lose a recording or a scan.
    func saveBeforeQuit() {
        queue.sync { scanning = false; stacking = false }
        scanQueue.sync {
            if let stitcher, stitcher.frames.count > 1 { saver.save { self.writeScan(stitcher) } }
            if let focus, focus.count > 1 { saver.save { self.writeStack(focus) } }
        }
        saver.finish()
        let done = DispatchSemaphore(value: 0)
        queue.sync { if let r = recorder { recorder = nil; r.finish { _ in done.signal() } } else { done.signal() } }
        _ = done.wait(timeout: .now() + 10)
        source?.stop()
    }
}

/// Writes frames to an MP4 with their real timing.
final class Recorder {
    let url: URL
    private let writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let context: CIContext, size: CGSize, start = CACurrentMediaTime()

    init(_ url: URL, _ full: CGSize, _ context: CIContext) throws {
        self.url = url; self.context = context
        size = CGSize(width: Int(full.width) / 2 * 2, height: Int(full.height) / 2 * 2)
        writer = try AVAssetWriter(url: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        input.expectsMediaDataInRealTime = true
        adaptor = .init(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height, kCVPixelBufferMetalCompatibilityKey as String: true])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
    }

    func add(_ image: CIImage) {
        // Turning the picture mid-recording changes its shape, so fit it back into the original one.
        let s = min(size.width / image.extent.width, size.height / image.extent.height)
        let fitted = image.transformed(by: .init(scaleX: s, y: s))
        guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        context.render(fitted.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))), to: buffer)
        adaptor.append(buffer, withPresentationTime: CMTime(seconds: CACurrentMediaTime() - start, preferredTimescale: 600))
    }

    func finish(_ done: @escaping (String?) -> Void) {
        input.markAsFinished()
        writer.finishWriting { [writer] in done(writer.status == .completed ? nil : writer.error?.localizedDescription ?? "unknown error") }
    }
}

/// Draws frames straight to the screen with Metal.
final class FrameView: NSView {
    private let metal = CAMetalLayer()
    private let commands: MTLCommandQueue
    private let context: CIContext
    private let lock = NSLock()
    private var zoom = 1.0, pan = CGSize.zero, scale = 2.0, area = CGSize.zero

    init() {
        let device = MTLCreateSystemDefaultDevice()!
        commands = device.makeCommandQueue()!
        context = CIContext(mtlCommandQueue: commands, options: [.cacheIntermediates: false])
        super.init(frame: .zero)
        metal.device = device
        metal.framebufferOnly = false
        metal.pixelFormat = .bgra8Unorm
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        wantsLayer = true
        layer = metal
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        lock.withLock { scale = Double(window?.backingScaleFactor ?? 2); area = bounds.size }
        metal.contentsScale = window?.backingScaleFactor ?? 2
        metal.drawableSize = CGSize(width: bounds.width * metal.contentsScale, height: bounds.height * metal.contentsScale)
    }
    func place(zoom: Double, pan: CGSize) { lock.withLock { self.zoom = zoom; self.pan = pan } }

    static func fit(_ image: CGSize, in view: CGSize, zoom: Double, pan: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0 else { return CGRect(origin: .zero, size: view) }
        let s = min(view.width / image.width, view.height / image.height) * zoom
        let w = image.width * s, h = image.height * s
        return CGRect(x: (view.width - w) / 2 + pan.width, y: (view.height - h) / 2 + pan.height, width: w, height: h)
    }

    func show(_ image: CIImage) {
        let (z, p, s, a) = lock.withLock { (zoom, pan, scale, area) }
        guard a.width > 0, let drawable = metal.nextDrawable(), let buffer = commands.makeCommandBuffer() else { return }
        let r = Self.fit(image.extent.size, in: a, zoom: z, pan: p), k = r.width * s / image.extent.width
        let whole = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
        let placed = image.samplingLinear().transformed(by: .init(translationX: r.minX * s, y: whole.height - r.maxY * s).scaledBy(x: k, y: k))
        context.render(placed.composited(over: CIImage(color: .black).cropped(to: whole)), to: drawable.texture, commandBuffer: buffer,
                       bounds: whole, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        buffer.present(drawable)
        buffer.commit()
    }
}
