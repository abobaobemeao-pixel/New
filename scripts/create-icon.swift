import AppKit
let size = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
NSColor(srgbRed: 0.08, green: 0.34, blue: 0.68, alpha: 1).setFill()
NSBezierPath(rect: NSRect(x: 0,y: 0,width: size,height: size)).fill()
NSColor.white.setFill()
NSBezierPath(roundedRect: NSRect(x: 205,y: 285,width: 614,height: 454), xRadius: 85,yRadius: 85).fill()
NSColor(srgbRed: 0.08, green: 0.34, blue: 0.68, alpha: 1).setFill()
let play = NSBezierPath()
play.move(to: NSPoint(x: 445,y: 380))
play.line(to: NSPoint(x: 660,y: 512))
play.line(to: NSPoint(x: 445,y: 644))
play.close()
play.fill()
image.unlockFocus()
let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
let data = bitmap.representation(using: .png, properties: [:])!
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
