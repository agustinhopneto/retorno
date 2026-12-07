// Draws the Retorno app icon and writes a 1024×1024 PNG.
// Usage: swift Scripts/make-icon.swift <output.png>
import AppKit

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let size = 1024

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high

// macOS icon grid: an 824-pt rounded square centered on a 1024 canvas.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let squircle = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)

// Drop shadow under the body.
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowBlurRadius = 24
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.set()
color(0x101830).setFill()
squircle.fill()
NSGraphicsContext.restoreGraphicsState()

// Background gradient, clipped to the body.
NSGraphicsContext.saveGraphicsState()
squircle.addClip()
NSGradient(colors: [color(0x2A3B6E), color(0x141C38), color(0x0B1024)],
           atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
    .draw(in: body, angle: -90)
// Soft glow behind the meter.
NSGradient(colors: [color(0x4ADE80, 0.28), color(0x4ADE80, 0)])!
    .draw(fromCenter: NSPoint(x: 512, y: 430), radius: 0,
          toCenter: NSPoint(x: 512, y: 430), radius: 330, options: [])
// Top sheen.
NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
NSGraphicsContext.restoreGraphicsState()

// Headphones: band and cups.
let white = color(0xF4F6FB)
let band = NSBezierPath()
band.appendArc(withCenter: NSPoint(x: 512, y: 470), radius: 262, startAngle: 192, endAngle: -12, clockwise: true)
band.lineWidth = 54
band.lineCapStyle = .round
white.setStroke()
band.stroke()

for centerX in [CGFloat(262), CGFloat(762)] {
    let cup = NSBezierPath(roundedRect: NSRect(x: centerX - 62, y: 262, width: 124, height: 238), xRadius: 56, yRadius: 56)
    white.setFill()
    cup.fill()
    // Inner pad line for depth.
    let pad = NSBezierPath(roundedRect: NSRect(x: centerX - 62 + (centerX < 512 ? 84 : 0), y: 292, width: 40, height: 178),
                           xRadius: 20, yRadius: 20)
    color(0xC9D0E3).setFill()
    pad.fill()
}

// Level meter between the cups.
let heights: [CGFloat] = [92, 168, 236, 168, 92]
let barWidth: CGFloat = 38
let gap: CGFloat = 20
let totalWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
let meterGradient = NSGradient(colors: [color(0x22C55E), color(0x4ADE80), color(0xFDE047)],
                               atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
for (index, height) in heights.enumerated() {
    let x = 512 - totalWidth / 2 + CGFloat(index) * (barWidth + gap)
    let rect = NSRect(x: x, y: 381 - height / 2, width: barWidth, height: height)
    let bar = NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2)
    NSGraphicsContext.saveGraphicsState()
    bar.addClip()
    meterGradient.draw(in: NSRect(x: x, y: 381 - 118, width: barWidth, height: 236), angle: 90)
    NSGraphicsContext.restoreGraphicsState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
print("Ícone: \(output)")
