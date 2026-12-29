// Draws AppIcon.icns: swift icon.swift
import AppKit

let c = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
func round(_ r: CGRect, _ k: Double) -> CGPath { CGPath(roundedRect: r, cornerWidth: k, cornerHeight: k, transform: nil) }
let tile = round(CGRect(x: 100, y: 100, width: 824, height: 824), 186)
c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0, 0, 0, 0.35)); c.addPath(tile); c.setFillColor(color(0.05, 0.3, 0.35)); c.fillPath(); c.restoreGState()
c.saveGState(); c.addPath(tile); c.clip()
c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [color(0.10, 0.72, 0.68), color(0.04, 0.24, 0.42)] as CFArray, locations: [0, 1])!, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 700, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
c.restoreGState()
let white = color(1, 1, 1)
c.setFillColor(white); c.setStrokeColor(white); c.setLineCap(.round)
// Base, stage and the curved arm.
c.addPath(round(CGRect(x: 290, y: 236, width: 444, height: 62), 31)); c.fillPath()
c.addPath(round(CGRect(x: 300, y: 372, width: 230, height: 44), 22)); c.fillPath()
c.setLineWidth(58); c.addArc(center: CGPoint(x: 490, y: 452), radius: 186, startAngle: -.pi * 0.42, endAngle: .pi * 0.36, clockwise: false); c.strokePath()
// Tilted tube: eyepiece, body, lens.
c.translateBy(x: 462, y: 604); c.rotate(by: .pi * 0.13)
c.addPath(round(CGRect(x: -72, y: -110, width: 144, height: 250), 30)); c.fillPath()
c.addPath(round(CGRect(x: -48, y: 162, width: 96, height: 62), 22)); c.fillPath()
c.setFillColor(color(1, 0.8, 0.3)); c.addPath(round(CGRect(x: -42, y: -168, width: 84, height: 38), 14)); c.fillPath()
let image = c.makeImage()!, set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for n in [16, 32, 128, 256, 512] { for k in [1, 2] {
    let p = n * k, d = CGContext(data: nil, width: p, height: p, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    d.interpolationQuality = .high; d.draw(image, in: CGRect(x: 0, y: 0, width: p, height: p))
    try! NSBitmapImageRep(cgImage: d.makeImage()!).representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent("icon_\(n)x\(n)\(k == 2 ? "@2x" : "").png"))
} }
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil"); p.arguments = ["-c", "icns", set.path, "-o", "AppIcon.icns"]
try! p.run(); p.waitUntilExit()
