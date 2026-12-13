import AppKit
import CoreImage
import QuartzCore
import StatusCore
import SwiftUI

/// The animated avatar, drawn with Core Animation layers. Every motion is a
/// repeating CAAnimation that the render server plays, so the app itself does
/// no per-frame work (a SwiftUI TimelineView cost ~15% CPU for the same look).
///
/// Working: a conic ring spins and the face bobs. Waiting: an orange ring and
/// glow pulse. Idle: grey and washed out, breathing slowly, with rising z's.
/// With "Reduce motion" on, the states keep their colours but stop moving.
struct AvatarFace: NSViewRepresentable {
    let project: ProjectStatus
    /// A role's own pixel face (RoleSprites); nil: the picture or the robot.
    var sprite: String? = nil

    func makeNSView(context: Context) -> AvatarLayerView { AvatarLayerView() }

    func updateNSView(_ view: AvatarLayerView, context: Context) {
        view.apply(Look(project: project, sprite: sprite))
    }
}

/// Everything the layers depend on; a change rebuilds the animations.
struct Look: Equatable {
    var state: SessionState
    var justFinished: Bool
    /// Nothing runs there: grey, still, no z's.
    var offline: Bool
    var accent: NSColor
    var avatarPath: String?
    var sprite: String?

    init(project: ProjectStatus, sprite: String? = nil) {
        self.sprite = sprite
        state = project.state
        justFinished = project.justFinished
        offline = project.display == .offline
        accent = NSColor(Color(hex: project.color) ?? .accentColor)
        avatarPath = project.avatarPath
    }
}

