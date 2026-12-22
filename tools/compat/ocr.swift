// The text in a screenshot, for the crawl: where a GL game's buttons are.
//
//     ocr PNG
//
// One line per piece of text Vision reads: "x y w h confidence<TAB>text", the
// box normalised to the picture and measured from its top-left corner, which
// is how UIKit measures. Nothing on a GL surface says where its buttons are,
// and the grid the crawler fell back to can miss them: buttons 25 points tall
// sit between its rows. Almost every one of them has a word on it -- OFFLINE
// PLAY, Retry, START, はい -- and a word is what this finds. Built by crawl.py
// with swiftc the first time it is needed.

import CoreGraphics
import Foundation
import ImageIO
import Vision

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: ocr PNG\n".data(using: .utf8)!)
    exit(2)
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    FileHandle.standardError.write("ocr: cannot read \(url.path)\n".data(using: .utf8)!)
    exit(1)
}
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
// Japanese first: most of the corpus is, and the English on a Japanese
// button reads either way.
request.recognitionLanguages = ["ja-JP", "en-US"]
// A button says what it says; correcting it towards a dictionary word turns
// "OFFLINE PLAY" into something nobody drew.
request.usesLanguageCorrection = false
do {
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
} catch {
    FileHandle.standardError.write("ocr: \(error)\n".data(using: .utf8)!)
    exit(1)
}
for observation in request.results ?? [] {
    guard let best = observation.topCandidates(1).first else { continue }
    // Vision's box is normalised with its origin at the bottom-left.
    let b = observation.boundingBox
    let text = best.string.replacingOccurrences(of: "\t", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
    print(String(format: "%.4f %.4f %.4f %.4f %.2f\t", b.minX, 1 - b.maxY, b.width,
                 b.height, best.confidence) + text)
}
