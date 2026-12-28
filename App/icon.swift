// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Draws the icon of the app: a wire, and in the middle of it a tone. build.sh runs it.
//
//   swift App/icon.swift <folder.iconset>
import AppKit

guard CommandLine.arguments.count == 2 else { exit(1) }
let folder = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, 1])!
}

/// Everything lies on a square from 0 to 1.
func draw(in c: CGContext, isSmall: Bool) {
    let plate = CGPath(
        roundedRect: CGRect(x: 0, y: 0, width: 1, height: 1), cornerWidth: 0.225, cornerHeight: 0.225,
        transform: nil)
    c.addPath(plate)
    c.clip()
    let colors = [color(0.17, 0.20, 0.42), color(0.06, 0.07, 0.18)] as CFArray
    c.drawLinearGradient(
        CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!, start: CGPoint(x: 0.5, y: 1),
        end: CGPoint(x: 0.5, y: 0), options: [])
    let line = CGMutablePath()
    line.move(to: CGPoint(x: -0.1, y: 0.5))
    for i in 0...400 {
        let x = Double(i) / 400
        // Straight at both ends, and in between a few waves that come and go.
        let swell = pow(max(0, cos((x - 0.5) * .pi / 0.72)), 1.5)
        let waves = isSmall ? 2.0 : 3.0
        line.addLine(to: CGPoint(x: x, y: 0.5 + 0.30 * swell * sin((x - 0.5) * 2 * .pi * waves / 0.72)))
    }
    line.addLine(to: CGPoint(x: 1.1, y: 0.5))
    c.addPath(line)
    c.setLineWidth(isSmall ? 0.09 : 0.055)
    c.setLineJoin(.round)
    c.replacePathWithStrokedPath()
    c.clip()
    let shine = [color(0.30, 0.85, 0.78), color(1.0, 0.80, 0.35), color(0.30, 0.85, 0.78)] as CFArray
    c.drawLinearGradient(
        CGGradient(colorsSpace: space, colors: shine, locations: [0.08, 0.5, 0.92])!, start: .zero,
        end: CGPoint(x: 1, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let c = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // As in Apple's template: the plate fills 824 of 1024 points.
        let margin = pixels < 64 ? 0.04 : 0.0977
        c.scaleBy(x: Double(pixels), y: Double(pixels))
        c.translateBy(x: margin, y: margin)
        c.scaleBy(x: 1 - 2 * margin, y: 1 - 2 * margin)
        draw(in: c, isSmall: pixels < 64)
        let picture = NSBitmapImageRep(cgImage: c.makeImage()!)
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        do {
            try picture.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
        } catch {
            print("cannot be written: \(name)")
            exit(1)
        }
    }
}
