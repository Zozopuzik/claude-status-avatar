import AppKit

/// Pixel faces of the roles, drawn in the robot's style (PixelBuddy): a
/// 20×20 sprite, an outline a shade of the role colour, a highlight on one
/// side, and the same 10 px cells, so every tile has the same pixel size.
/// The states animate as for any face (AvatarLayerView): the ring spins, the
/// face bobs, the grey wash and the z's come on top; asleep, the eyes close.
///
///     Role colour:  . background  K outline  A body  L highlight  a shade
///     Fixed:        D visor  W eye light  C blush  k near-black  g G H greys
///                   S screen glow  R r reds  Y y golds  B b browns  w white
///                   l paper line  O lens  N n greens  p P light and amber
///
/// All drawn here, for this app; no outside art.
enum RoleSprites {
    struct Sprite {
        let rows: [String]
        /// Rows that change when the eyes close.
        let closed: [Int: String]
    }

    static let sprites: [String: Sprite] = [
        "kodzilla": Sprite(rows: [
            ".......KK...........",
            "......KPPK.KKKK.....",
            "...KK.KPPKKLLAAKK...",
            "..KPPKKKKLLAAAAAAK..",
            "..KPPPKLLAAAAAAAAK..",
            "...KKKLAAAAAAAAAAAK.",
            "..KK.KAAKKKAAAKKAAK.",
            ".KPPKKAKWWkKAKWkKAAK",
            ".KPPPKAKWkkKAAKKAAAK",
            "..KKKKAAKKKAAAAAAKAK",
            "..KK.KACAKKKKKKKKKKK",
            ".KPPKKAAKwKwKwKwKK..",
            ".KPPPKAAAAAAAAAAAK..",
            "..gHHAAHHHHHHAAHHg..",
            "..gGGKKGGGGGGKKGGg..",
            "..gGGGGGSGGSGGGGGg..",
            "..gGGGGSGGGGSGGGGg..",
            "..gGGGGGSGGSGGGGGg..",
            "..gGGGGGGGGGGGGGGg..",
            "...gggggggggggggg...",
        ], closed: [7: ".KPPKKAKKKKKAKKKKAAK", 8: ".KPPPKAAAAAAAAAAAAAK"]),
        "bagoed": Sprite(rows: [
            "....................",
            "......k......k......",
            ".....kk......kk.....",
            "......k......k......",
            ".......k....k.......",
            ".....KKKKKKKKKK.....",
            "....KLLAAAAAAAAK....",
            "...KLAAAAAAAAAAAK...",
            "..KAAKKKAAAAKKKAAK..",
            "..KAKWWkKAAKWWkKAK..",
            "..KAKWkkKAAKWkkKAK..",
            "..KAAKKKAAAAKKKAAK..",
            "..KCAyAAKKKKAAyACK..",
            "..KAAyyKDwwDKyyAAK..",
            "..KaaaaaakkkaaaaaK..",
            "..KaakaRRkRaakaaaK..",
            "..KaakRkRkRkakaaaK..",
            "..KaakRRRkRRRkaaaK..",
            "...KaaakkkkkaaaaK...",
            ".....KKKKKKKKKK.....",
        ], closed: [9: "..KAKKKKKAAKKKKKAK..", 10: "..KAAAAAAAAAAAAAAK.."]),
        "sherlock": Sprite(rows: [
            "........bBBb........",
            "......KKKKKKKK......",
            ".....KBbBbBbBbK.....",
            "....KbBbBbBbBbBK....",
            "...KBbBbBbBbBbBbK...",
            "..KKBBBBBBBBBBBBKK..",
            ".KBBKKKKBBBBKKKKBBK.",
            "KBbBKDDDDKKKKkkkkBbK",
            "KbBBKDDDDDDDkOOOOkBK",
            "KBbBKDWWDDDkOWWWOkbK",
            "KbBBKDWWDDDkOWWDOkBK",
            "KBbBKCDDDDDkOWDDOkK.",
            ".KBBKDDWDDDkOOOOOk..",
            "..KAKDDDWWWWkkkkkBk.",
            "..KAKKKKKKKKKKKKKKBk",
            "..KaAAAAAAAAAAAAaKBk",
            "...KKKKKKKKKKKKKKKBk",
            "......KaaAAaaK...kBk",
            "....KaaaaAAaaaaK.kk.",
            "...KaaaaaAAaaaaaK...",
        ], closed: [9: "KBbBKDDDDDDkOOOOOkbK", 10: "KbBBKDWWDDDkOWWWOkBK"]),
        "doproschik": Sprite(rows: [
            ".........kk.........",
            "........kggk........",
            "......kgGGGGgk......",
            ".....kgGGGGGGgk.....",
            "....kggggYYggggk....",
            "..p...pppYYppp...p..",
            "...KKKKKKKKKKKKKK...",
            "..KLLAAAAAAAAAAAAK..",
            ".KKAKKKKKKKKKKKKAKK.",
            "KaKAKDkkkDDDkkkKAKaK",
            "KaKAKDDDDDDDDDDKAKaK",
            "KaKAKDWWWDDWWWDKAKaK",
            "KaKAKCDDDDDDDDCKAKaK",
            ".KKAKDDDDKKDDDDKAKK.",
            "..KAKkkkkkkkkkKKAK..",
            "..KaAkHwlwlwlwkAaK..",
            "...KKkwwwwwwwwkKK...",
            "....KkwllllllwkK....",
            "....KkwwwwwwwwkaK...",
            "...KaakkkkkkkkaaaK..",
        ], closed: [11: "KaKAKDDDDDDDDDDKAKaK"]),
        "pridira": Sprite(rows: [
            "....................",
            "........KKKK........",
            ".......KLAAAK.......",
            "........KKKK........",
            ".........KK.........",
            "...KKKKKKKKKKKKKK...",
            "..KLLAAAAAAAAAAAAK..",
            ".KKAKKKKKKKKKKKKAKK.",
            "KaKAKDDDDDDDDwwwAKaK",
            "KaKAwwwwwDDwwwwwAKaK",
            "KaKAwDDDwwwwDWWwAKaK",
            "KaKAwDWWwDDwDWWwAKaK",
            ".KKAwwwwwDDwwwwwAKKw",
            "..KAKDDDDDDDDDDKAKwR",
            "..KAKDDDWWWWWDDKAwRR",
            "..KaKKKKKKKKKKKKwRRk",
            "...KKKKKKKKKKKKwRRK.",
            "......KaaAAaaKwRRk..",
            "....KaaaaAAaaKRRk...",
            "...KaaaaaAAaaKkk....",
        ], closed: [10: "KaKAwDDDwwwwDDDwAKaK", 11: "KaKAwWWWwDDwWWWwAKaK"]),
        "director": Sprite(rows: [
            ".......kkkkkk.......",
            ".......kgkkkkk......",
            ".......kgkkkkk......",
            ".......kgkkkkk......",
            ".......RRRRRRR......",
            "...kkkkkkkkkkkkkk...",
            "..KLLAAAAAAAAAAAAK..",
            ".YKAKKKKKKKKKKKKAKY.",
            "KYYAKDDDDDDDDDDKAYYK",
            "KaYYYyYYYYYYYYyYYYaK",
            "KaKYyWWyYYYYyWWyYKaK",
            "KaKAYyyYyDDyYyyYAKaK",
            ".KKAKYYDDDDDDYYKyKK.",
            "..KAKDDDWWWWDDDKyK..",
            "..KAKKKKKKKKKKKKyK..",
            "..KaAAAAAAAAAAAAyK..",
            "...KKKKKKKKKKKKKyK..",
            "......KaaAAaaK..y...",
            "....KaaaaAAaaaaKy...",
            "...KaaaaaAAaaaaay...",
        ], closed: [10: "KaKYyyyyYYYYyyyyYKaK"]),
    ]

