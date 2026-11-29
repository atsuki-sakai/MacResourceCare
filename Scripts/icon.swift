// Generate the bundled icon using AppKit so a fresh checkout can build offline.
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let target = URL(fileURLWithPath: CommandLine.arguments[1])
let background = CGColor(red: 0.045, green: 0.19, blue: 0.23, alpha: 1)
let highlight = CGColor(red: 0.29, green: 0.94, blue: 0.74, alpha: 1)

func makeIcon(_ pixels: Int, filename: String) throws {
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.coderInvalidValue) }
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let base = CGPath(roundedRect: CGRect(x: 78, y: 78, width: 868, height: 868), cornerWidth: 200, cornerHeight: 200, transform: nil)
    ctx.setFillColor(background)
    ctx.addPath(base)
    ctx.fillPath()
    ctx.setLineWidth(52)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(highlight)
    ctx.move(to: CGPoint(x: 215, y: 485))
    for point in [(344, 485), (418, 624), (520, 330), (622, 685), (698, 510), (810, 510)] {
        ctx.addLine(to: CGPoint(x: point.0, y: point.1))
    }
    ctx.strokePath()
    guard let cgImage = ctx.makeImage(),
          let out = CGImageDestinationCreateWithURL(target.appendingPathComponent(filename) as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(out, cgImage, nil)
    guard CGImageDestinationFinalize(out) else { throw CocoaError(.fileWriteUnknown) }
}

for size in [16, 32, 128, 256, 512] {
    try makeIcon(size, filename: "icon_\(size)x\(size).png")
    try makeIcon(size * 2, filename: "icon_\(size)x\(size)@2x.png")
}
