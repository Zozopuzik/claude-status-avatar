import CoreGraphics

/// Keeps the floating window on screen. AppKit coordinates: y grows upwards,
/// and the window is placed by its top-left corner.
public enum PanelFit {
    /// The top-left corner for a window of `size` that wants to sit at
    /// `anchor`: moved left and up only as much as it takes to stay inside
    /// `visible`. A window bigger than the screen keeps its top-left corner
    /// on screen.
    public static func topLeft(anchor: CGPoint, size: CGSize, visible: CGRect) -> CGPoint {
        var x = anchor.x
        var top = anchor.y
        if x + size.width > visible.maxX { x = visible.maxX - size.width }
        if x < visible.minX { x = visible.minX }
        if top - size.height < visible.minY { top = visible.minY + size.height }
        if top > visible.maxY { top = visible.maxY }
        return CGPoint(x: x, y: top)
    }
}
