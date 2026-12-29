import Accelerate
import CoreGraphics
import Foundation
import ImageIO

/// Position, rotation and size of a frame on the map. One unit is one pixel of the 640-wide tracking image.
/// Size changes a little whenever the microscope's height or focus does.
struct Pose: Equatable {
    var x = 0.0, y = 0.0, a = 0.0, s = 1.0
    func apply(_ px: Double, _ py: Double) -> (Double, Double) {
        (x + s * (cos(a) * px - sin(a) * py), y + s * (sin(a) * px + cos(a) * py))
    }
    static func * (l: Pose, r: Pose) -> Pose {
        let p = l.apply(r.x, r.y)
        return Pose(x: p.0, y: p.1, a: l.a + r.a, s: l.s * r.s)
    }
    var inverse: Pose { Pose(x: -(cos(a) * x + sin(a) * y) / s, y: (sin(a) * x - cos(a) * y) / s, a: -a, s: 1 / s) }
    func distance(_ o: Pose) -> Double { hypot(x - o.x, y - o.y) }
}

/// Grayscale image used for tracking.
struct Gray {
    let w: Int, h: Int
    var p: [Float]

    init(_ image: CGImage, width: Int) {
        w = width
        h = max(1, image.height * width / image.width)
        let (w, h) = (w, h)
        var bytes = [UInt8](repeating: 0, count: w * h)
        bytes.withUnsafeMutableBytes {
            let c = CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            c.interpolationQuality = .medium
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        p = vDSP.integerToFloatingPoint(bytes, floatingPointType: Float.self)
    }

    /// How crisp the picture is, independent of brightness. Used to skip blurry frames.
    var sharpness: Float {
        var sum: Float = 0
        for y in stride(from: 1, to: h - 1, by: 2) {
            for x in stride(from: 1, to: w - 1, by: 2) {
                let i = y * w + x
                let l = 4 * p[i] - p[i - 1] - p[i + 1] - p[i - w] - p[i + w]
                sum += l * l
            }
        }
        let mean = vDSP.mean(p)
        return sum / Float(w * h / 4) / max(1, mean * mean) * 1000
    }

    /// Average of the square around each pixel.
    static func blur(_ p: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        var across = p, out = p
        p.withUnsafeBufferPointer { p in across.withUnsafeMutableBufferPointer { across in out.withUnsafeMutableBufferPointer { out in
            for y in 0..<h {
                let o = y * w
                var sum = p[o] * Float(r + 1)
                for x in 0..<r { sum += p[o + min(x, w - 1)] }
                for x in 0..<w {
                    sum += p[o + min(x + r, w - 1)]
                    across[o + x] = sum
                    sum -= p[o + max(x - r, 0)]
                }
            }
            var sums = [Float](repeating: 0, count: w)
            for x in 0..<w { sums[x] = across[x] * Float(r + 1) }
            for y in 0..<r { for x in 0..<w { sums[x] += across[min(y, h - 1) * w + x] } }
            let k = 1 / Float((2 * r + 1) * (2 * r + 1))
            sums.withUnsafeMutableBufferPointer { sums in
                for y in 0..<h {
                    let new = min(y + r, h - 1) * w, old = max(y - r, 0) * w, o = y * w
                    for x in 0..<w {
                        sums[x] += across[new + x]
                        out[o + x] = sums[x] * k
                        sums[x] -= across[old + x]
                    }
                }
            }
        } } }
        return out
    }

    /// Evens out light and contrast and removes grain, so soft, dim or unevenly lit pictures track like crisp ones.
    /// The light moves with the microscope, so left alone it looks like something that never moves.
    func evened(radius r: Int) -> Gray {
        var g = self
        g.p = Self.blur(p, w, h, 1)
        let mean = Self.blur(g.p, w, h, r), square = Self.blur(vDSP.square(g.p), w, h, r)
        for i in g.p.indices { g.p[i] = (g.p[i] - mean[i]) / (max(0, square[i] - mean[i] * mean[i]).squareRoot() + 2) * 40 }
        return g
    }

    var half: Gray {
        var g = Gray(w: w / 2, h: h / 2)
        for y in 0..<g.h { for x in 0..<g.w {
            let i = y * 2 * w + x * 2
            g.p[y * g.w + x] = (p[i] + p[i + 1] + p[i + w] + p[i + w + 1]) / 4
        } }
        return g
    }
    private init(w: Int, h: Int) { self.w = w; self.h = h; p = .init(repeating: 0, count: w * h) }
}

/// Finds the shift between two small images even when they are far apart.
final class PhaseCorrelator {
    static let n = 256
    private let log2n = vDSP_Length(8)
    private let fft = vDSP_create_fftsetup(8, FFTRadix(kFFTRadix2))!
    deinit { vDSP_destroy_fftsetup(fft) }

