import OSLog
import SwiftUI

/// Where a Document was scrolled to. SwiftUI builds its Tab afresh on every switch back, so the
/// offset lives with the Document and is put back once the view has text to scroll.
extension View {
    func keepsScroll(_ offset: Binding<CGPoint>) -> some View { modifier(KeptScroll(offset: offset)) }
}

private struct KeptScroll: ViewModifier {
    @Binding var offset: CGPoint
    @State private var position = ScrollPosition()
    /// True until the content is tall enough to scroll back to the saved offset, which stays as it was meanwhile.
    @State private var restoring = true
    @State private var phase = ScrollPhase.idle
    private static let log = Logger(subsystem: "me.pecheny.sesh", category: "scroll")
    /// A step back larger than this, while the reader scrolls on, is logged as a jump.
    private static let jump: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollPhaseChange { _, now in phase = now }
            .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { was, now in
                // Diagnostic for a Document that slips back while it is read: what moved, and how.
                if !restoring, was.contentSize.height != now.contentSize.height || was.containerSize != now.containerSize {
                    Self.log.notice("resized content \(was.contentSize.height) -> \(now.contentSize.height), container \(was.containerSize.width)x\(was.containerSize.height) -> \(now.containerSize.width)x\(now.containerSize.height), offset \(now.contentOffset.y), phase \(String(describing: phase))")
                } else if !restoring, was.contentOffset.y - now.contentOffset.y > Self.jump {
                    Self.log.notice("jumped back \(was.contentOffset.y) -> \(now.contentOffset.y), phase \(String(describing: phase))")
                }
                guard restoring else { return offset = now.contentOffset }
                guard now.contentSize.height - now.containerSize.height >= offset.y else { return }
                restoring = false
                position.scrollTo(point: offset)
            }
            .onAppear {
                let saved = offset
                DispatchQueue.main.async { position.scrollTo(point: saved) }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { restoring = false }
            }
    }

    private static let patience = 2.0
}

/// The same for a scroll view of AppKit or UIKit.
@MainActor
final class ScrollMemory {
    private var started = false
    private var watch: NSObjectProtocol?
    #if os(iOS)
    private var observation: NSKeyValueObservation?
    #endif

    #if os(macOS)
    func keep(_ scroll: NSScrollView, in offset: Binding<CGPoint>) {
        guard !started else { return }
        started = true
        let saved = offset.wrappedValue
        DispatchQueue.main.async { [weak scroll] in
            guard let scroll else { return }
            if let text = scroll.documentView as? NSTextView, let container = text.textContainer {
                text.layoutManager?.ensureLayout(for: container)
            }
            scroll.contentView.scroll(to: saved)
            scroll.reflectScrolledClipView(scroll.contentView)
            scroll.contentView.postsBoundsChangedNotifications = true
            self.watch = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
            ) { [weak scroll] _ in
                MainActor.assumeIsolated { if let scroll { offset.wrappedValue = scroll.contentView.bounds.origin } }
            }
        }
    }
    #else
    func keep(_ scroll: UIScrollView, in offset: Binding<CGPoint>) {
        guard !started else { return }
        started = true
        let saved = offset.wrappedValue
        DispatchQueue.main.async { [weak scroll] in
            guard let scroll else { return }
            scroll.layoutIfNeeded()
            scroll.contentOffset = saved
            self.observation = scroll.observe(\.contentOffset) { scroll, _ in
                MainActor.assumeIsolated { offset.wrappedValue = scroll.contentOffset }
            }
        }
    }
    #endif

    deinit {
        if let watch { NotificationCenter.default.removeObserver(watch) }
    }
}
