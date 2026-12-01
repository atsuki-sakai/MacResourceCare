// Generate the bundled icon using AppKit so a fresh checkout can build offline.
//
// Motif: parallel task streams start tangled, out of phase and warm (load) on the left, then settle
// into one calm, synchronised breath on the right while stale particles (caches) evaporate.
// Sizes up to 32px drop the fine detail and draw pixel-aligned strokes so the lines stay legible.
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let target = URL(fileURLWithPath: CommandLine.arguments[1])
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
                                           CGFloat(hex & 0xFF) / 255, alpha])!
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

func smoothstep(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat {
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
}

// Big Sur icon grid: an 824pt body centred on the 1024pt canvas.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)

// Continuous-curvature corners: each corner is a superellipse quarter that meets the straight edges
// with zero curvature, which is what makes Apple's squircle look smoother than a plain rounded rect.
func squircle(_ rect: CGRect, corner: CGFloat = 290, exponent: CGFloat = 3.4) -> CGPath {
    let path = CGMutablePath()
    // Corner centres in counter-clockwise order starting from the top right.
    let corners = [
        CGPoint(x: rect.maxX - corner, y: rect.maxY - corner),
        CGPoint(x: rect.minX + corner, y: rect.maxY - corner),
        CGPoint(x: rect.minX + corner, y: rect.minY + corner),
        CGPoint(x: rect.maxX - corner, y: rect.minY + corner),
    ]
    let steps = 90
    for (index, center) in corners.enumerated() {
        for i in 0...steps {
            let theta = (CGFloat(index) + CGFloat(i) / CGFloat(steps)) * .pi / 2
            let c = cos(theta), s = sin(theta)
            let x = center.x + corner * (c < 0 ? -1 : 1) * pow(abs(c), 2 / exponent)
            let y = center.y + corner * (s < 0 ? -1 : 1) * pow(abs(s), 2 / exponent)
            index == 0 && i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

struct Stream {
    /// Where the stream enters, measured in lane pitches from its own lane: the streams start shuffled.
    let entry: CGFloat
    let phase: CGFloat
}

let streams = [
    Stream(entry: -1.9, phase: 0.6),
    Stream(entry: 1.35, phase: 2.9),
    Stream(entry: 1.2, phase: 4.7),
]

let streamStart: CGFloat = 232
let streamEnd: CGFloat = 796

enum Detail { case full, medium, compact }

func streamPath(_ stream: Stream, detail: Detail, lane: CGFloat, pitch: CGFloat, breath: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let steps = 300
    for i in 0...steps {
        let u = CGFloat(i) / CGFloat(steps)
        let x = streamStart + (streamEnd - streamStart) * u
        // Each stream is combed from its shuffled entry into its own lane, then all of them share one
        // gentle breath. A little turbulence rides on the tangled part only at large sizes.
        let sorted = smoothstep(0, 0.56, u)
        // Small sizes enter on whole lanes so the crossing lands on pixel centres instead of smearing.
        let entry = detail == .compact ? stream.entry.rounded() : stream.entry
        var y = lane + entry * pitch * (1 - sorted)
        if detail == .full { y += sin(u * 2 * .pi * 2.4 + stream.phase) * pitch * 0.2 * (1 - smoothstep(0.1, 0.5, u)) }
        y += sin((u - 0.62) * 2 * .pi * 1.05) * breath * smoothstep(0.4, 0.7, u)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    return path
}

let ember = rgb(0xFF8C78)
let lilac = rgb(0xC9A8F0)
let aqua = rgb(0x86E3FF)
let mint = rgb(0x74F7CF)

func drawBackground(_ ctx: CGContext, detail: Detail) {
    let shape = squircle(body)

    // Soft drop shadow beneath the body, as on Big Sur app icons.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.36))
    ctx.addPath(shape)
    ctx.setFillColor(rgb(0x0A1430))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    // Deep indigo at the bottom rising into ink teal, lit from above.
    ctx.drawLinearGradient(gradient([(0, rgb(0x060B24)), (0.5, rgb(0x0C2546)), (1, rgb(0x15507A))]),
                           start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    // Cool glow where the streams settle; a faint warm haze where they are still tangled.
    ctx.drawRadialGradient(gradient([(0, rgb(0x1FA3A0, 0.5)), (1, rgb(0x1FA3A0, 0))]),
                           startCenter: CGPoint(x: 690, y: 500), startRadius: 0,
                           endCenter: CGPoint(x: 690, y: 500), endRadius: 420, options: [])
    ctx.drawRadialGradient(gradient([(0, rgb(0xFF7E6B, 0.16)), (1, rgb(0xFF7E6B, 0))]),
                           startCenter: CGPoint(x: 280, y: 540), startRadius: 0,
                           endCenter: CGPoint(x: 280, y: 540), endRadius: 260, options: [])
    // Top sheen.
    ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0)), (1, rgb(0xFFFFFF, detail == .compact ? 0.05 : 0.09))]),
                           start: CGPoint(x: 512, y: 560), end: CGPoint(x: 512, y: 924), options: [])
    ctx.restoreGState()

    if detail != .compact {
        // Hairline rim: bright along the top edge, fading out towards the bottom.
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.setLineWidth(6)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.03)), (0.55, rgb(0xFFFFFF, 0.05)), (1, rgb(0xFFFFFF, 0.3))]),
                               start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
        ctx.restoreGState()
    }
}