    struct Spectrum { var re: [Float], im: [Float] }

    func spectrum(_ g: Gray) -> Spectrum {
        let n = Self.n, mean = vDSP.mean(g.p)
        var s = Spectrum(re: .init(repeating: 0, count: n * n), im: .init(repeating: 0, count: n * n))
        for y in 0..<min(g.h, n) {
            // Fading the edges stops the picture's border from looking like a feature.
            let wy = min(1, Float(min(y, g.h - 1 - y)) / 16)
            for x in 0..<min(g.w, n) {
                s.re[y * n + x] = (g.p[y * g.w + x] - mean) * wy * min(1, Float(min(x, g.w - 1 - x)) / 16)
            }
        }
        transform(&s, FFTDirection(kFFTDirection_Forward))
        return s
    }

    private func transform(_ s: inout Spectrum, _ dir: FFTDirection) {
        s.re.withUnsafeMutableBufferPointer { r in
            s.im.withUnsafeMutableBufferPointer { i in
                var c = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft2d_zip(fft, &c, 1, 0, log2n, log2n, dir)
            }
        }
    }

    /// Where `b` sits relative to `a`, in small-image pixels, with a 0...1 match score.
    func shift(_ a: Spectrum, _ b: Spectrum, _ ga: Gray, _ gb: Gray) -> (dx: Int, dy: Int, score: Float) {
        let n = Self.n
        var c = a
        for i in 0..<n * n {
            let re = a.re[i] * b.re[i] + a.im[i] * b.im[i], im = a.im[i] * b.re[i] - a.re[i] * b.im[i]
            let m = 1 / (sqrt(re * re + im * im) + 1e-3)
            c.re[i] = re * m; c.im[i] = im * m
        }
        transform(&c, FFTDirection(kFFTDirection_Inverse))
        var best = (dx: 0, dy: 0, score: Float(-1))
        for _ in 0..<3 {
            var peak: Float = 0, at: vDSP_Length = 0
            vDSP_maxvi(c.re, 1, &peak, &at, vDSP_Length(n * n))
            let px = Int(at) % n, py = Int(at) / n
            // The FFT wraps around, so each peak stands for up to four shifts. Test each against the pixels.
            for dx in [px, px - n] {
                for dy in [py, py - n] {
                    let s = Self.overlapScore(ga, gb, dx, dy)
                    if s > best.score { best = (dx, dy, s) }
                }
            }
            for y in -2...2 { for x in -2...2 { c.re[((py + y + n) % n) * n + (px + x + n) % n] = 0 } }
        }
        return best
    }

    private static func overlapScore(_ a: Gray, _ b: Gray, _ dx: Int, _ dy: Int) -> Float {
        let x0 = max(0, dx), x1 = min(a.w, b.w + dx), y0 = max(0, dy), y1 = min(a.h, b.h + dy)
        guard x1 - x0 > a.w / 5, y1 - y0 > a.h / 5 else { return -1 }
        var sa: Float = 0, sb: Float = 0, saa: Float = 0, sbb: Float = 0, sab: Float = 0, n: Float = 0
        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                let u = a.p[y * a.w + x], v = b.p[(y - dy) * b.w + x - dx]
                sa += u; sb += v; saa += u * u; sbb += v * v; sab += u * v; n += 1
            }
        }
        let va = saa - sa * sa / n, vb = sbb - sb * sb / n
        return va < n || vb < n ? -1 : (sab - sa * sb / n) / sqrt(va * vb)
    }
}

