// Draws the app icon in every size: swift scripts/icon.swift <AppIcon.appiconset>
import AppKit

let folder = URL(filePath: CommandLine.arguments[1])
let space = CGColorSpace(name: CGColorSpace.displayP3)!
func colour(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }

/// On Apple's 1024 grid: an 824 tile with 100 around it.
func draw(_ c: CGContext) {
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: colour(0, 0, 0, 0.35))
    c.addPath(shape)
    c.setFillColor(colour(0.07, 0.065, 0.06))
    c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(shape)
    c.clip()
    let wall = CGGradient(colorsSpace: space, colors: [colour(0.20, 0.17, 0.12), colour(0.055, 0.05, 0.045)] as CFArray, locations: [0, 1])!
    c.drawRadialGradient(wall, startCenter: CGPoint(x: 512, y: 560), startRadius: 0, endCenter: CGPoint(x: 512, y: 560), endRadius: 560, options: .drawsAfterEndLocation)

    // The lit screen.
    let screen = CGRect(x: 512 - 262, y: 402, width: 524, height: 295)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 130, color: colour(1, 0.93, 0.78, 0.85))
    c.setFillColor(colour(1, 1, 1))
    c.addPath(CGPath(roundedRect: screen, cornerWidth: 18, cornerHeight: 18, transform: nil))
    c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(CGPath(roundedRect: screen, cornerWidth: 18, cornerHeight: 18, transform: nil))
    c.clip()
    let light = CGGradient(colorsSpace: space, colors: [colour(1, 1, 1), colour(0.86, 0.86, 0.87)] as CFArray, locations: [0.3, 1])!
    c.drawRadialGradient(light, startCenter: CGPoint(x: 512, y: 560), startRadius: 0, endCenter: CGPoint(x: 512, y: 560), endRadius: 330, options: .drawsAfterEndLocation)
    c.restoreGState()

    // A row of marquee bulbs below it.
    let bulbs = 6
    for i in 0..<bulbs {
        let x = screen.minX + 26 + CGFloat(i) * (screen.width - 52) / CGFloat(bulbs - 1)
        c.setShadow(offset: .zero, blur: 46, color: colour(1, 0.72, 0.12, 0.95))
        c.setFillColor(colour(1, 0.76, 0.16))
        c.fillEllipse(in: CGRect(x: x - 27, y: 262, width: 54, height: 54))
        c.setShadow(offset: .zero, blur: 0, color: nil)
        let glass = CGGradient(colorsSpace: space, colors: [colour(1, 0.97, 0.84), colour(1, 0.76, 0.16)] as CFArray, locations: [0, 1])!
        c.drawRadialGradient(glass, startCenter: CGPoint(x: x, y: 293), startRadius: 0, endCenter: CGPoint(x: x, y: 289), endRadius: 26, options: [])
    }
    c.restoreGState()
}

func canvas(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

// Shadows don't scale with the context, so small sizes are made from the large one.
let large = canvas(1024)
draw(large)
let original = large.makeImage()!

func picture(_ size: Int) -> Data {
    let c = canvas(size)
    c.interpolationQuality = .high
    c.draw(original, in: CGRect(x: 0, y: 0, width: size, height: size))
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

var entries: [String] = []
for size in [16, 32, 64, 128, 256, 512, 1024] { try picture(size).write(to: folder.appending(path: "icon-\(size).png")) }
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] { entries.append(#"    { "filename": "icon-\#(points * scale).png", "idiom": "mac", "scale": "\#(scale)x", "size": "\#(points)x\#(points)" }"#) }
}
try "{\n  \"images\": [\n\(entries.joined(separator: ",\n"))\n  ],\n  \"info\": { \"author\": \"xcode\", \"version\": 1 }\n}\n".write(to: folder.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
