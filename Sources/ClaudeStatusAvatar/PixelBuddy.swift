import AppKit

/// The default face when a project has no picture: a small pixel-art robot in
/// the project's colour, drawn from the sprite below. Asleep, it closes its
/// eyes; the grey wash and the z's on top come from the layer view as before.
enum PixelBuddy {
    /// The left half of a 20×20 sprite; the right half mirrors it (its
    /// highlights become plain body colour, so the light comes from one side).
    ///
    ///     K outline   A body    L highlight   a shade
    ///     D visor     W eyes and smile        C blush   . background
    static let leftHalf = [
        "..........",
        "........KK",
        ".......KLA",
        "........KK",
        ".........K",
        "...KKKKKKK",
        "..KLLAAAAA",
        ".KKAKKKKKK",
        "KaKAKDDDDD",
        "KaKAKDWWDD",
        "KaKAKDWWDD",
        "KaKAKCDDDD",
        ".KKAKDDWDD",
        "..KAKDDDWW",
        "..KAKKKKKK",
        "..KaAAAAAA",
        "...KKKKKKK",
        "......KaaA",
        "....KaaaaA",
        "...KaaaaaA",
    ]

    /// Rows of the eyes: the top one goes dark when they close, the bottom one
    /// stays as a line.
    static let eyeTopRow = 9

    static func sprite(eyesClosed: Bool) -> [[Character]] {
        leftHalf.enumerated().map { row, line in
            var left = Array(line)
            if eyesClosed && row == eyeTopRow { left = left.map { $0 == "W" ? "D" : $0 } }
            let right = left.reversed().map { $0 == "L" ? Character("A") : $0 }
            return left + right
        }
    }

    /// 10 px a cell, 200 px in all: the face is 50 pt, so on a 2x screen each
    /// cell is exactly 5 px and the edges stay sharp.
    static func image(color: NSColor, eyesClosed: Bool) -> CGImage? {
        let grid = sprite(eyesClosed: eyesClosed)
        let cell = 10
        let side = grid.count * cell
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setShouldAntialias(false)
        let colors = palette(for: color)
        ctx.setFillColor(colors["."]!)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        for (row, line) in grid.enumerated() {
            for (col, ch) in line.enumerated() where ch != "." {
                guard let c = colors[ch] else { continue }
                ctx.setFillColor(c)
                // Core Graphics counts rows from the bottom.
                ctx.fill(CGRect(x: col * cell, y: side - (row + 1) * cell, width: cell, height: cell))
            }
        }
        return ctx.makeImage()
    }

    static func palette(for color: NSColor) -> [Character: CGColor] {
        let base = color.usingColorSpace(.sRGB) ?? NSColor.systemBlue
        func mix(_ other: NSColor, _ amount: CGFloat) -> CGColor {
            (base.blended(withFraction: amount, of: other) ?? base).cgColor
        }
        return [
            ".": mix(.white, 0.8),
            "K": mix(.black, 0.62),
            "A": base.cgColor,
            "L": mix(.white, 0.45),
            "a": mix(.black, 0.25),
            "D": NSColor(srgbRed: 0.10, green: 0.12, blue: 0.19, alpha: 1).cgColor,
            "W": NSColor(srgbRed: 0.80, green: 0.98, blue: 1.00, alpha: 1).cgColor,
            "C": NSColor(srgbRed: 1.00, green: 0.55, blue: 0.66, alpha: 1).cgColor,
        ]
    }
}
