import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let output = root.appendingPathComponent("IPAIconNameEditor/Icons", isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let icons: [(String, Int)] = [
    ("ToolIcon20x20@2x.png", 40), ("ToolIcon20x20@3x.png", 60),
    ("ToolIcon29x29@2x.png", 58), ("ToolIcon29x29@3x.png", 87),
    ("ToolIcon40x40@2x.png", 80), ("ToolIcon40x40@3x.png", 120),
    ("ToolIcon60x60@2x.png", 120), ("ToolIcon60x60@3x.png", 180),
    ("ToolIcon76x76@2x~ipad.png", 152),
    ("ToolIcon83.5x83.5@2x~ipad.png", 167)
]

for (name, pixels) in icons {
    let size = CGFloat(pixels)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: nil, width: pixels, height: pixels,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("Cannot create graphics context")
    }
    let colors = [
        CGColor(red: 0.20, green: 0.35, blue: 0.95, alpha: 1),
        CGColor(red: 0.58, green: 0.25, blue: 0.95, alpha: 1)
    ] as CFArray
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size),
                               end: CGPoint(x: size, y: 0), options: [])

    // White picture frame.
    let frame = CGRect(x: size * 0.18, y: size * 0.24, width: size * 0.64, height: size * 0.52)
    let framePath = CGPath(roundedRect: frame, cornerWidth: size * 0.08,
                           cornerHeight: size * 0.08, transform: nil)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    context.addPath(framePath); context.fillPath()

    // Sun and mountains.
    context.setFillColor(CGColor(red: 1, green: 0.72, blue: 0.18, alpha: 1))
    context.fillEllipse(in: CGRect(x: size * 0.58, y: size * 0.58,
                                   width: size * 0.14, height: size * 0.14))
    context.setFillColor(CGColor(red: 0.16, green: 0.62, blue: 0.55, alpha: 1))
    context.beginPath()
    context.move(to: CGPoint(x: size * 0.22, y: size * 0.30))
    context.addLine(to: CGPoint(x: size * 0.42, y: size * 0.55))
    context.addLine(to: CGPoint(x: size * 0.55, y: size * 0.42))
    context.addLine(to: CGPoint(x: size * 0.66, y: size * 0.58))
    context.addLine(to: CGPoint(x: size * 0.79, y: size * 0.30))
    context.closePath(); context.fillPath()

    // Name lines under the picture.
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
    for (y, width) in [(0.15, 0.48), (0.08, 0.34)] {
        let rect = CGRect(x: size * (0.5 - width / 2), y: size * CGFloat(y),
                          width: size * CGFloat(width), height: size * 0.035)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: size * 0.018,
                               cornerHeight: size * 0.018, transform: nil))
        context.fillPath()
    }

    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(
            output.appendingPathComponent(name) as CFURL,
            UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Cannot create \(name)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Cannot write \(name)") }
}
print("Generated \(icons.count) icon files")