    static func sprite(_ id: String, eyesClosed: Bool) -> [[Character]]? {
        guard let s = sprites[id] else { return nil }
        return s.rows.enumerated().map { i, row in Array(eyesClosed ? s.closed[i] ?? row : row) }
    }

    /// Same size and cells as PixelBuddy.image; nil for a role without a face of its own.
    static func image(_ id: String, color: NSColor, eyesClosed: Bool) -> CGImage? {
        guard let grid = sprite(id, eyesClosed: eyesClosed) else { return nil }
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
                ctx.fill(CGRect(x: col * cell, y: side - (row + 1) * cell, width: cell, height: cell))
            }
        }
        return ctx.makeImage()
    }

    static func palette(for color: NSColor) -> [Character: CGColor] {
        var p = PixelBuddy.palette(for: color)
        func rgb(_ hex: UInt32) -> CGColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1).cgColor
        }
        let fixed: [Character: UInt32] = [
            "k": 0x1F2430, "g": 0x4B5563, "G": 0x9CA3AF, "H": 0xE5E7EB, "S": 0x67E8F9,
            "R": 0xEF4444, "r": 0xB91C1C, "Y": 0xFACC15, "y": 0xB7791F, "B": 0x8B5A2B, "b": 0xC8955A,
            "w": 0xFFFFFF, "l": 0x93C5FD, "O": 0xDDF3FF, "N": 0x4ADE80, "n": 0x15803D, "p": 0xFDE68A, "P": 0xF59E0B,
        ]
        for (k, v) in fixed { p[k] = rgb(v) }
        return p
    }

    /// `--render-sprites <dir>`: every face awake and asleep as PNG, to look at.
    static func renderAll(into dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let colors = ["kodzilla": "#10B981", "bagoed": "#EAB308", "sherlock": "#6366F1", "doproschik": "#0EA5E9",
                      "pridira": "#F43F5E", "director": "#A855F7"]
        for id in sprites.keys.sorted() {
            for closed in [false, true] {
                let hex = colors[id] ?? "#D97757"
                let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
                let color = NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                                    blue: CGFloat(v & 0xFF) / 255, alpha: 1)
                guard let img = image(id, color: color, eyesClosed: closed) else { continue }
                let rep = NSBitmapImageRep(cgImage: img)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent("\(id)\(closed ? "-asleep" : "").png"))
            }
        }
    }
}
