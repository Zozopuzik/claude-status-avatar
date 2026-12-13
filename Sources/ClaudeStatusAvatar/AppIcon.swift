import AppKit

/// The Dock icon: the pixel robot from the tiles, in Claude's orange, on a
/// dark rounded square in the macOS icon grid. `--make-icon <dir>` writes it
/// as an .iconset for `iconutil` (scripts/build-app.sh does that).
enum AppIcon {
    static let robotColor = NSColor(srgbRed: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0, alpha: 1)

    static func image(side: Int) -> CGImage? {
        let s = CGFloat(side)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let u = s / 1024 // the grid is drawn for 1024 px
        // Rounded square, 824 of 1024 with the standard margin, and its shadow.
        let rect = CGRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u)
        let shape = CGPath(roundedRect: rect, cornerWidth: 185 * u, cornerHeight: 185 * u, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * u), blur: 28 * u,
                      color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.addPath(shape)
        ctx.setFillColor(NSColor(srgbRed: 0.11, green: 0.09, blue: 0.22, alpha: 1).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        let top = NSColor(srgbRed: 0.24, green: 0.19, blue: 0.43, alpha: 1).cgColor
        let bottom = NSColor(srgbRed: 0.09, green: 0.08, blue: 0.20, alpha: 1).cgColor
        if let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
        }
        // A warm glow behind the robot.
        let glow = robotColor.withAlphaComponent(0.42).cgColor
        let clear = robotColor.withAlphaComponent(0).cgColor
        if let g = CGGradient(colorsSpace: space, colors: [glow, clear] as CFArray, locations: [0, 1]) {
            let c = CGPoint(x: 512 * u, y: 470 * u)
            ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: 380 * u, options: [])
        }
        ctx.restoreGState()

        // The robot, 20 x 20 cells of 30 px, background cells left out.
        let grid = PixelBuddy.sprite(eyesClosed: false)
        let colors = PixelBuddy.palette(for: robotColor)
        let cell = 30 * u
        let origin = CGPoint(x: 512 * u - 10 * cell, y: 490 * u - 10 * cell)
        ctx.setShouldAntialias(false)
        for (row, line) in grid.enumerated() {
            for (col, ch) in line.enumerated() where ch != "." {
                guard let c = colors[ch] else { continue }
                ctx.setFillColor(c)
                ctx.fill(CGRect(x: origin.x + CGFloat(col) * cell,
                                y: origin.y + CGFloat(grid.count - 1 - row) * cell,
                                width: cell + 0.5, height: cell + 0.5))
            }
        }
        return ctx.makeImage()
    }

    /// Writes `AppIcon.iconset` with every size macOS wants.
    static func writeIconset(to dir: URL) throws {
        let set = dir.appendingPathComponent("AppIcon.iconset")
        try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                guard let img = image(side: px) else { continue }
                let rep = NSBitmapImageRep(cgImage: img)
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                try rep.representation(using: .png, properties: [:])?.write(to: set.appendingPathComponent(name))
            }
        }
    }
}
