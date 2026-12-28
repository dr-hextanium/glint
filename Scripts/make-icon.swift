// Draws the app icon and writes Resources/AppIcon.icns. Run it from the root of the project:
//     swift Scripts/make-icon.swift [folder for the images]
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    let parts = [hex >> 16, hex >> 8, hex].map { CGFloat($0 & 0xFF) / 255 }
    return CGColor(colorSpace: space, components: parts + [alpha])!
}

/// A dark rounded square, with a light bar and a text cursor in it.
func drawIcon(_ size: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let unit = CGFloat(size) / 1024
    /// Edges lie on whole pixels, or they would be blurred in the small sizes.
    func snap(_ value: CGFloat) -> CGFloat { (value * unit).rounded() }
    func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: snap(x), y: snap(y), width: max(1, snap(width)), height: max(1, snap(height)))
    }
    func fill(_ rect: CGRect, radius: CGFloat, from top: CGColor, to bottom: CGColor) {
        context.saveGState()
        let radius = min(radius, rect.width / 2, rect.height / 2)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
        context.restoreGState()
    }

    let square = rect(100, 100, 824, 824)
    fill(square, radius: 186 * unit, from: color(0x3A4152), to: color(0x171A22))
    if size >= 64 {
        // A thin light edge, so that it stands out on a dark background.
        let line = 4 * unit
        let edge = square.insetBy(dx: line / 2, dy: line / 2)
        context.addPath(CGPath(
            roundedRect: edge, cornerWidth: 184 * unit, cornerHeight: 184 * unit, transform: nil))
        context.setStrokeColor(color(0xFFFFFF, 0.14))
        context.setLineWidth(line)
        context.strokePath()
    }

    // Below 32 pixels the bar needs more of the square, or the cursor would be a dot.
    let isTiny = size < 32
    let bar = isTiny ? rect(192, 320, 640, 384) : rect(192, 384, 640, 256)
    fill(bar, radius: 80 * unit, from: color(0xFFFFFF), to: color(0xDFE4EC))
    let cursor = isTiny ? rect(320, 384, 64, 256) : rect(288, 416, 48, 192)
    fill(cursor, radius: isTiny ? 0 : 24 * unit, from: color(0xFF8A1F), to: color(0xEE6500))
    return context.makeImage()!
}

func write(_ image: CGImage, to file: URL) {
    let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(target, image, nil)
    guard CGImageDestinationFinalize(target) else { fatalError("could not write \(file.path)") }
}

let files = FileManager.default
let output = CommandLine.arguments.count > 1 ? URL(filePath: CommandLine.arguments[1]) : files.temporaryDirectory
let set = output.appending(path: "quickbar-\(UUID().uuidString).iconset")
try files.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    write(drawIcon(points), to: set.appending(path: "icon_\(points)x\(points).png"))
    write(drawIcon(points * 2), to: set.appending(path: "icon_\(points)x\(points)@2x.png"))
}
try files.createDirectory(atPath: "Resources", withIntermediateDirectories: true)
let tool = try Process.run(
    URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", "Resources/AppIcon.icns"])
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }
if CommandLine.arguments.count > 1 { print(set.path) } else { try files.removeItem(at: set) }
