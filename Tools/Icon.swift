// Draws the Move Live app icon and writes every size `iconutil` needs.
// Usage: icon <output.iconset>

import AppKit
import ImageIO
import SwiftUI

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [
        CGFloat((hex >> 16) & 0xff) / 255,
        CGFloat((hex >> 8) & 0xff) / 255,
        CGFloat(hex & 0xff) / 255,
        alpha,
    ])!
}

/// Rounded rectangle with the continuous corners macOS uses for app icons.
func squircle(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
}

func circle(_ center: CGPoint, _ radius: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                             width: radius * 2, height: radius * 2), transform: nil)
}

extension CGContext {
    /// Fills `path` with a top-to-bottom gradient spanning its bounds.
    func fill(_ path: CGPath, top: CGColor, bottom: CGColor) {
        let gradient = CGGradient(colorsSpace: colorSpace, colors: [top, bottom] as CFArray, locations: nil)!
        let box = path.boundingBox
        saveGState()
        addPath(path)
        clip()
        drawLinearGradient(gradient, start: CGPoint(x: box.midX, y: box.maxY),
                           end: CGPoint(x: box.midX, y: box.minY), options: [])
        restoreGState()
    }

    func fill(_ path: CGPath, _ fillColor: CGColor) {
        addPath(path)
        setFillColor(fillColor)
        fillPath()
    }
}

/// All geometry is on a 1024-point canvas with the origin at the bottom left.
func drawIcon(in context: CGContext, pixels: Int) {
    // Small sizes drop the tilt, bezel and signal ring and use heavier shapes.
    // At 16 px, where one pixel is 64 points, writing becomes two pixel-aligned lines.
    let small = pixels <= 32
    let tiny = pixels <= 16
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)

    let tile = squircle(CGRect(x: 100, y: 100, width: 824, height: 824), 185)
    context.saveGState()
    // Shadow geometry ignores the current transform, so scale it by hand.
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: color(0x000000, 0.35))
    context.fill(tile, color(0x14191c))
    context.restoreGState()
    context.fill(tile, top: color(0x323b40), bottom: color(0x101416))

    // Hairline highlight, brightest along the top edge.
    let edge = tile.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 10)
    context.saveGState()
    context.addPath(tile)
    context.clip()
    context.fill(edge, top: color(0xffffff, 0.24), bottom: color(0xffffff, 0.03))
    context.restoreGState()

    let dot = small ? CGPoint(x: 704, y: 704) : CGPoint(x: 684, y: 726)
    let dotRadius: CGFloat = small ? 128 : 76
    let gapRadius: CGFloat = small ? 178 : 142

    // The tablet, with a bite taken out of it so the dot sits clear of the paper.
    context.saveGState()
    context.addRect(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    context.addPath(circle(dot, gapRadius))
    context.clip(using: .evenOdd)
    context.translateBy(x: small ? 480 : 492, y: small ? 512 : 500)
    if !small { context.rotate(by: 7 * .pi / 180) }

    let body = small
        ? CGRect(x: -224, y: tiny ? -256 : -288, width: 448, height: tiny ? 512 : 576)
        : CGRect(x: -202, y: -284, width: 404, height: 568)
    let shell = squircle(body, small ? 64 : 58)
    if small {
        context.fill(shell, color(0xf6f2e8))
    } else {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -18 * scale), blur: 44 * scale, color: color(0x000000, 0.5))
        context.fill(shell, color(0x6d797d))
        context.restoreGState()
        context.fill(shell, top: color(0xa9b4b6), bottom: color(0x5d696d))
        context.fill(squircle(body.insetBy(dx: 20, dy: 20), 40), top: color(0xfbf8f0), bottom: color(0xe9e3d5))
    }

    if tiny {
        context.fill(CGPath(rect: CGRect(x: -160, y: -64, width: 320, height: 64), transform: nil), color(0x1b2124))
        context.fill(CGPath(rect: CGRect(x: -160, y: -192, width: 192, height: 64), transform: nil), color(0x1b2124))
    } else {
        drawPenStroke(in: context, width: small ? 46 : 34)
    }
    context.restoreGState()

    // Live dot.
    if !small {
        context.addPath(circle(dot, 108))
        context.setStrokeColor(color(0x5fe6bb, 0.5))
        context.setLineWidth(16)
        context.strokePath()
    }
    context.fill(circle(dot, dotRadius), top: color(0x86f5d0), bottom: color(0x3fd3a4))
}

/// One pen stroke: a handwritten M that trails off along the baseline.
func drawPenStroke(in context: CGContext, width: CGFloat) {
    let stroke = CGMutablePath()
    stroke.move(to: CGPoint(x: -122, y: -116))
    stroke.addCurve(to: CGPoint(x: -58, y: 62), control1: CGPoint(x: -104, y: -40), control2: CGPoint(x: -84, y: 62))
    stroke.addCurve(to: CGPoint(x: -8, y: -76), control1: CGPoint(x: -34, y: 62), control2: CGPoint(x: -30, y: -76))
    stroke.addCurve(to: CGPoint(x: 52, y: 62), control1: CGPoint(x: 14, y: -76), control2: CGPoint(x: 26, y: 62))
    stroke.addCurve(to: CGPoint(x: 132, y: -84), control1: CGPoint(x: 86, y: 62), control2: CGPoint(x: 62, y: -164))
    context.addPath(stroke)
    context.setStrokeColor(color(0x1b2124))
    context.setLineWidth(width)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.strokePath()
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("icon: \(message)\n".utf8))
    exit(1)
}

func writePNG(pixels: Int, to url: URL) {
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { fail("cannot create a \(pixels) px canvas") }
    drawIcon(in: context, pixels: pixels)
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
    else { fail("cannot encode \(url.lastPathComponent)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fail("cannot write \(url.lastPathComponent)") }
}

guard CommandLine.arguments.count == 2 else { fail("usage: icon <output.iconset>") }
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
} catch {
    fail(error.localizedDescription)
}
for points in [16, 32, 128, 256, 512] {
    writePNG(pixels: points, to: output.appendingPathComponent("icon_\(points)x\(points).png"))
    writePNG(pixels: points * 2, to: output.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
