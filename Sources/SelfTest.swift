import CoreGraphics
import CoreImage
import Foundation

struct UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

/// The system generator takes a lock, which is very slow when every core draws noise at once.
struct FastRandom: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s &* 0x2545F4914F6CDD1D }
}

/// `MicroscopeConnect --selftest [folder]`: checks packet handling and stitches a simulated scan with a known answer.
enum SelfTest {
    static func check(_ ok: Bool, _ what: String) {
        print(ok ? "ok   " : "FAIL ", what)
        if !ok { exit(1) }
    }

    /// Fake surface: grains and scratches of many sizes.
    static func surface(_ side: Int) -> CGImage {
        let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var r = FastRandom(s: 42)
        c.setFillColor(CGColor(red: 0.5, green: 0.42, blue: 0.35, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: side, height: side))
        for _ in 0..<side * side / 900 {
            let s = pow(Double.random(in: 0...1, using: &r), 4) * 110 + 5
            c.setFillColor(CGColor(red: .random(in: 0.1...0.9, using: &r), green: .random(in: 0.1...0.8, using: &r), blue: .random(in: 0.1...0.7, using: &r), alpha: 0.55))
            c.fillEllipse(in: CGRect(x: .random(in: 0..<Double(side), using: &r), y: .random(in: 0..<Double(side), using: &r), width: s, height: s * .random(in: 0.3...1.2, using: &r)))
        }
        return c.makeImage()!
    }

