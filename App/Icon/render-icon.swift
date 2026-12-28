// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Turns icon.svg and icon-small.svg into the files that the programs need. Needs a Mac.
//
//   swift render-icon.swift <folder with both SVG files> <output folder>
//
// It writes png/icon-<size>.png, Tonewire.ico for Windows, and Tonewire.iconset for macOS, where Apple wants an
// empty margin around the plate.
import AppKit

guard CommandLine.arguments.count == 3 else {
    print("swift render-icon.swift <folder with both SVG files> <output folder>")
    exit(1)
}
let source = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
let output = URL(filePath: CommandLine.arguments[2], directoryHint: .isDirectory)
guard let large = NSImage(contentsOf: source.appending(path: "icon.svg")),
      let small = NSImage(contentsOf: source.appending(path: "icon-small.svg"))
else {
    print("icon.svg or icon-small.svg is missing")
    exit(1)
}

/// `margin`: how much stays empty on every side, as a part of the whole.
func render(_ pixels: Int, margin: Double = 0) -> CGContext {
    let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    let whole = CGRect(x: 0, y: 0, width: pixels, height: pixels)
    (pixels > 32 ? large : small).draw(in: whole.insetBy(dx: margin * Double(pixels), dy: margin * Double(pixels)))
    return context
}

func png(_ context: CGContext) -> Data {
    NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

/// A picture as old versions of Windows want it in an icon: rows from the bottom, blue first, alpha not multiplied.
func bitmap(_ context: CGContext) -> Data {
    let (size, pixels) = (context.width, context.data!.assumingMemoryBound(to: UInt8.self))
    var data = Data()
    func add(_ values: UInt32...) { for v in values { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } } }
    add(40, UInt32(size), UInt32(size * 2), 32 << 16 | 1, 0, 0, 0, 0, 0, 0)
    for y in (0..<size).reversed() {
        for x in 0..<size {
            let p = pixels + (y * size + x) * 4
            let alpha = Int(p[3])
            func plain(_ i: Int) -> UInt8 { alpha == 0 ? 0 : UInt8(min(255, (Int(p[i]) * 255 + alpha / 2) / alpha)) }
            data.append(contentsOf: [plain(2), plain(1), plain(0), p[3]])
        }
    }
    // The old mask with one bit per pixel. Zero: the alpha above counts.
    data.append(Data(count: (size + 31) / 32 * 4 * size))
    return data
}

func icon(_ sizes: [Int]) -> Data {
    let pictures = sizes.map { size in size < 256 ? bitmap(render(size)) : png(render(size)) }
    var data = Data([0, 0, 1, 0, UInt8(sizes.count), 0])
    var place = UInt32(6 + 16 * sizes.count)
    for (size, picture) in zip(sizes, pictures) {
        let side = UInt8(size % 256)
        data.append(contentsOf: [side, side, 0, 0, 1, 0, 32, 0])
        for v in [UInt32(picture.count), place] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        place += UInt32(picture.count)
    }
    return pictures.reduce(data, +)
}

do {
    let (pictures, set) = (output.appending(path: "png"), output.appending(path: "Tonewire.iconset"))
    for folder in [pictures, set] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    for size in [16, 32, 48, 64, 128, 256, 512, 1024] {
        try png(render(size)).write(to: pictures.appending(path: "icon-\(size).png"))
    }
    try icon([16, 20, 24, 32, 40, 48, 64, 256]).write(to: output.appending(path: "Tonewire.ico"))
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            // macOS 27 puts a gray frame around these two, whatever they look like. Without them it takes the next
            // larger one.
            if scale == 1, size < 64 { continue }
            // As in Apple's template, the plate fills 824 of 1024 points. The small one has whole pixels as its margin.
            let picture = render(size * scale, margin: size * scale < 64 ? 0.0625 : 0.0977)
            try png(picture).write(to: set.appending(path: "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
        }
    }
} catch {
    print(error.localizedDescription)
    exit(1)
}
