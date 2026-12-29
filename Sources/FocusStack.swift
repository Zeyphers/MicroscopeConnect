import CoreGraphics
import Foundation

/// Combines frames taken at different focus into one picture that is sharp all over, live.
/// Every pixel is an average of all frames, weighted so heavily towards the sharpest that the rest barely count.
final class FocusStack {
    enum State { case stacking, moved, lost }
    private let tracker = Stitcher()
    private let w: Int, h: Int
    /// Red, green, blue and weight for each pixel.
    private var sums: [Float]
    private var stacked: Stitcher.Look?, previous: Stitcher.Look?
    private var pose = Pose()
    private var grain = Float.infinity
    private(set) var image: CGImage?
    private(set) var count = 0

    init(width: Int, height: Int) {
        (w, h) = (width, height)
        sums = .init(repeating: 0, count: w * h * 4)
        // Turning the focus wheel changes the size a tiny bit per frame, and it all counts.
        tracker.ignoresTinySizeChanges = false
    }

    func add(_ frame: CGImage) -> State {
        guard frame.width == w, frame.height == h else { return .lost }
        let look = tracker.look(at: frame)
        if let stacked, let previous {
            // The stack is the better match because it doesn't drift. The last frame helps where nothing in the stack is sharp yet.
            guard let found = tracker.match(stacked, look, guess: pose)?.pose ?? tracker.match(previous, look, guess: Pose()).map({ pose * $0.pose }) else { return .lost }
            guard hypot(found.x, found.y) < Double(Stitcher.width) * 0.2 else { return .moved }
            pose = found
        }
        previous = look
        merge(frame)
        count += 1
        image = render()
        stacked = image.map(tracker.look)
        return .stacking
    }

    private static func context(_ w: Int, _ h: Int) -> CGContext {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }

    private static func rows(_ h: Int, _ body: @escaping (Int) -> Void) {
        let bands = 16
        DispatchQueue.concurrentPerform(iterations: bands) { b in for y in h * b / bands..<h * (b + 1) / bands { body(y) } }
    }

    private func merge(_ frame: CGImage) {
        let (w, h) = (w, h), c = Self.context(w, h)
        c.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = UncheckedBox(c.data!.assumingMemoryBound(to: UInt8.self))

        // Local contrast at the finest scale the lens resolves, averaged over a small area.
        var gray = [Float](repeating: 0, count: w * h), edges = gray
        let step = max(1, w / 960)
        gray.withUnsafeMutableBufferPointer { g in
            let g = UncheckedBox(g.baseAddress!)
            Self.rows(h) { y in for x in 0..<w { let i = y * w + x; g.value[i] = 0.3 * Float(px.value[i * 4]) + 0.59 * Float(px.value[i * 4 + 1]) + 0.11 * Float(px.value[i * 4 + 2]) } }
        }
        // Without this, grain counts as detail and blurry frames weigh nearly as much as sharp ones.
        gray = Gray.blur(gray, w, h, step)
        gray.withUnsafeMutableBufferPointer { g in
            let g = UncheckedBox(g.baseAddress!)
            edges.withUnsafeMutableBufferPointer { e in
                let e = UncheckedBox(e.baseAddress!)
                Self.rows(h) { y in
                    let up = max(0, y - step) * w, down = min(h - 1, y + step) * w
                    for x in 0..<w {
                        let m = 2 * g.value[y * w + x]
                        e.value[y * w + x] = abs(m - g.value[y * w + max(0, x - step)] - g.value[y * w + min(w - 1, x + step)]) + abs(m - g.value[up + x] - g.value[down + x])
                    }
                }
            }
        }
        let sharp = Gray.blur(edges, w, h, max(3, w / 140))
        // The plainest parts of the blurriest frame show how much grain is left.
        let sample = stride(from: 0, to: w * h, by: 101).map { sharp[$0] }.sorted()
        grain = min(grain, sample[sample.count / 20])
        let floor = grain * 1.05

        // Look up where each pixel of the stack falls in this frame.
        let k = Double(w) / Double(Stitcher.width), inv = pose.inverse
        let ux = Float(inv.s * cos(inv.a)), uy = Float(inv.s * sin(inv.a))
        let ox = Float(inv.x * k + Double(w) / 2), oy = Float(inv.y * k + Double(h) / 2)
        sums.withUnsafeMutableBufferPointer { s in
            sharp.withUnsafeBufferPointer { e in
                let s = UncheckedBox(s.baseAddress!), e = UncheckedBox(e.baseAddress!)
                Self.rows(h) { y in
                    let dy = Float(y) - Float(h) / 2
                    for x in 0..<w {
                        let dx = Float(x) - Float(w) / 2
                        let fx = ox + ux * dx - uy * dy, fy = oy + uy * dx + ux * dy
                        guard fx >= 0, fy >= 0, fx < Float(w - 1), fy < Float(h - 1) else { continue }
                        let ix = Int(fx), iy = Int(fy), tx = fx - Float(ix), ty = fy - Float(iy), i = iy * w + ix
                        let a = (1 - tx) * (1 - ty), b = tx * (1 - ty), c = (1 - tx) * ty, d = tx * ty
                        let detail = max(0, e.value[i] - floor) + 0.05, v = detail * detail, weight = v * v * v, o = (y * w + x) * 4
                        for n in 0..<3 {
                            let j = i * 4 + n, p = px.value
                            s.value[o + n] += weight * (a * Float(p[j]) + b * Float(p[j + 4]) + c * Float(p[j + w * 4]) + d * Float(p[j + w * 4 + 4]))
                        }
                        s.value[o + 3] += weight
                    }
                }
            }
        }
    }

    private func render() -> CGImage? {
        let (w, h) = (w, h), c = Self.context(w, h), out = UncheckedBox(c.data!.assumingMemoryBound(to: UInt8.self))
        sums.withUnsafeBufferPointer { s in
            let s = UncheckedBox(s.baseAddress!)
            Self.rows(h) { y in
                for i in y * w..<(y + 1) * w {
                    let k = 1 / max(s.value[i * 4 + 3], 1e-9)
                    for n in 0..<3 { out.value[i * 4 + n] = UInt8(min(255, s.value[i * 4 + n] * k + 0.5)) }
                }
            }
        }
        return c.makeImage()
    }
}
