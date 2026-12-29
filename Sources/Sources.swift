import AVFoundation
import CoreImage
import Darwin

/// Where video comes from. Frames arrive on a background queue.
protocol VideoSource: AnyObject {
    var onFrame: ((CIImage) -> Void)? { get set }
    var onStatus: ((String) -> Void)? { get set }
    func start()
    func stop()
}

/// Rebuilds JPEGs from the microscope's UDP packets.
/// Header: frame number (2 bytes, little endian), packet count, packet index, 4 unused bytes. Then up to 1442 bytes of JPEG.
struct FrameAssembler {
    private var parts: [Int: [Int: Data]] = [:]

    mutating func add(_ packet: Data) -> Data? {
        let b = [UInt8](packet.prefix(8))
        guard b.count == 8, packet.count > 8, b[2] > 0, b[3] < b[2] else { return nil }
        let frame = Int(b[0]) | Int(b[1]) << 8, count = Int(b[2])
        parts[frame, default: [:]][Int(b[3])] = packet.dropFirst(8)
        // Frames more than 3 behind lost a packet and will never finish. The counter wraps at 65536.
        parts = parts.filter { ((frame - $0.key) & 0xffff) < 4 }
        guard let got = parts[frame], got.count == count else { return nil }
        parts[frame] = nil
        let jpeg = (0..<count).reduce(into: Data()) { $0.append(got[$1]!) }
        guard let start = jpeg.range(of: Data([0xff, 0xd8])) else { return nil }
        return jpeg.subdata(in: start.lowerBound..<jpeg.endIndex)
    }
}

final class WiFiSource: VideoSource {
    var onFrame: ((CIImage) -> Void)?
    var onStatus: ((String) -> Void)?
    var onBattery: ((Int) -> Void)?
    private var running = false
    private let host: String?
    private static let subnets = ["192.168.29.", "192.168.33."]
    private static let otherSubnets = ["192.168.25.", "192.168.26.", "192.168.27.", "192.168.28.", "192.168.30.", "192.168.31.", "192.168.32.", "192.168.34.", "192.168.35."]

    /// `host` is only given by tests; normally the address comes from the network the Mac is on.
    init(host: String? = nil) { self.host = host }

    /// Checks every network adapter, so the Mac can be online through Ethernet or a phone at the same time.
    static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { entry in
            guard let a = entry?.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) else { return nil }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(a, socklen_t(a.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
            return String(cString: name)
        }
    }

    static func find(in list: [String]) -> (host: String?, unsupported: String?) {
        func gateway(_ nets: [String]) -> String? {
            nets.first { n in list.contains { $0.hasPrefix(n) } }.map { $0 + "1" }
        }
        return (gateway(subnets), gateway(otherSubnets))
    }

    func start() {
        running = true
        Thread.detachNewThread { [self] in run() }
    }
    func stop() { running = false }