struct TrackPoint { var x: Double, y: Double, good: Bool }

/// Builds one large picture from overlapping frames, live.
/// Each frame is matched against the nearest saved frames instead of only the previous one, so errors don't pile up.
final class Stitcher {
    enum State: Equatable { case tracking, tooFast, blurry, plain, lost }
    struct Update {
        var state: State
        var pose: Pose
        var points: [TrackPoint]
        var added: Bool
        var redrawn: Bool
    }
    /// One frame, ready for matching: fine, coarse, and tiny for finding large shifts.
    struct Look {
        let fine: Gray, coarse: Gray, small: Gray, spectrum: PhaseCorrelator.Spectrum, sharp: Float
    }
    final class Keyframe {
        var pose: Pose
        let look: Look, full: Data, preview: Data
        /// Kept only to bridge a gap. Sharper frames are drawn over it.
        let soft: Bool
        init(pose: Pose, look: Look, full: Data, preview: Data, soft: Bool) {
            (self.pose, self.look, self.full, self.preview, self.soft) = (pose, look, full, preview, soft)
        }
    }

    static let width = 640, smallWidth = 200
    private(set) var frames: [Keyframe] = []
    private(set) var frameSize = CGSize.zero
    private var links: [(i: Int, j: Int, rel: Pose)] = []
    private let correlator = PhaseCorrelator()
    private var last: (look: Look, pose: Pose)?
    var ignoresTinySizeChanges = true
    private var velocity = (x: 0.0, y: 0.0)
    private var sharpnessHistory: [Float] = []
    private var searchFrom = 0

    // Live preview. Grows as the scan does, and drops to a lower scale once it gets big.
    private(set) var canvas: CGContext?
    private(set) var canvasRect = CGRect.zero
    private(set) var canvasScale = 1.0
    static let maxCanvas = 5000.0

    var heightUnits: Double { Double(Self.width) * frameSize.height / max(1, frameSize.width) }

