import AppKit

// The folded chevron and inset cursor use the same 128-unit drawing at every icon size.
func ink(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

func polygon(_ points: [NSPoint]) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: points[0])
    for point in points.dropFirst() { path.line(to: point) }
    path.close()
    return path
}

func drawIcon() {
    NSGraphicsContext.saveGraphicsState()
    let tile = NSBezierPath(roundedRect: NSRect(x: 10, y: 10, width: 108, height: 108), xRadius: 24, yRadius: 24)
    let shadow = NSShadow()
    shadow.shadowColor = ink(0.10, 0.08, 0.30, 0.27)
    shadow.shadowOffset = NSSize(width: 0, height: -2)
    shadow.shadowBlurRadius = 3
    shadow.set()
    ink(0.28, 0.25, 0.67).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [ink(0.47,0.47,0.96), ink(0.35,0.32,0.82), ink(0.22,0.20,0.59)])!.draw(in: tile, angle: -64)
    let rim = NSBezierPath(roundedRect: NSRect(x: 10.6, y: 10.6, width: 106.8, height: 106.8), xRadius: 23.5, yRadius: 23.5)
    rim.lineWidth = 1
    ink(1,1,1,0.19).setStroke()
    rim.stroke()

    let lower = polygon([.init(x: 29,y: 44), .init(x: 54,y: 69), .init(x: 68,y: 63), .init(x: 41,y: 37), .init(x: 29,y: 37)])
    NSGradient(starting: ink(0.67,0.69,1), ending: ink(0.89,0.90,1))!.draw(in: lower, angle: -30)
    let upper = polygon([.init(x: 29,y: 91), .init(x: 43,y: 91), .init(x: 69,y: 66), .init(x: 62,y: 58), .init(x: 29,y: 84)])
    NSGradient(starting: .white, ending: ink(0.93,0.94,1))!.draw(in: upper, angle: -30)
    let cursor = polygon([.init(x: 64,y: 37), .init(x: 87,y: 37), .init(x: 99,y: 49), .init(x: 76,y: 49)])
    ink(0.90,0.93,1).setFill()
    cursor.fill()
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(pixels) / 128)
        transform.concat()
        drawIcon()
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(file))
    }
}