    private func open(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var on: Int32 = 1, buffer: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, 4)
        var a = Self.address("0.0.0.0", port)
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        if ok != 0 { close(fd); return -1 }
        return fd
    }

    private static func address(_ ip: String, _ port: UInt16) -> sockaddr_in {
        sockaddr_in(sin_len: 16, sin_family: UInt8(AF_INET), sin_port: port.bigEndian,
                    sin_addr: in_addr(s_addr: inet_addr(ip)), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    }

    private func run() {
        while running {
            let found = host.map { ($0, nil) } ?? Self.find(in: Self.addresses())
            guard let cam = found.0 else {
                onStatus?(found.1.map { "This microscope (\($0)) uses a video format MicroscopeConnect can't read yet" }
                    ?? "Join the HD-Microscope Wi-Fi network, or plug in USB")
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            let video = open(10900)
            let control = open(host == nil ? 20000 : 0)
            if video < 0 || control < 0 {
                onStatus?("Another app is using the microscope. Quit Camscope.")
                [video, control].forEach { if $0 >= 0 { close($0) } }
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            onStatus?("Waiting for video from \(cam)…")
            stream(video, control, cam)
            close(video); close(control)
        }
    }

    private func stream(_ video: Int32, _ control: Int32, _ cam: String) {
        var to = Self.address(cam, 20000)
        func send(_ bytes: [UInt8]) {
            let m = Array("JHCMD".utf8) + bytes
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(control, m, m.count, 0, $0, 16) } }
        }
        var assembler = FrameAssembler(), buffer = [UInt8](repeating: 0, count: 2048)
        var lastBeat = Date.distantPast, lastFrame = Date()
        defer { send([0xd0, 0x02]) }
        while running {
            // The microscope stops sending unless it hears this several times a second.
            if -lastBeat.timeIntervalSinceNow > 0.25 { send([0xd0, 0x01]); lastBeat = Date() }
            var fds = [pollfd(fd: video, events: Int16(POLLIN), revents: 0), pollfd(fd: control, events: Int16(POLLIN), revents: 0)]
            poll(&fds, 2, 100)
            for f in fds where f.revents & Int16(POLLIN) != 0 {
                var from = sockaddr_in(), size = socklen_t(16)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(f.fd, &buffer, 2048, 0, $0, &size) }
                }
                guard n > 0, from.sin_addr.s_addr == to.sin_addr.s_addr else { continue }
                if f.fd == control {
                    if n == 7, buffer.starts(with: Array("JHCMD".utf8)), buffer[5] == 0x10, buffer[6] & 0x10 != 0 { onBattery?(Int(buffer[6] & 0x0f)) }
                } else if let jpeg = assembler.add(Data(buffer[0..<n])), let image = CIImage(data: jpeg) {
                    lastFrame = Date()
                    onFrame?(image)
                }
            }
            if -lastFrame.timeIntervalSinceNow > 3 { onStatus?("No video. Is the microscope on?"); return }
        }
    }
}

/// The microscope in USB mode shows up as an ordinary camera.
final class USBSource: NSObject, VideoSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    var onFrame: ((CIImage) -> Void)?
    var onStatus: ((String) -> Void)?
    private let session = AVCaptureSession()
    /// Shared, so an old session has fully stopped before the next one sets the camera size.
    private static let control = DispatchQueue(label: "usb control")
    private let queue = DispatchQueue(label: "usb frames")
    let device: AVCaptureDevice

    private let width: Int32

    init(_ device: AVCaptureDevice, width: Int32) { self.device = device; self.width = width }

    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .filter { !$0.isContinuityCamera && $0.modelID.hasPrefix("UVC") }
    }

    /// Picture sizes the camera offers, largest first.
    static func sizes(_ d: AVCaptureDevice) -> [CMVideoDimensions] {
        d.formats.map(\.formatDescription.dimensions).sorted { $0.width * $0.height > $1.width * $1.height }
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [self] ok in
            guard ok else { onStatus?("Allow camera access in System Settings > Privacy & Security > Camera"); return }
            Self.control.async { [self] in
                guard !stopped else { return }
                do {
                    let output = AVCaptureVideoDataOutput()
                    output.alwaysDiscardsLateVideoFrames = true
                    output.setSampleBufferDelegate(self, queue: queue)
                    session.beginConfiguration()
                    session.addInput(try AVCaptureDeviceInput(device: device))
                    session.addOutput(output)
                    session.commitConfiguration()
                    session.startRunning()
                    // Set after startRunning, which would otherwise reset it.
                    let best = device.formats.first { $0.formatDescription.dimensions.width == width }
                    if let best, best != device.activeFormat { try device.lockForConfiguration(); device.activeFormat = best; device.unlockForConfiguration() }
                } catch { onStatus?("Couldn't open \(device.localizedName): \(error.localizedDescription)") }
            }
        }
    }
    private var stopped = false
    func stop() { Self.control.async { [self] in stopped = true; session.stopRunning() } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pixels = CMSampleBufferGetImageBuffer(sample) { onFrame?(CIImage(cvPixelBuffer: pixels)) }
    }
}