    /// `image` is used for tracking and the live map. `full` is only asked for when the frame is kept.
    func add(_ image: CGImage, fullSize: CGSize? = nil, full: (() -> CGImage?)? = nil) -> Update {
        let size = fullSize ?? CGSize(width: image.width, height: image.height)
        if frames.isEmpty { frameSize = size }
        // A resolution change would break the geometry.
        guard size == frameSize else { return Update(state: .lost, pose: last?.pose ?? Pose(), points: [], added: false, redrawn: false) }
        let look = look(at: image)

        guard let previous = last else {
            guard hasDetail(look) else { return Update(state: .plain, pose: Pose(), points: [], added: false, redrawn: false) }
            guard save(image, full, look, Pose(), [], soft: false) else { return Update(state: .lost, pose: Pose(), points: [], added: false, redrawn: false) }
            last = (look, Pose())
            sharpnessHistory = [look.sharp]
            return Update(state: .tracking, pose: Pose(), points: [], added: true, redrawn: false)
        }

        // Where the frame probably is: measured from the last picture, or else carrying on at the same speed.
        let k = Double(Self.width) / Double(Self.smallWidth)
        let step = shift(previous.look, look)
        var guesses = [Pose(x: previous.pose.x + velocity.x, y: previous.pose.y + velocity.y, a: previous.pose.a, s: previous.pose.s), previous.pose]
        if step.score > 0.25 { guesses.insert(previous.pose * Pose(x: Double(step.dx) * k, y: Double(step.dy) * k), at: 0) }

        var found: (pose: Pose, points: [TrackPoint])?
        for guess in guesses where found == nil {
            for i in nearest(guess).prefix(2) where found == nil {
                if let m = match(frames[i].look, look, guess: frames[i].pose.inverse * guess) { found = (frames[i].pose * m.pose, m.points) }
            }
        }
        // The frame just before is closest and blurred the same way, so it often still matches in a fast move.
        if found == nil, step.score > 0.25, let m = match(previous.look, look, guess: Pose(x: Double(step.dx) * k, y: Double(step.dy) * k)) {
            found = (previous.pose * m.pose, m.points)
        }
        if found == nil {
            // Try the closest frames, then a few others each time so a lost scan can pick up anywhere.
            let others = (0..<min(12, frames.count)).map { (searchFrom + $0) % frames.count }
            searchFrom = (searchFrom + 12) % frames.count
            for i in nearest(guesses[0]).prefix(3) + others where found == nil {
                let s = shift(frames[i].look, look)
                guard s.score > 0.35 else { continue }
                for angle in [previous.pose.a - frames[i].pose.a, 0] where found == nil {
                    let g = Pose(x: Double(s.dx) * k, y: Double(s.dy) * k, a: angle)
                    if let m = match(frames[i].look, look, guess: g) { found = (frames[i].pose * m.pose, m.points) }
                }
            }
        }
        let typical = sharpnessHistory.sorted()[sharpnessHistory.count / 2]
        guard let found else {
            velocity = (0, 0)
            let state: State = look.sharp < typical * 0.4 ? .blurry : hasDetail(look) ? .lost : .plain
            return Update(state: state, pose: previous.pose, points: [], added: false, redrawn: false)
        }
        velocity = (found.pose.x - previous.pose.x, found.pose.y - previous.pose.y)
        last = (look, found.pose)
        // Every matched frame counts, so a soft area becomes the new normal instead of being refused for ever.
        sharpnessHistory.append(look.sharp)
        if sharpnessHistory.count > 60 { sharpnessHistory.removeFirst() }

        var update = Update(state: .tracking, pose: found.pose, points: found.points, added: false, redrawn: false)
        let soft = look.sharp < typical * 0.5
        if hypot(velocity.x, velocity.y) > Double(Self.width) * 0.15 { update.state = .tooFast }
        if soft { update.state = .blurry }
        func gap(_ f: [Keyframe]) -> Double { f.map { $0.pose.distance(found.pose) }.min() ?? .infinity }
        // A soft frame is only kept when the map would otherwise run out of overlap.
        guard soft ? gap(frames) > heightUnits * 0.42 : gap(frames.filter { !$0.soft }) > heightUnits * 0.28 else { return update }

        // Link to every overlapping frame. These links are what let a finished loop pull the map straight.
        var newLinks: [(Int, Pose)] = []
        for i in nearest(found.pose).prefix(8) {
            guard frames[i].pose.distance(found.pose) < heightUnits * 0.8 else { continue }
            if let m = match(frames[i].look, look, guess: frames[i].pose.inverse * found.pose) { newLinks.append((i, m.pose)) }
        }
        // Only the previous frame matched, so tie it to the nearest one by the measured move.
        if newLinks.isEmpty, let i = nearest(found.pose).first { newLinks = [(i, frames[i].pose.inverse * found.pose)] }
        let before = frames.map(\.pose)
        guard save(image, full, look, found.pose, newLinks, soft: soft) else { return update }
        update.added = true
        if newLinks.count > 1 {
            relax(iterations: 30)
            let shift = zip(before, frames).map { $0.distance($1.pose) }.max() ?? 0
            last!.pose = frames.last!.pose
            update.pose = frames.last!.pose
            pendingShift += shift
            if pendingShift > 5 { redraw(); update.redrawn = true }
        }
        return update
    }

    func look(at image: CGImage) -> Look {
        let raw = Gray(image, width: Self.width), small = Gray(image, width: Self.smallWidth).evened(radius: 12)
        return Look(fine: raw.evened(radius: 20), coarse: raw.half.evened(radius: 20), small: small, spectrum: correlator.spectrum(small), sharp: raw.sharpness)
    }
    private func shift(_ a: Look, _ b: Look) -> (dx: Int, dy: Int, score: Float) { correlator.shift(a.spectrum, b.spectrum, a.small, b.small) }
    private func hasDetail(_ l: Look) -> Bool { corners(l.coarse).count >= 12 }
    private func nearest(_ p: Pose) -> [Int] { frames.indices.sorted { frames[$0].pose.distance(p) < frames[$1].pose.distance(p) } }
    private var pendingShift = 0.0

