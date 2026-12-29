import CoreImage
import Darwin
import Foundation

/// USB video plus the microscope's own capture button, through the admin helper (Helper/helper.c).
final class ButtonSource: VideoSource {
    var onFrame: ((CIImage) -> Void)?
    var onStatus: ((String) -> Void)?
    var onPress: (() -> Void)?
    /// The helper has ended. The text is nil if the person cancelled the password prompt.
    var onEnd: ((String?) -> Void)?
    private let lock = NSLock()
    private var width: Int, app: Int32 = -1, stopped = false, helper: Process?

    static func supports(_ modelID: String) -> Bool { modelID.contains("VendorID_6975 ProductID_8194") }

    init(width: Int) { self.width = width }

    func start() { Thread.detachNewThread { [self] in run() } }
    func stop() {
        lock.withLock {
            stopped = true
            if app >= 0 { shutdown(app, SHUT_RDWR) } else { helper?.terminate() }
        }
    }
    func setWidth(_ w: Int) { lock.withLock { width = w; sendSize() } }
    /// The microscope's own numbers for its picture sizes.
    private func sendSize() {
        guard app >= 0 else { return }
        var n = UInt8([1920: 1, 3840: 2, 2048: 3, 1280: 4][width] ?? 1)
        write(app, &n, 1)
    }

    private func run() {
        let path = NSTemporaryDirectory() + "mc-\(UUID().uuidString.prefix(8)).sock"
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: path.utf8.prefix($0.count - 1)) }
        let door = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(door); unlink(path) }
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0, listen(door, 1) == 0 else { onEnd?("Couldn't start the button helper"); return }

        let p = Process(), errors = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "on run a", "-e", "do shell script quoted form of item 1 of a & space & quoted form of item 2 of a with prompt \"MicroscopeConnect needs to take over the microscope to use its capture button.\" with administrator privileges", "-e", "end run",
                       Bundle.main.bundlePath + "/Contents/MacOS/microscope-helper", path]
        p.standardError = errors
        p.standardOutput = FileHandle.nullDevice
        onStatus?("Waiting for your password…")
        do { try lock.withLock { if !stopped { try p.run(); helper = p } } } catch { onEnd?(error.localizedDescription); return }

        var f = pollfd(fd: door, events: Int16(POLLIN), revents: 0)
        while p.isRunning, !lock.withLock({ stopped }), poll(&f, 1, 200) == 0 {}
        if f.revents & Int16(POLLIN) != 0 {
            let fd = accept(door, nil, nil)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            let go = lock.withLock { () -> Bool in app = fd; sendSize(); return !stopped }
            onStatus?("Starting video…")
            if go { receive(from: fd) }
            lock.withLock { app = -1 }
            close(fd)
        }
        guard helper != nil else { return }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        onEnd?(text.contains("-128") ? nil : text.isEmpty ? "The microscope was disconnected" : text.components(separatedBy: "execution error: ").last!.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Reads messages until the helper closes the connection.
    func receive(from fd: Int32) {
        func take(_ n: Int) -> Data? {
            var d = Data(count: n), at = 0
            while at < n {
                let got = d.withUnsafeMutableBytes { read(fd, $0.baseAddress! + at, n - at) }
                if got <= 0 { return nil }
                at += got
            }
            return d
        }
        while let head = take(5) {
            let n = (1...4).reduce(0) { $0 | Int(head[$1]) << (8 * ($1 - 1)) }
            guard n > 0, n <= 8 << 20, let body = take(n) else { return }
            if head[0] == UInt8(ascii: "B") { if body[0] == 1 { onPress?() } }
            else if let image = CIImage(data: body) { onFrame?(image) }
        }
    }
}