    static func view(_ world: CGImage, _ p: Pose, _ w: Int, _ h: Int, blur: Bool = false) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.interpolationQuality = .high
        c.translateBy(x: Double(w) / 2, y: Double(h) / 2)
        c.rotate(by: p.a)
        c.draw(world, in: CGRect(x: -p.x, y: p.y - Double(world.height), width: Double(world.width), height: Double(world.height)))
        // Uneven light and sensor noise, like the real thing.
        c.resetClip()
        var r = FastRandom(s: UInt64(abs(p.x * 1000 + p.y * 7)) + 1)
        let px = c.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) / Double(w) - 0.5, dy = Double(y) / Double(h) - 0.5, light = 1.05 - 0.5 * (dx * dx + dy * dy)
                for k in 0..<3 {
                    let i = y * c.bytesPerRow + x * 4 + k
                    px[i] = UInt8(max(0, min(255, Double(px[i]) * light + Double(r.next() % 1400) / 100 - 7)))
                }
            }
        }
        let image = c.makeImage()!
        guard blur else { return image }
        let ci = CIImage(cgImage: image)
        return CIContext().createCGImage(ci.applyingGaussianBlur(sigma: 9), from: ci.extent)!
    }

    /// A tilted surface with a raised disc, photographed while the focus moves through it. No single frame is sharp all over.
    static func focusStack(_ out: String?) {
        let w = 1280, h = 720, world = surface(1500), side = world.width, ci = CIImage(cgImage: world), context = CIContext()
        let sigmas = [0, 1, 2, 4, 7, 11, 16].map(Double.init)
        let levels = sigmas.map { s -> [Float] in Gray(context.createCGImage(s == 0 ? ci : ci.clampedToExtent().applyingGaussianBlur(sigma: s).cropped(to: ci.extent), from: ci.extent)!, width: side).p }
        // `sharp` gives the perfect picture.
        func shot(_ n: Int, sharp: Bool) -> CGImage {
            let focus = Double(n) / 23, size = 1 + 0.05 * focus, jx = 4 * sin(Double(n)), jy = 3 * cos(Double(n) * 1.7)
            var px = [UInt8](repeating: 0, count: w * h)
            px.withUnsafeMutableBufferPointer { p in
                let p = UncheckedBox(p.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    var r = FastRandom(s: UInt64(n * 7919 + y * 31 + 1))
                    for x in 0..<w {
                        let sx = 750 + (Double(x) - Double(w) / 2) / size + jx, sy = 750 + (Double(y) - Double(h) / 2) / size + jy
                        let depth = min(1, max(0, (sx - 150) / 1200 * 0.7 + (hypot(sx - 750, sy - 750) < 200 ? 0.3 : 0)))
                        let sigma = sharp ? 0 : abs(depth - focus) * 22, up = sigmas.firstIndex { $0 >= sigma } ?? sigmas.count - 1, low = max(0, up - 1)
                        let t = up == low ? 0 : Float(min(1, (sigma - sigmas[low]) / (sigmas[up] - sigmas[low])))
                        let ix = Int(sx), iy = Int(sy), fx = Float(sx - Double(ix)), fy = Float(sy - Double(iy)), i = iy * side + ix
                        func at(_ l: [Float]) -> Float { (l[i] * (1 - fx) + l[i + 1] * fx) * (1 - fy) + (l[i + side] * (1 - fx) + l[i + side + 1] * fx) * fy }
                        let noise = sharp ? 0 : Float(r.next() % 1000) / 100 - 5
                        p.value[y * w + x] = UInt8(min(255, max(0, at(levels[low]) * (1 - t) + at(levels[up]) * t + noise)))
                    }
                }
            }
            return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                           provider: CGDataProvider(data: Data(px) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        }
        func error(_ a: CGImage, _ b: CGImage) -> Float {
            let a = Gray(a, width: w), b = Gray(b, width: w)
            var sum: Float = 0
            for y in 60..<h - 60 { for x in 60..<w - 60 { sum += abs(a.p[y * w + x] - b.p[y * w + x]) } }
            return sum / Float((h - 120) * (w - 120))
        }
        let stack = FocusStack(width: w, height: h), shots = (0..<24).map { shot($0, sharp: false) }
        var added = 0, slowest = 0.0
        for s in shots { let t = Date(); if stack.add(s) == .stacking { added += 1 }; slowest = max(slowest, -t.timeIntervalSinceNow) }
        let single = shots.indices.map { error(shots[$0], shot($0, sharp: true)) }.min()!, result = error(stack.image!, shot(0, sharp: true))
        print(String(format: "      focus stack: %d of 24 frames used, error %.1f against %.1f for the best single frame, slowest %.0f ms", added, result, single, slowest * 1000))
        if let out { for (n, i) in [("stack", stack.image!), ("single", shots[12]), ("truth", shot(0, sharp: true))] { try? encode(i, "public.png")?.write(to: URL(fileURLWithPath: "\(out)/focus-\(n).png")) } }
        check(added >= 22, "focus stack follows the picture as focus changes")
        check(result < single * 0.6, "focus stack is sharper than any single frame")
        check(stack.add(surface(1280).cropping(to: CGRect(x: 0, y: 0, width: w, height: h))!) == .lost, "focus stack refuses a different place")
    }

    static func run(_ out: String?) {
        var pair: [Int32] = [0, 0], presses = 0, shown = 0
        socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
        let tile = encode(surface(64), "public.jpeg")!
        let size = withUnsafeBytes(of: UInt32(tile.count).littleEndian) { Array($0) }
        let down: [UInt8] = [0x42, 1, 0, 0, 0, 1], up: [UInt8] = [0x42, 1, 0, 0, 0, 0]
        var messages = Data(down + up)
        messages += [0x56]; messages += size; messages += tile; messages += down; messages += [0x56, 9]
        _ = messages.withUnsafeBytes { write(pair[1], $0.baseAddress!, $0.count) }
        close(pair[1])
        let button = ButtonSource(width: 1920)
        button.onPress = { presses += 1 }
        button.onFrame = { if $0.extent.width == 64 { shown += 1 } }
        button.receive(from: pair[0])
        check(presses == 2 && shown == 1, "capture button: one photo per press, none on release, cut-off message ignored")

        // "Up": a mark the microscope moved towards must end at the top, however the view was already turned or mirrored.
        let ci = CIContext(), box = CGRect(x: 0, y: 0, width: 90, height: 90)
        func mark(_ p: Picture, _ at: CGRect) -> (x: Double, y: Double) {
            let source = CIImage(color: .white).cropped(to: at).composited(over: CIImage(color: .black).cropped(to: box))
            let g = Gray(ci.createCGImage(p.apply(source), from: box)!, width: 90)
            let lit = g.p.indices.filter { g.p[$0] > 128 }, n = Double(lit.count)
            return (lit.reduce(0) { $0 + Double($1 % 90) } / n - 44.5, lit.reduce(0) { $0 + Double($1 / 90) } / n - 44.5)
        }
        var ups = 0
        for i in 0..<64 {
            var p = Picture(); p.turns = i % 4; p.mirror = i & 4 != 0; p.flip = i & 8 != 0
            let spot = [CGRect(x: 40, y: 80, width: 10, height: 10), CGRect(x: 40, y: 0, width: 10, height: 10), CGRect(x: 0, y: 48, width: 10, height: 10), CGRect(x: 80, y: 48, width: 10, height: 10)][i / 16]
            let d = mark(p, spot), t = p.turned(up: d.x, d.y), e = mark(t.picture, spot)
            if e.y < -30, abs(atan2(e.x, -e.y) * 180 / .pi - t.off) < 1 { ups += 1 }
        }
        check(ups == 64, "which way is up: right for every rotation and mirror (\(ups) of 64)")

        // Packets: out of order, a lost one, and a counter that wraps.
        var a = FrameAssembler()
        let jpeg = Data([0xff, 0xd8] + (0..<4000).map { UInt8($0 % 251) })
        func packets(_ n: Int) -> [Data] {
            let chunks = stride(from: 0, to: jpeg.count, by: 1442).map { jpeg[$0..<min($0 + 1442, jpeg.count)] }
            return chunks.enumerated().map { Data([UInt8(n & 255), UInt8(n >> 8), UInt8(chunks.count), UInt8($0), 0, 0, 0, 0]) + $1 }
        }
        check(packets(1).reversed().compactMap { a.add($0) } == [jpeg], "frame rebuilt from out-of-order packets")
        check(packets(2).dropLast().compactMap { a.add($0) }.isEmpty, "incomplete frame is not shown")
        check((packets(65535) + packets(0)).compactMap { a.add($0) }.count == 2, "frame counter wrap")
        check(a.add(Data([1, 2])) == nil && a.add(Data([1, 0, 2, 9, 0, 0, 0, 0, 1])) == nil, "malformed packets ignored")
        check(WiFiSource.find(in: ["10.0.0.5", "192.168.29.100"]).host == "192.168.29.1", "microscope found on a second adapter")

        focusStack(out)

        // A back-and-forth scan with hand wobble and slow rotation.
        let w = 1280, h = 720, world = surface(5200)
        var path: [Pose] = []
        for row in 0..<5 {
            let xs = stride(from: 900.0, through: 4200, by: 75).map { $0 }
            for x in row % 2 == 0 ? xs : xs.reversed() {
                path.append(Pose(x: x, y: 800 + Double(row) * 420 + 12 * sin(x / 170), a: 0.06 * sin(Double(path.count) / 45)))
            }
            if row < 4 { for s in stride(from: 70.0, to: 420, by: 70) { path.append(Pose(x: path.last!.x, y: 800 + Double(row) * 420 + s, a: path.last!.a)) } }
        }
        let stitch = Stitcher(), unit = Double(w) / Double(Stitcher.width)
        var worst = 0.0, slowest = 0.0, total = 0.0, bad = 0
        // Making the test pictures is the slow part, so spread it over all cores.
        var views = [CGImage?](repeating: nil, count: path.count)
        views.withUnsafeMutableBufferPointer { v in
            let base = UncheckedBox(v.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: path.count) { base.value[$0] = view(world, path[$0], w, h) }
        }
        for (p, img) in zip(path, views.map { $0! }) {
            let t = Date()
            let u = stitch.add(img)
            let took = -t.timeIntervalSinceNow
            slowest = max(slowest, took); total += took
            guard u.state == .tracking else { bad += 1; continue }
            let truth = path[0].inverse * p
            worst = max(worst, hypot(u.pose.x * unit - truth.x, u.pose.y * unit - truth.y))
        }
        print(String(format: "      %d frames, %d kept, worst error %.1f px, average %.0f ms, slowest %.0f ms, %d not tracked", path.count, stitch.frames.count, worst, total / Double(path.count) * 1000, slowest * 1000, bad))
        check(bad <= path.count / 50, "tracking held through the scan")
        check(worst < 8, "position error stays under 8 px across the map")

        // Sudden twists that stay twisted, sliding off centre as a hand does. The last ones go all the way round.
        let twister = Stitcher(), twists = [0.0, 20, -15, 40, 85, 130, 175, 220, 270, 330, 375].map { $0 * .pi / 180 }
        var held = 0, off = 0.0, turnOff = 0.0
        for (i, a) in twists.enumerated() { for step in 0..<3 {
            let p = Pose(x: 2200 + 60 * Double(i) + 25 * Double(step), y: 2200 + 90 * sin(a), a: a), u = twister.add(view(world, p, w, h))
            guard u.state == .tracking || u.state == .tooFast else { continue }
            held += 1
            let truth = Pose(x: 2200, y: 2200).inverse * p
            off = max(off, hypot(u.pose.x * unit - truth.x, u.pose.y * unit - truth.y)); turnOff = max(turnOff, abs(u.pose.turn(from: truth)) * 180 / .pi)
        } }
        print(String(format: "      sudden twists: %d of 33 frames tracked, worst error %.1f px and %.2f degrees", held, off, turnOff))
        check(held == 33 && off < 8 && turnOff < 0.5, "tracking survives sudden twists")
        let strange = (0..<24).filter { twister.add(view(world, Pose(x: 4300, y: 700 + 150 * Double($0), a: Double($0) * 0.5), w, h)).state != .lost }
        check(strange.isEmpty, "unknown places are refused at every angle")

        // Crossing an old area in another direction: the same place smeared sideways and then up and down, with the map 90 px out.
        func smeared(_ p: Pose, _ dx: Double, _ dy: Double) -> CGImage {
            let c = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for i in 0..<9 {
                let f = Double(i) / 8 - 0.5
                c.setAlpha(1 / Double(i + 1))
                c.draw(view(world, Pose(x: p.x + f * dx, y: p.y + f * dy, a: p.a), w, h), in: CGRect(x: 0, y: 0, width: 640, height: 360))
            }
            return c.makeImage()!
        }
        var joined = 0, wrong = 0, byPatches = 0
        for n in 0..<16 {
            let p = Pose(x: 900 + 210 * Double(n), y: 1000 + Double(n * 1237 % 3000)), q = Pose(x: p.x + 90, y: p.y - 60, a: 0.08), want = Pose(x: 45, y: -30, a: 0.08)
            let s = Stitcher(), wrongGuess = Pose(x: want.x + 35, y: want.y - 28, a: want.a + 0.02)
            _ = s.add(smeared(p, 45, 0))
            let look = s.look(at: smeared(q, 0, 45)), elsewhere = s.look(at: smeared(Pose(x: q.x, y: q.y > 2600 ? 700 : 4500), 0, 45))
            if s.match(s.frames[0].look, look, guess: want) != nil { byPatches += 1 }
            if let l = s.wholeLinks(look, wrongGuess, [0], index: 30).first { if l.1.distance(want) < 8 { joined += 1 } else { wrong += 1 } }
            wrong += s.wholeLinks(elsewhere, wrongGuess, [0], index: 30).count
        }
        print("      crossed in another direction: \(joined) of 16 joined correctly, \(wrong) wrongly (small patches alone: \(byPatches))")
        check(joined >= 13 && wrong == 0, "old areas are recognised when crossed in another direction")

        let count = stitch.frames.count
        check(stitch.add(view(world, path[0], w, h, blur: true)).added == false && stitch.frames.count == count, "blurry frame is not added")
        check(stitch.add(surface(1280).cropping(to: CGRect(x: 0, y: 0, width: w, height: h))!).state == .lost, "unknown place reports lost")
        var back = Stitcher.State.lost
        for _ in 0..<12 where back != .tracking { back = stitch.add(view(world, path[100], w, h)).state }
        check(back == .tracking, "scan resumes after being lost")

        // Saving must not hold anything up, and a failed save must be kept and tried again.
        let saver = Saver(), t = Date()
        var tries = 0, saved = 0, left: [Int] = []
        saver.onChange = { if !$0 { left.append($1) } }
        saver.save { Thread.sleep(forTimeInterval: 0.3); tries += 1; return tries > 1 }
        let wait = Date().timeIntervalSince(t)
        saver.save { saved += 1; return true }
        saver.finish()
        check(wait < 0.1 && tries == 2 && saved == 1 && left == [1, 0], "saving happens in the background and failures are retried")

        let result = stitch.render()!
        print("       final picture \(result.image.width) x \(result.image.height)")
        check(result.scale == 1 && result.image.width > 4000, "export is full resolution")
        if let out { try? encode(result.image, "public.jpeg", quality: 0.85)?.write(to: URL(fileURLWithPath: out + "/scan.jpg")) }
        print("all passed")
        exit(0)
    }
}