    private func save(_ image: CGImage, _ full: (() -> CGImage?)?, _ look: Look, _ pose: Pose, _ to: [(Int, Pose)], soft: Bool) -> Bool {
        guard let whole = full.map({ $0() }) ?? image, let jpeg = encode(whole, "public.jpeg", quality: 0.93),
              let preview = encode(image, "public.jpeg", quality: 0.85) else { return false }
        frames.append(Keyframe(pose: pose, look: look, full: Self.onDisk(jpeg), preview: preview, soft: soft))
        links += to.map { ($0.0, frames.count - 1, $0.1) }
        draw(image, pose, soft: soft)
        return true
    }

    /// Keeps full-size frames out of memory. The file is unlinked at once, so macOS frees it when the scan ends or the app quits.
    private static func onDisk(_ d: Data) -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? d.write(to: url)) != nil else { return d }
        return (try? Data(contentsOf: url, options: .alwaysMapped)) ?? d
    }

    // MARK: Matching

    /// Strong corners, at most one per grid cell so they spread over the whole picture.
    private func corners(_ g: Gray) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        // The coarse picture needs smaller cells to get enough points.
        let coarse = g.w < Self.width, cell = coarse ? 36 : 64, m = coarse ? 14 : 24, gap = coarse ? 3 : 4
        g.p.withUnsafeBufferPointer { p in
            for cy in stride(from: m, to: g.h - m, by: cell) {
                for cx in stride(from: m, to: g.w - m, by: cell) {
                    var best: Float = 1200, at = (0, 0)
                    for y in stride(from: cy, to: min(cy + cell, g.h - m), by: gap) {
                        for x in stride(from: cx, to: min(cx + cell, g.w - m), by: gap) {
                            var xx: Float = 0, yy: Float = 0, xy: Float = 0
                            for v in stride(from: y - 4, through: y + 4, by: 2) {
                                for u in stride(from: x - 4, through: x + 4, by: 2) {
                                    let i = v * g.w + u, dx = p[i + 1] - p[i - 1], dy = p[i + g.w] - p[i - g.w]
                                    xx += dx * dx; yy += dy * dy; xy += dx * dy
                                }
                            }
                            // Smaller eigenvalue: high only where there is detail in both directions.
                            let e = (xx + yy) / 2 - sqrt((xx - yy) * (xx - yy) / 4 + xy * xy)
                            if e > best { best = e; at = (x, y) }
                        }
                    }
                    if at != (0, 0) { out.append(at) }
                }
            }
        }
        return out
    }

    /// Finds `b`'s exact position relative to `a`, starting from a rough guess. Returns nil unless enough points agree.
    /// Big shapes come first, because they survive blur and grain. Fine detail then sharpens the answer where there is any.
    func match(_ a: Look, _ b: Look, guess: Pose) -> (pose: Pose, points: [TrackPoint])? {
        var best = align(a.coarse, b.coarse, guess, radius: 9).flatMap { align(a.coarse, b.coarse, $0.pose, radius: 3) }
        // Zoomed out, the detail can be too small to survive in the coarse picture.
        if best == nil { best = align(a.fine, b.fine, guess, radius: 9) }
        guard let best, abs(best.pose.a - guess.a) < 0.3 else { return nil }
        return align(a.fine, b.fine, best.pose, radius: 3) ?? best
    }

    private func align(_ a: Gray, _ b: Gray, _ guess: Pose, radius: Int) -> (pose: Pose, points: [TrackPoint])? {
        // Poses are in 640-wide units whatever the picture's size.
        let k = Double(Self.width) / Double(b.w)
        let pairs: [Pair] = corners(b).compactMap { pt in
            let local = ((Double(pt.0) - Double(b.w) / 2) * k, (Double(pt.1) - Double(b.h) / 2) * k)
            let t = guess.apply(local.0, local.1)
            return search(a, b, pt, (t.0 / k + Double(a.w) / 2, t.1 / k + Double(a.h) / 2), radius, guess).map {
                (local, (($0.0 - Double(a.w) / 2) * k, ($0.1 - Double(a.h) / 2) * k))
            }
        }
        guard let (pose, keep) = consensus(pairs, tolerance: 1.2 + 0.6 * k) else { return nil }
        let good = keep.count { $0 }
        guard good >= 10, good * 2 >= pairs.count else { return nil }
        return (pose, zip(pairs, keep).map { TrackPoint(x: $0.b.0 / (Double(b.w) * k) + 0.5, y: $0.b.1 / (Double(b.h) * k) + 0.5, good: $1) })
    }
    private typealias Pair = (b: (Double, Double), a: (Double, Double))

    /// Looks for the 15x15 patch around `pt` in `a` near `at`. Sub-pixel result.
    private func search(_ a: Gray, _ b: Gray, _ pt: (Int, Int), _ at: (Double, Double), _ radius: Int, _ guess: Pose) -> (Double, Double)? {
        let r = 7, cx = Int(at.0.rounded()), cy = Int(at.1.rounded()), m = r + radius + 1
        guard cx >= m, cy >= m, cx < a.w - m, cy < a.h - m else { return nil }
        var patch = [Float](repeating: 0, count: 225)
        // Turn and size the patch to match, so tracking holds when the sample turns or the height changes.
        let c = cos(-guess.a) / guess.s, s = sin(-guess.a) / guess.s
        for v in -r...r {
            for u in -r...r {
                let fx = Double(pt.0) + c * Double(u) - s * Double(v), fy = Double(pt.1) + s * Double(u) + c * Double(v)
                let x = Int(fx), y = Int(fy)
                guard x >= 0, y >= 0, x < b.w - 1, y < b.h - 1 else { return nil }
                let tx = Float(fx) - Float(x), ty = Float(fy) - Float(y), i = y * b.w + x
                patch[(v + r) * 15 + u + r] = (b.p[i] * (1 - tx) + b.p[i + 1] * tx) * (1 - ty) + (b.p[i + b.w] * (1 - tx) + b.p[i + b.w + 1] * tx) * ty
            }
        }
        let mean = vDSP.mean(patch)
        vDSP.add(-mean, patch, result: &patch)
        let energy = vDSP.sumOfSquares(patch)
        guard energy > 225 * 4 else { return nil }
        let side = 2 * radius + 1
        var scores = [Float](repeating: -1, count: side * side), best: Float = -1, bi = 0
        a.p.withUnsafeBufferPointer { ap in
            patch.withUnsafeBufferPointer { q in
                for dy in 0..<side {
                    for dx in 0..<side {
                        var sum: Float = 0, sq: Float = 0, dot: Float = 0
                        for v in 0..<15 {
                            let row = ap.baseAddress! + (cy + dy - radius + v - r) * a.w + cx + dx - radius - r
                            var t: Float = 0
                            vDSP_sve(row, 1, &t, 15); sum += t
                            vDSP_svesq(row, 1, &t, 15); sq += t
                            vDSP_dotpr(row, 1, q.baseAddress! + v * 15, 1, &t, 15); dot += t
                        }
                        let e = sq - sum * sum / 225
                        let score = e > 1 ? dot / sqrt(e * energy) : -1
                        scores[dy * side + dx] = score
                        if score > best { best = score; bi = dy * side + dx }
                    }
                }
            }
        }
        let bx = bi % side, by = bi / side
        guard best > 0.65, bx > 0, by > 0, bx < side - 1, by < side - 1 else { return nil }
        func peak(_ l: Float, _ r: Float) -> Double {
            let d = l - 2 * best + r
            return d < 0 ? Double(0.5 * (l - r) / d) : 0
        }
        return (Double(cx + bx - radius) + peak(scores[bi - 1], scores[bi + 1]),
                Double(cy + by - radius) + peak(scores[bi - side], scores[bi + side]))
    }

    /// Best shift, rotation and size that most point pairs agree on.
    private func consensus(_ pairs: [Pair], tolerance: Double) -> (Pose, [Bool])? {
        guard pairs.count >= 10 else { return nil }
        func error(_ p: Pose, _ q: Pair) -> Double {
            let t = p.apply(q.b.0, q.b.1)
            return hypot(t.0 - q.a.0, t.1 - q.a.1)
        }
        var keep = [Bool](repeating: false, count: pairs.count), most = 0
        for t in 0..<100 {
            let i = t * 7 % pairs.count, j = (i + 1 + t * 13 % (pairs.count - 1)) % pairs.count
            guard hypot(pairs[i].b.0 - pairs[j].b.0, pairs[i].b.1 - pairs[j].b.1) > 80 else { continue }
            let p = fit([pairs[i], pairs[j]]), k = pairs.map { error(p, $0) < tolerance * 1.5 }, n = k.count { $0 }
            if n > most { most = n; keep = k }
        }
        guard most >= 8 else { return nil }
        var pose = Pose()
        for _ in 0..<2 {
            pose = fit(zip(pairs, keep).filter(\.1).map(\.0))
            keep = pairs.map { error(pose, $0) < tolerance }
            guard keep.count(where: { $0 }) >= 8 else { return nil }
        }
        return (pose, keep)
    }

    /// Least-squares shift, rotation and size taking the `b` points onto the `a` points.
    private func fit(_ q: [Pair]) -> Pose {
        let n = Double(q.count)
        let bx = q.reduce(0) { $0 + $1.b.0 } / n, by = q.reduce(0) { $0 + $1.b.1 } / n
        let ax = q.reduce(0) { $0 + $1.a.0 } / n, ay = q.reduce(0) { $0 + $1.a.1 } / n
        var c = 0.0, s = 0.0, d = 0.0
        for p in q {
            let u = (p.b.0 - bx, p.b.1 - by), v = (p.a.0 - ax, p.a.1 - ay)
            c += u.0 * v.0 + u.1 * v.1; s += u.0 * v.1 - u.1 * v.0; d += u.0 * u.0 + u.1 * u.1
        }
        // Below half a percent it's measuring error, which would add up across a long scan.
        let a = atan2(s, c), exact = hypot(c, s) / max(d, 1), size = ignoresTinySizeChanges && abs(exact - 1) < 0.005 ? 1 : min(1.15, max(0.87, exact)), r = Pose(a: a, s: size).apply(bx, by)
        return Pose(x: ax - r.0, y: ay - r.1, a: a, s: size)
    }

    /// Spreads leftover error across all links. The first frame stays put.
    private func relax(iterations: Int) {
        var touching = [[(Int, Pose)]](repeating: [], count: frames.count)
        for l in links { touching[l.j].append((l.i, l.rel)); touching[l.i].append((l.j, l.rel.inverse)) }
        for _ in 0..<iterations {
            for i in frames.indices.dropFirst().reversed() + Array(frames.indices.dropFirst()) where !touching[i].isEmpty {
                let p = touching[i].map { frames[$0.0].pose * $0.1 }, n = Double(p.count)
                frames[i].pose = Pose(x: p.reduce(0) { $0 + $1.x } / n, y: p.reduce(0) { $0 + $1.y } / n, a: p.reduce(0) { $0 + $1.a } / n, s: p.reduce(0) { $0 + $1.s } / n)
            }
        }
    }

    // MARK: Drawing

    /// Area covered by a set of poses, in map units.
    private func bounds(_ poses: [Pose]) -> CGRect {
        let w = Double(Self.width) / 2, h = heightUnits / 2
        return poses.reduce(CGRect.null) { r, p in
            [(-w, -h), (w, -h), (w, h), (-w, h)].reduce(r) {
                let c = p.apply($1.0, $1.1)
                return $0.union(CGRect(x: c.0, y: c.1, width: 0, height: 0))
            }
        }
    }

    private static func context(_ size: CGSize) -> CGContext? {
        CGContext(data: nil, width: max(1, Int(size.width.rounded(.up))), height: max(1, Int(size.height.rounded(.up))), bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// White in the middle, fading to black at the border. Hides the seams between frames.
    private lazy var feather: CGImage = {
        let w = 256, h = max(1, Int(256 * frameSize.height / frameSize.width))
        let px = (0..<w * h).map { i in
            let d = min(i % w, w - 1 - i % w, i / w, h - 1 - i / w)
            return UInt8(min(255, d * 255 / 28))
        }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: [], provider: CGDataProvider(data: Data(px) as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }()

    private func paint(_ image: CGImage, _ pose: Pose, soft: Bool, in c: CGContext, rect: CGRect, scale: Double) {
        let w = Double(Self.width), h = heightUnits, box = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        c.saveGState()
        c.interpolationQuality = .high
        // Map y points down and CoreGraphics y points up.
        c.scaleBy(x: scale, y: scale)
        c.translateBy(x: pose.x - rect.minX, y: rect.maxY - pose.y)
        c.rotate(by: -pose.a)
        c.scaleBy(x: pose.s, y: pose.s)
        // Fill empty areas at full strength, then blend over what was already there.
        c.setBlendMode(.destinationOver)
        c.draw(image, in: box)
        if !soft {
            c.setBlendMode(.normal)
            c.clip(to: box, mask: feather)
            c.draw(image, in: box)
        }
        c.restoreGState()
    }

    private func draw(_ image: CGImage, _ pose: Pose, soft: Bool) {
        let need = bounds([pose])
        if canvas == nil || !canvasRect.contains(need) {
            let pad = Double(Self.width)
            let old = canvas?.makeImage(), oldRect = canvasRect, oldScale = canvasScale
            canvasRect = (canvas == nil ? need : canvasRect.union(need)).insetBy(dx: -pad, dy: -pad)
            canvasScale = min(2, Double(frameSize.width) / Double(Self.width), Self.maxCanvas / max(canvasRect.width, canvasRect.height))
            canvas = Self.context(CGSize(width: canvasRect.width * canvasScale, height: canvasRect.height * canvasScale))
            if let old {
                canvas?.interpolationQuality = .high
                canvas?.draw(old, in: CGRect(x: (oldRect.minX - canvasRect.minX) * canvasScale, y: (canvasRect.maxY - oldRect.maxY) * canvasScale,
                                             width: Double(old.width) / oldScale * canvasScale, height: Double(old.height) / oldScale * canvasScale))
            }
        }
        if let canvas { paint(image, pose, soft: soft, in: canvas, rect: canvasRect, scale: canvasScale) }
    }

    private func redraw() {
        pendingShift = 0
        canvas?.clear(CGRect(x: 0, y: 0, width: canvas!.width, height: canvas!.height))
        for f in frames { if let i = Self.decode(f.preview) { draw(i, f.pose, soft: f.soft) } }
    }

    private static func decode(_ d: Data) -> CGImage? {
        CGImageSourceCreateWithData(d as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    /// The finished picture at full camera resolution, plus how much it had to be shrunk (1 = not at all).
    /// shortcut: capped at 400 megapixels because it is built in memory, write tiles to disk if scans outgrow that.
    func render() -> (image: CGImage, scale: Double)? {
        relax(iterations: 300)
        let rect = bounds(frames.map(\.pose))
        guard !frames.isEmpty else { return nil }
        let full = Double(frameSize.width) / Double(Self.width)
        let scale = min(full, sqrt(400e6 / (rect.width * rect.height)), 65000 / max(rect.width, rect.height))
        guard let c = Self.context(CGSize(width: rect.width * scale, height: rect.height * scale)) else { return nil }
        for f in frames.filter(\.soft) + frames.filter({ !$0.soft }) {
            autoreleasepool { if let i = Self.decode(f.full) { paint(i, f.pose, soft: f.soft, in: c, rect: rect, scale: scale) } }
        }
        return c.makeImage().map { ($0, scale / full) }
    }
}

func encode(_ image: CGImage, _ type: String, quality: Double = 1) -> Data? {
    let data = NSMutableData()
    guard let d = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(d) ? data as Data : nil
}