func strokeWithGradient(_ ctx: CGContext, _ path: CGPath, width: CGFloat, colors: CGGradient) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(colors, start: CGPoint(x: streamStart, y: 0), end: CGPoint(x: streamEnd, y: 0),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

func drawStreams(_ ctx: CGContext, detail: Detail, pixels: Int) {
    let unit = 1024 / CGFloat(pixels)
    let width: CGFloat, pitch: CGFloat, breath: CGFloat, centre: CGFloat
    switch detail {
    case .full:
        (width, pitch, breath, centre) = (42, 114, 20, 488)
    case .medium:
        (width, pitch, breath, centre) = (58, 124, 0, 500)
    case .compact:
        // Pixel-aligned strokes so the lines stay crisp: 16px -> 1px lines on pixel centres, 3px apart;
        // 32px -> 2px lines on pixel boundaries, 5px apart.
        let small = pixels <= 16
        (width, pitch, breath) = ((small ? 1 : 2) * unit, (small ? 3 : 5) * unit, 0)
        centre = (small ? 7.5 : 16) * unit
    }
    let palette = gradient([(0, ember), (0.3, lilac), (0.58, aqua), (1, mint)])

    let paths = streams.enumerated().map { index, stream in
        streamPath(stream, detail: detail, lane: centre + CGFloat(1 - index) * pitch, pitch: pitch, breath: breath)
    }

    func strokeAll(width: CGFloat) {
        for path in paths {
            ctx.addPath(path)
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
        }
    }

    if detail == .full {
        // Halo only: the lines' own bodies are punched out of the glow so the gaps at the crossings
        // show the background instead of a tinted band.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 34, color: rgb(0x74F7CF, 0.32))
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setStrokeColor(rgb(0x74F7CF))
        strokeAll(width: width)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        strokeAll(width: width)
        ctx.restoreGState()
        ctx.endTransparencyLayer()
    }

    // The streams share one layer so each can clear a gutter through the ones beneath it: the crossings
    // read as a weave, while the background around the lines stays untouched.
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    for path in paths {
        if detail != .compact {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.addPath(path)
            ctx.setLineWidth(width + (detail == .full ? 22 : 26))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }
        strokeWithGradient(ctx, path, width: width, colors: palette)
        if detail == .full {
            // Specular line along the upper edge so each stream reads as a lit, rounded tube.
            ctx.saveGState()
            ctx.addPath(path)
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.translateBy(x: 0, y: width * 0.24)
            ctx.setAlpha(0.32)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.addPath(path)
            ctx.setLineWidth(width * 0.3)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setStrokeColor(rgb(0xFFFFFF))
            ctx.strokePath()
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }
    }
    ctx.endTransparencyLayer()
}

// Stale cache particles lifting off the tangled region, shrinking and fading as they rise.
func drawParticles(_ ctx: CGContext) {
    let particles: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (318, 694, 14, 0.9), (378, 742, 10.5, 0.7), (284, 760, 8, 0.5), (436, 714, 7.5, 0.55),
        (344, 808, 6, 0.38), (420, 786, 5, 0.32), (300, 826, 4, 0.22), (472, 760, 4, 0.26),
    ]
    for (x, y, r, alpha) in particles {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: r * 2, color: rgb(0xFFB4A3, alpha * 0.9))
        ctx.setFillColor(rgb(0xFFE2DA, alpha))
        ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        ctx.restoreGState()
    }
}

func makeIcon(_ pixels: Int, filename: String) throws {
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.coderInvalidValue)
    }
    let detail: Detail = pixels <= 32 ? .compact : (pixels < 128 ? .medium : .full)
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    drawBackground(ctx, detail: detail)
    if detail == .full { drawParticles(ctx) }
    drawStreams(ctx, detail: detail, pixels: pixels)

    guard let cgImage = ctx.makeImage(),
          let out = CGImageDestinationCreateWithURL(target.appendingPathComponent(filename) as CFURL,
                                                    UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(out, cgImage, nil)
    guard CGImageDestinationFinalize(out) else { throw CocoaError(.fileWriteUnknown) }
}

for size in [16, 32, 128, 256, 512] {
    try makeIcon(size, filename: "icon_\(size)x\(size).png")
    try makeIcon(size * 2, filename: "icon_\(size)x\(size)@2x.png")
}
