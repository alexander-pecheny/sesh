import SwiftUI

/// An image that fits its room, then zooms by pinch, ⌘+, ⌘− and ⌘0, and scrolls once larger than it.
struct ZoomingImage: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> Scroll {
        let scroll = Scroll()
        scroll.contentView = Centring()
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.1
        scroll.maxMagnification = 16
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let view = NSImageView()
        view.imageScaling = .scaleAxesIndependently
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: Scroll, context: Context) {
        guard let view = scroll.documentView as? NSImageView, view.image !== image else { return }
        view.image = image
        view.frame = CGRect(origin: .zero, size: image.size)
        scroll.refit()
    }

    final class Scroll: NSScrollView {
        /// The magnification that shows the whole image, never above its own size.
        private var fit: CGFloat?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            super.mouseDown(with: event)
        }

        func refit() {
            fit = nil
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let size = documentView?.frame.size, size.width > 0, size.height > 0,
                  contentSize.width > 0, contentSize.height > 0 else { return }
            let next = min(1, contentSize.width / size.width, contentSize.height / size.height)
            // A resize keeps the image fitted unless the user has zoomed it.
            if fit == nil || magnification == fit { magnification = next }
            fit = next
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.shift) == .command
            else { return super.performKeyEquivalent(with: event) }
            switch event.charactersIgnoringModifiers {
            case "=", "+": zoom(by: 1.5)
            case "-": zoom(by: 1 / 1.5)
            case "0": animator().magnification = fit ?? 1
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }

        private func zoom(by factor: CGFloat) {
            let visible = documentVisibleRect
            animator().setMagnification(magnification * factor, centeredAt: CGPoint(x: visible.midX, y: visible.midY))
        }
    }

    /// Keeps an image smaller than the view in its middle rather than in the corner.
    final class Centring: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var rect = super.constrainBoundsRect(proposed)
            guard let size = documentView?.frame.size else { return rect }
            if rect.width > size.width { rect.origin.x = (size.width - rect.width) / 2 }
            if rect.height > size.height { rect.origin.y = (size.height - rect.height) / 2 }
            return rect
        }
    }
}

/// Calls `action` on a click in the window that the sheet holding this view is attached to,
/// which a sheet otherwise swallows, and swallows that click.
struct OutsideClick: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(action: action) }
    func updateNSView(_ view: Watcher, context: Context) { view.action = action }

    final class Watcher: NSView {
        var action: () -> Void
        private var monitor: Any?

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let parent = self.window?.sheetParent, event.window === parent else { return event }
                self.action()
                return nil
            }
        }
    }
}
