import AppKit

// Draws the app icon: a record button framed by viewfinder corners, on a dark tile.

let size = NSSize(width: 1024, height: 1024)
let image = NSImage(size: size)
image.lockFocus()
NSColor.clear.setFill()
NSRect(origin: .zero, size: size).fill()
let tile = NSBezierPath(roundedRect: NSRect(x: 70, y: 70, width: 884, height: 884), xRadius: 200, yRadius: 200)
NSGradient(starting: NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.14, alpha: 1), ending: NSColor(calibratedRed: 0.22, green: 0.23, blue: 0.28, alpha: 1))!.draw(in: tile, angle: 90)
NSColor.white.withAlphaComponent(0.14).setStroke()
tile.lineWidth = 3
tile.stroke()
// Viewfinder corners.
NSColor.white.withAlphaComponent(0.85).setStroke()
for (x, y, dx, dy) in [(250.0, 250.0, 1.0, 1.0), (774.0, 250.0, -1.0, 1.0), (250.0, 774.0, 1.0, -1.0), (774.0, 774.0, -1.0, -1.0)] {
    let corner = NSBezierPath()
    corner.move(to: NSPoint(x: x, y: y + dy * 130))
    corner.line(to: NSPoint(x: x, y: y))
    corner.line(to: NSPoint(x: x + dx * 130, y: y))
    corner.lineWidth = 34
    corner.lineCapStyle = .round
    corner.lineJoinStyle = .round
    corner.stroke()
}
// Record dot.
let dot = NSBezierPath(ovalIn: NSRect(x: 362, y: 362, width: 300, height: 300))
NSGradient(starting: NSColor(calibratedRed: 1, green: 0.36, blue: 0.32, alpha: 1), ending: NSColor(calibratedRed: 0.86, green: 0.12, blue: 0.16, alpha: 1))!.draw(in: dot, angle: -90)
image.unlockFocus()
let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
