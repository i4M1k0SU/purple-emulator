// A crawl's screenshots on one page, for reading many screens at a glance.
//
//     contact_sheet OUT.jpg COLUMNS CELL_WIDTH TITLE LABEL=PATH...
//
// Built by tools/compat/report.py with swiftc and run once per app. A page of
// twenty small screens is what a person -- or Claude, reading the survey -- can
// look over in one go: a black screen, a picture on its side, a dialogue that
// never went away or a screen that never changed are all visible at this size,
// and none of them needs the screen at full resolution to be seen.

import AppKit

let args = CommandLine.arguments
guard args.count >= 5, let columns = Int(args[2]), let cell = Double(args[3]) else {
    FileHandle.standardError.write("usage: contact_sheet OUT.jpg COLUMNS CELL_WIDTH TITLE LABEL=PATH...\n"
        .data(using: .utf8)!)
    exit(2)
}
let title = args[4]
let entries: [(String, NSImage)] = args.dropFirst(5).compactMap { item in
    guard let eq = item.firstIndex(of: "=") else { return nil }
    let label = String(item[..<eq])
    let path = String(item[item.index(after: eq)...])
    guard let image = NSImage(contentsOfFile: path) else { return nil }
    return (label, image)
}
guard !entries.isEmpty else { exit(1) }

// Cells as tall as the tallest picture needs at this width, so a sheet that
// mixes upright and turned screens still lines up.
let aspect = entries.map { $0.1.size.height / max($0.1.size.width, 1) }.max() ?? 1.5
let label = 18.0, gap = 8.0, header = 30.0
let cellHeight = cell * aspect
let rows = (entries.count + columns - 1) / columns
let width = Double(columns) * (cell + gap) + gap
let height = header + Double(rows) * (cellHeight + label + gap) + gap

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width),
                                 pixelsHigh: Int(height), bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                 bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
NSColor(white: 0.18, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: width, height: height).fill()

let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.white]
let labelAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
    .foregroundColor: NSColor(white: 0.85, alpha: 1)]
(title as NSString).draw(at: NSPoint(x: gap, y: height - header + 8), withAttributes: titleAttrs)

for (i, (text, image)) in entries.enumerated() {
    let col = i % columns, row = i / columns
    let x = gap + Double(col) * (cell + gap)
    // AppKit's origin is the bottom left; rows run down from the header.
    let top = height - header - Double(row) * (cellHeight + label + gap)
    (text as NSString).draw(at: NSPoint(x: x, y: top - label + 3), withAttributes: labelAttrs)
    let box = NSRect(x: x, y: top - label - cellHeight, width: cell, height: cellHeight)
    NSColor.black.setFill()
    box.fill()
    let s = image.size
    let k = min(box.width / max(s.width, 1), box.height / max(s.height, 1))
    let fit = NSRect(x: box.midX - s.width * k / 2, y: box.midY - s.height * k / 2,
                     width: s.width * k, height: s.height * k)
    image.draw(in: fit)
}
NSGraphicsContext.restoreGraphicsState()

guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
else { exit(1) }
try jpeg.write(to: URL(fileURLWithPath: args[1]))
