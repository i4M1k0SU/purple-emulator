// The add-on's icon in the Settings app, made of Purple Emulator's own.
//
//     xcrun --sdk macosx swift tweak/settings/icon.swift ICON.png DIRECTORY
//
// writes icon.png, icon@2x.png and icon@3x.png, which PreferenceLoader has by
// the entry's `icon`. The Settings app draws a page's icon as it is given: an
// app's own comes to it with its corners cut already, and so must this one.
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The side of an icon in the Settings app's list, in points.
let side = 29
/// How far a corner goes, as a part of the side: a home-screen icon's.
let corner = 0.225

let given = CommandLine.arguments
guard given.count == 3,
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: given[1]) as CFURL, nil),
      let icon = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    FileHandle.standardError.write(Data("usage: icon.swift ICON.png DIRECTORY\n".utf8))
    exit(1)
}
for scale in 1...3 {
    let pixels = side * scale
    let whole = CGRect(x: 0, y: 0, width: pixels, height: pixels)
    let file = URL(fileURLWithPath: given[2])
        .appendingPathComponent(scale == 1 ? "icon.png" : "icon@\(scale)x.png")
    guard let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let to = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        exit(1)
    }
    canvas.interpolationQuality = .high
    canvas.addPath(RoundedRectangle(cornerRadius: Double(pixels) * corner, style: .continuous).path(in: whole).cgPath)
    canvas.clip()
    canvas.draw(icon, in: whole)
    CGImageDestinationAddImage(to, canvas.makeImage()!, nil)
    guard CGImageDestinationFinalize(to) else { exit(1) }
}