final class AvatarLayerView: NSView {
    private let size: CGFloat = 60
    private let ringWidth: CGFloat = 3.5
    private let glow = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let spinner = CAGradientLayer()
    private let spinnerMask = CAShapeLayer()
    private let face = CALayer()
    private let photo = CALayer()
    private let wash = CALayer()
    private let zs = (0..<3).map { _ in CATextLayer() }
    private var look: Look?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: size, height: size) }
    override var isFlipped: Bool { false }

    /// Animations are dropped when the window leaves the screen; put them back.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let look { animate(look) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for l in zs { l.contentsScale = scale }
    }

    private func build() {
        guard let root = layer else { return }
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let center = CGPoint(x: size / 2, y: size / 2)
        let ringPath = CGPath(ellipseIn: bounds.insetBy(dx: ringWidth / 2, dy: ringWidth / 2), transform: nil)

        glow.frame = bounds
        glow.path = CGPath(ellipseIn: bounds.insetBy(dx: 3, dy: 3), transform: nil)
        glow.fillColor = NSColor.systemOrange.withAlphaComponent(0.35).cgColor
        glow.shadowColor = NSColor.systemOrange.cgColor
        glow.shadowRadius = 9
        glow.shadowOffset = .zero
        glow.shadowOpacity = 0.6

        ring.frame = bounds
        ring.path = ringPath
        ring.fillColor = nil
        ring.lineWidth = ringWidth

        spinner.type = .conic
        spinner.frame = bounds
        spinner.startPoint = CGPoint(x: 0.5, y: 0.5)
        spinner.endPoint = CGPoint(x: 0.5, y: 0)
        spinnerMask.frame = bounds
        spinnerMask.path = ringPath
        spinnerMask.fillColor = nil
        spinnerMask.strokeColor = NSColor.black.cgColor
        spinnerMask.lineWidth = ringWidth
        spinner.mask = spinnerMask

        let faceRect = bounds.insetBy(dx: 5, dy: 5)
        face.bounds = CGRect(origin: .zero, size: faceRect.size)
        face.position = center
        photo.frame = face.bounds
        photo.cornerRadius = faceRect.width / 2
        photo.masksToBounds = true
        photo.contentsGravity = .resizeAspectFill
        wash.frame = face.bounds
        wash.cornerRadius = faceRect.width / 2
        wash.backgroundColor = NSColor.white.withAlphaComponent(0.38).cgColor
        face.addSublayer(photo)
        face.addSublayer(wash)

        for z in zs {
            z.string = "z"
            z.font = NSFont.systemFont(ofSize: 13, weight: .heavy)
            z.fontSize = 13
            z.foregroundColor = NSColor.secondaryLabelColor.cgColor
            z.alignmentMode = .center
            z.bounds = CGRect(x: 0, y: 0, width: 14, height: 16)
            z.contentsScale = 2
            z.opacity = 0
        }

        [glow, ring, spinner, face].forEach(root.addSublayer)
        zs.forEach(root.addSublayer)
    }

    func apply(_ next: Look) {
        guard next != look else { return }
        look = next

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.3)
        let asleep = next.state == .idle && !next.justFinished
        photo.contents = AvatarImages.image(path: next.avatarPath, sprite: next.sprite, color: next.accent, gray: asleep)
        wash.opacity = asleep ? 1 : 0

        let accent = next.accent
        spinner.colors = [accent, accent.withAlphaComponent(0.05), accent.withAlphaComponent(0.6), accent].map(\.cgColor)
        spinner.isHidden = next.state != .working
        glow.isHidden = next.state != .waiting
        switch next.state {
        case .working:
            ring.isHidden = true
        case .waiting:
            ring.isHidden = false
            ring.strokeColor = NSColor.systemOrange.cgColor
            ring.lineWidth = ringWidth
        case .idle:
            ring.isHidden = false
            ring.strokeColor = next.justFinished
                ? NSColor.systemGreen.withAlphaComponent(0.85).cgColor
                : NSColor.labelColor.withAlphaComponent(next.offline ? 0.1 : 0.18).cgColor
            ring.lineWidth = next.justFinished ? 2.5 : 1.2
        }
        face.opacity = next.offline ? 0.55 : 1
        CATransaction.commit()
        animate(next)
    }

    // MARK: - Animations

    private func animate(_ look: Look) {
        [glow, ring, spinner, face].forEach { $0.removeAllAnimations() }
        zs.forEach { $0.removeAllAnimations(); $0.opacity = 0 }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        switch look.state {
        case .working:
            spinner.add(loop("transform.rotation.z", from: 0, to: -2 * Double.pi, duration: 1.5, reverse: false), forKey: "spin")
            face.add(loop("transform.translation.y", from: -1.6, to: 1.6, duration: 0.55), forKey: "bob")
        case .waiting:
            glow.add(loop("shadowOpacity", from: 0.35, to: 1.0, duration: 0.55), forKey: "pulse")
            glow.add(loop("transform.scale", from: 1.0, to: 1.07, duration: 0.55), forKey: "grow")
            ring.add(loop("strokeColor", from: NSColor.systemOrange.withAlphaComponent(0.6).cgColor,
                          to: NSColor.systemOrange.cgColor, duration: 0.55), forKey: "flash")
            face.add(loop("transform.scale", from: 1.0, to: 1.03, duration: 0.55), forKey: "pulse")
        case .idle:
            // Switched off: no breathing, no z's. It is not asleep, it is not there.
            guard !look.offline else { return }
            face.add(loop("transform.scale", from: 0.95, to: 0.97, duration: 2.25), forKey: "breathe")
            if !look.justFinished { animateZs() }
        }
    }

    private func animateZs() {
        let duration = 3.2
        for (i, z) in zs.enumerated() {
            let rise = CAKeyframeAnimation(keyPath: "position")
            rise.values = [CGPoint(x: 52, y: 50), CGPoint(x: 60, y: 68)].map { NSValue(point: $0) }
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0.9, 0]
            fade.keyTimes = [0, 0.5, 1]
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.55
            scale.toValue = 1.1
            let group = CAAnimationGroup()
            group.animations = [rise, fade, scale]
            group.duration = duration
            group.repeatCount = .infinity
            group.timeOffset = Double(i) * duration / 3
            group.isRemovedOnCompletion = false
            z.add(group, forKey: "float")
        }
    }

    private func loop(_ keyPath: String, from: Any, to: Any, duration: Double, reverse: Bool = true) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: keyPath)
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.autoreverses = reverse
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: reverse ? .easeInEaseOut : .linear)
        a.isRemovedOnCompletion = false
        return a
    }
}

/// Avatar pictures as CGImages, in colour and in grey, made once per file.
@MainActor
enum AvatarImages {
    private static var cache: [String: CGImage] = [:]
    private static let context = CIContext()

    static func image(path: String?, sprite: String? = nil, color: NSColor, gray: Bool) -> CGImage? {
        let stamp = path.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date }
        let key = "\(path ?? "-")|\(sprite ?? "-")|\(stamp?.timeIntervalSince1970 ?? 0)|\(color.description)|\(gray)"
        if let hit = cache[key] { return hit }
        guard let base = source(path: path, sprite: sprite, color: color, asleep: gray) else { return nil }
        var result = base
        if gray {
            let input = CIImage(cgImage: base).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
            result = context.createCGImage(input, from: input.extent) ?? base
        }
        cache[key] = result
        return result
    }

    private static func source(path: String?, sprite: String?, color: NSColor, asleep: Bool) -> CGImage? {
        if let path, let img = NSImage(contentsOfFile: path),
           let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg
        }
        // A role's own face; a role without one gets the robot in its colour.
        if let sprite, let img = RoleSprites.image(sprite, color: color, eyesClosed: asleep) { return img }
        // No picture of its own: the pixel robot in the project colour.
        return PixelBuddy.image(color: color, eyesClosed: asleep)
    }
}
