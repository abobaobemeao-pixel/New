import AppKit

// Draws the app icon at 1024×1024.
//   swift create-icon.swift out.png        → iPhone/iPad: full square (iOS rounds the corners)
//   swift create-icon.swift out.png mac    → Mac: Apple's macOS icon grid, an 824×824 rounded
//                                            square centred with a transparent margin and a soft
//                                            shadow, so it matches other apps in the Dock.
let size: CGFloat = 1024
let mac = CommandLine.arguments.count > 2 && CommandLine.arguments[2] == "mac"
let blue = NSColor(srgbRed: 0.08, green: 0.34, blue: 0.68, alpha: 1)

guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap) else { fatalError("Could not create the icon bitmap") }
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: size, height: size).fill()

/// The artwork in a 1024-point square: background, white screen and play triangle.
func drawArtwork(background: NSBezierPath) {
    blue.setFill()
    background.fill()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 205, y: 285, width: 614, height: 454), xRadius: 85, yRadius: 85).fill()
    blue.setFill()
    let play = NSBezierPath()
    play.move(to: NSPoint(x: 445, y: 380))
    play.line(to: NSPoint(x: 660, y: 512))
    play.line(to: NSPoint(x: 445, y: 644))
    play.close()
    play.fill()
}

if mac {
    let body: CGFloat = 824
    let inset = (size - body) / 2                       // 100 px margin on each side
    let scale = body / size
    // Soft drop shadow under the rounded square, as in Apple's template.
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 18
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    blue.setFill()
    NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: body, height: body), xRadius: 185, yRadius: 185).fill()
    NSGraphicsContext.restoreGraphicsState()
    // The artwork, scaled into the rounded square.
    let transform = NSAffineTransform()
    transform.translateX(by: inset, yBy: inset)
    transform.scale(by: scale)
    transform.concat()
    drawArtwork(background: NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: size, height: size),
                                         xRadius: 185 / scale, yRadius: 185 / scale))
} else {
    drawArtwork(background: NSBezierPath(rect: NSRect(x: 0, y: 0, width: size, height: size)))
}

NSGraphicsContext.restoreGraphicsState()
guard let data = bitmap.representation(using: .png, properties: [:]) else { fatalError("Could not encode the icon") }
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
