// アイコンを描く: swift tools/make_icon.swift <出力先のフォルダ.iconset>
import AppKit

func draw(_ size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    let plate = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(red: 0.10, green: 0.22, blue: 0.42, alpha: 1),
               ending: NSColor(red: 0.12, green: 0.55, blue: 0.66, alpha: 1))!.draw(in: plate, angle: 60)
    NSColor.white.set()
    // MIDI端子（5ピンのDIN）
    let center = NSPoint(x: 512, y: 400)
    let ring = NSBezierPath(ovalIn: NSRect(x: center.x - 190, y: center.y - 190, width: 380, height: 380))
    ring.lineWidth = 34
    ring.stroke()
    for degrees in [180.0, 225, 270, 315, 360] {
        let a = degrees * .pi / 180
        NSBezierPath(ovalIn: NSRect(x: center.x + 115 * cos(a) - 25, y: center.y + 115 * sin(a) - 25, width: 50, height: 50)).fill()
    }
    // 電波
    for (radius, alpha) in [(275.0, 1.0), (365.0, 0.75)] {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: 50, endAngle: 130)
        arc.lineWidth = 38
        arc.lineCapStyle = .round
        NSColor.white.withAlphaComponent(alpha).set()
        arc.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try draw(points).write(to: folder.appendingPathComponent("icon_\(points)x\(points).png"))
    try draw(points * 2).write(to: folder.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
