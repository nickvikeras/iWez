#if canImport(UIKit)
import UIKit

/// A view hosting a ``MetalAtlasRenderer``'s container layer. The view's own coordinates are the
/// content's (origin at the grid's top-left); the renderer positions its layer in them.
///
/// It keeps the renderer's display scale in step with the screen and sizes itself to the
/// renderer's content (`intrinsicContentSize`). Gestures, paging, scrolling and the visible part
/// belong to the embedding UI, which calls the renderer directly
/// (``MetalAtlasRenderer/setGestureScale(_:)``, ``MetalAtlasRenderer/endGesture()``,
/// ``MetalAtlasRenderer/setScrollOffset(rows:)``, ``MetalAtlasRenderer/setVisibleRect(_:)``).
@MainActor
public final class TerminalSurfaceView: UIView {
    /// The renderer whose layer this view hosts.
    public let renderer: MetalAtlasRenderer

    /// Creates a view hosting `renderer`.
    public init(renderer: MetalAtlasRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        clipsToBounds = true
        isOpaque = true
        layer.addSublayer(renderer.layer)
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: TerminalSurfaceView, _: UITraitCollection) in
            view.syncDisplayScale()
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    public override var intrinsicContentSize: CGSize { renderer.contentSize }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        syncDisplayScale()
    }

    /// Shows a new store state; see ``MetalAtlasRenderer/update(store:changes:)``.
    public func update(store: PaneRowStore, changes: PaneRowStore.Changes) {
        let before = renderer.contentSize
        renderer.update(store: store, changes: changes)
        if renderer.contentSize != before { invalidateIntrinsicContentSize() }
    }

    /// Sets the font size in points; see ``MetalAtlasRenderer/setFont(size:displayScale:)``.
    public func setFontSize(_ size: CGFloat) {
        renderer.setFont(size: size, displayScale: renderer.displayScale)
        invalidateIntrinsicContentSize()
    }

    private func syncDisplayScale() {
        let scale = traitCollection.displayScale
        guard scale > 0, scale != renderer.displayScale else { return }
        renderer.setFont(size: renderer.fontSize, displayScale: scale)
        invalidateIntrinsicContentSize()
    }
}
#endif
