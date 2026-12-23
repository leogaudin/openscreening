// Draws the background of the disk image, for normal and sharp screens: swift scripts/dmg-background.swift <file.tiff>
import AppKit

let size = CGSize(width: 640, height: 400)
func colour(_ hex: Int, _ alpha: Double = 1) -> NSColor {
    NSColor(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: alpha)
}

func draw() {
    colour(0xF1EEE7).setFill()
    NSRect(origin: .zero, size: size).fill()
    // An arrow made of marquee bulbs, from the app to Applications.
    for i in 0..<4 {
        colour(0xFFC83A, 0.35 + 0.65 * Double(i) / 3).setFill()
        NSBezierPath(ovalIn: NSRect(x: 274 + Double(i) * 21, y: 206, width: 9, height: 9)).fill()
    }
    let tip = NSBezierPath()
    tip.move(to: NSPoint(x: 357, y: 222)); tip.line(to: NSPoint(x: 369, y: 210.5)); tip.line(to: NSPoint(x: 357, y: 199))
    (tip.lineWidth, tip.lineCapStyle, tip.lineJoinStyle) = (4.5, .round, .round)
    colour(0xFFC83A).setStroke()
    tip.stroke()
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    NSAttributedString(string: "Drag OpenScreening to Applications", attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium), .foregroundColor: colour(0x746D61), .paragraphStyle: style])
        .draw(in: NSRect(x: 0, y: 48, width: size.width, height: 24))
}

let pictures = [1, 2].map { scale -> NSBitmapImageRep in
    let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    picture.size = size
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
    draw()
    return picture
}
try NSBitmapImageRep.tiffRepresentationOfImageReps(in: pictures)!.write(to: URL(filePath: CommandLine.arguments[1]))
