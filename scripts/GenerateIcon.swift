import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift scripts/GenerateIcon.swift <output-directory>\n".utf8))
    exit(2)
}
let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
}
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(pixels) / 1024)
        transform.concat()
        let compact = points <= 32
        let bg = color(18 / 255, 25 / 255, 33 / 255)
        let surface = color(26 / 255, 36 / 255, 47 / 255)
        let line = color(48 / 255, 65 / 255, 85 / 255)
        let primary = color(243 / 255, 247 / 255, 252 / 255)
        let muted = color(166 / 255, 181 / 255, 199 / 255)
        let accent = color(117 / 255, 185 / 255, 251 / 255)
        if compact {
            // Draw the small optical variant in a 16-point canvas, without the master inset.
            let smallTransform = NSAffineTransform()
            smallTransform.scale(by: 64)
            smallTransform.concat()
            bg.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 16, height: 16), xRadius: 2.5, yRadius: 2.5).fill()
            for (dx, dy, tint) in [(2.0, 2.0, muted), (1.0, 1.0, primary), (0.0, 0.0, primary)] {
                let sheet = NSBezierPath(rect: NSRect(x: 3 + dx, y: 3 + dy, width: 8, height: 9))
                surface.setFill(); sheet.fill()
                sheet.lineWidth = 0.75
                tint.setStroke(); sheet.stroke()
            }
            let header = NSBezierPath()
            header.move(to: NSPoint(x: 3, y: 10)); header.line(to: NSPoint(x: 11, y: 10))
            header.lineWidth = 0.75; primary.setStroke(); header.stroke()
            accent.setFill()
            for row in 0..<3 {
                NSRect(x: row % 2 == 0 ? 8 : 9, y: 8.5 - Double(row) * 1.25, width: 1, height: 1).fill()
            }
            let pull = NSBezierPath(rect: NSRect(x: 8, y: 4, width: 2, height: 1.5))
            pull.lineWidth = 0.6; accent.setStroke(); pull.stroke()
        } else {
            let background = NSBezierPath(roundedRect: NSRect(x: 72, y: 72, width: 880, height: 880),
                                          xRadius: 190, yRadius: 190)
            bg.setFill(); background.fill()
            background.lineWidth = 4; line.setStroke(); background.stroke()
            func segment(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat,
                         _ width: CGFloat, _ tint: NSColor) {
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x1, y: y1)); p.line(to: NSPoint(x: x2, y: y2))
                p.lineWidth = width; tint.setStroke(); p.stroke()
            }
            // Offset sheets form one compact archive; the silhouette stays square and calm.
            let sheets: [(CGFloat, CGFloat, NSColor)] = [(112, 112, muted), (56, 56, primary), (0, 0, primary)]
            for (dx, dy, tint) in sheets {
                let sheet = NSBezierPath(rect: NSRect(x: 252 + dx, y: 238 + dy, width: 408, height: 438))
                surface.setFill(); sheet.fill()
                sheet.lineWidth = 10
                tint.setStroke(); sheet.stroke()
            }
            // A quiet header and a recessed zipper make the front sheet an archive.
            segment(252, 590, 660, 590, 8, primary)
            segment(289, 631, 397, 631, 12, muted)
            segment(289, 551, 410, 551, 9, muted)
            segment(289, 519, 366, 519, 9, muted)
            let zipperX: CGFloat = 544
            for row in 0..<(7) {
                let y = CGFloat(552 - row * (29))
                accent.setFill()
                NSRect(x: zipperX + (row % 2 == 0 ? 0 : 18), y: y,
                       width: 18, height: 20).fill()
            }
            let pull = NSBezierPath(rect: NSRect(x: zipperX - 4, y: 294, width: 46, height: 52))
            pull.lineWidth = 8
            accent.setStroke(); pull.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(name))
    }
}
