import AppKit

let root = FileManager.default.currentDirectoryPath
let iconset = "\(root)/macapp/AutoVisionProxy.iconset"
try? FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)

func makeIcon(size: Int) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else {
        image.unlockFocus()
        return image
    }
    let s = CGFloat(size)
    ctx.setShouldAntialias(true)

    let bg = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: s, height: s), xRadius: s * 0.22, yRadius: s * 0.22)
    NSColor(calibratedRed: 0.04, green: 0.43, blue: 0.39, alpha: 1).setFill()
    bg.fill()

    let overlay = NSGradient(colors: [
        NSColor.white.withAlphaComponent(0.22),
        NSColor.white.withAlphaComponent(0.02),
        NSColor.black.withAlphaComponent(0.10)
    ])!
    overlay.draw(in: bg, angle: 90)

    func line(_ a: CGPoint, _ b: CGPoint, color: NSColor, width: CGFloat) {
        let p = NSBezierPath()
        p.move(to: a)
        p.line(to: b)
        color.setStroke()
        p.lineWidth = width
        p.lineCapStyle = .round
        p.stroke()
    }

    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let nodes = [
        CGPoint(x: s * 0.24, y: s * 0.72),
        CGPoint(x: s * 0.78, y: s * 0.71),
        CGPoint(x: s * 0.22, y: s * 0.24),
        CGPoint(x: s * 0.78, y: s * 0.25)
    ]
    for node in nodes {
        line(node, center, color: NSColor(calibratedRed: 0.65, green: 0.96, blue: 0.82, alpha: 0.58), width: max(3, s * 0.014))
    }

    let ring = NSBezierPath(ovalIn: NSRect(x: s * 0.19, y: s * 0.18, width: s * 0.62, height: s * 0.62))
    NSColor(calibratedRed: 0.88, green: 1.0, blue: 0.97, alpha: 0.95).setStroke()
    ring.lineWidth = max(6, s * 0.033)
    ring.stroke()

    let eye = NSBezierPath()
    eye.move(to: CGPoint(x: s * 0.25, y: s * 0.49))
    eye.curve(to: CGPoint(x: s * 0.75, y: s * 0.49), controlPoint1: CGPoint(x: s * 0.39, y: s * 0.68), controlPoint2: CGPoint(x: s * 0.61, y: s * 0.68))
    eye.curve(to: CGPoint(x: s * 0.25, y: s * 0.49), controlPoint1: CGPoint(x: s * 0.61, y: s * 0.30), controlPoint2: CGPoint(x: s * 0.39, y: s * 0.30))
    eye.close()
    NSColor(calibratedRed: 0.95, green: 0.99, blue: 0.98, alpha: 1).setFill()
    eye.fill()

    NSColor(calibratedRed: 0.04, green: 0.31, blue: 0.29, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: s * 0.405, y: s * 0.405, width: s * 0.19, height: s * 0.19)).fill()
    NSColor(calibratedRed: 0.49, green: 0.90, blue: 0.82, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: s * 0.466, y: s * 0.476, width: s * 0.07, height: s * 0.07)).fill()

    for node in nodes {
        let r = s * 0.045
        NSColor(calibratedRed: 0.93, green: 0.99, blue: 0.96, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: node.x - r, y: node.y - r, width: r * 2, height: r * 2)).fill()
        NSColor(calibratedRed: 0.08, green: 0.72, blue: 0.65, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: node.x - r * 0.48, y: node.y - r * 0.48, width: r * 0.96, height: r * 0.96)).fill()
    }

    image.unlockFocus()
    return image
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, size) in sizes {
    let image = makeIcon(size: size)
    guard let tiff = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiff),
          let png = bitmap.representation(using: .png, properties: [:]) else { continue }
    try png.write(to: URL(fileURLWithPath: "\(iconset)/\(name)"))
}

if let tiff = makeIcon(size: 1024).tiffRepresentation,
   let bitmap = NSBitmapImageRep(data: tiff),
   let png = bitmap.representation(using: .png, properties: [:]) {
    try png.write(to: URL(fileURLWithPath: "\(root)/macapp/AutoVisionProxy-1024.png"))
}
