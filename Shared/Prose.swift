#if os(macOS)
import AppKit
import SwiftUI
import cmark_gfm
import cmark_gfm_extensions

/// An Agent's Markdown as one native text view, so a selection can run across paragraphs,
/// which SwiftUI's one-view-per-block rendering cannot do. Parsed with cmark, as the links are.
struct Prose: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.flavour) private var flavour
    @Environment(\.openURL) private var openURL
    let text: String

    func makeNSView(context: Context) -> NSTextView {
        let view = LinkTextView()
        view.isEditable = false
        view.isSelectable = true
        view.usesFindBar = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.replaceLayoutManager(ChipLayout())
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.openURL = openURL
        show(in: view, context.coordinator)
    }

    /// Renders the text again when it or the theme changes, or, for a table, the width its
    /// columns share.
    private func show(in view: NSTextView, _ coordinator: Coordinator) {
        let flavour: Catppuccin.Flavour = colorScheme == .dark ? .mocha : .latte
        let tables = Cmark.hasTable(text)
        let width = tables ? coordinator.width : nil
        let key = "\(colorScheme)\(width ?? 0)\(text)"
        guard coordinator.shown != key else { return }
        let grown = !coordinator.text.isEmpty && text.count > coordinator.text.count && text.hasPrefix(coordinator.text)
        let old = view.string
        coordinator.shown = key
        coordinator.text = text
        coordinator.measured = [:]
        view.textStorage?.setAttributedString(Renderer(flavour: flavour, width: width).render(text))
        if grown { coordinator.fade(in: view, after: old) }
        (view as? LinkTextView)?.tables = tables
        view.linkTextAttributes = [.foregroundColor: NSColor(flavour(.blue)), .cursor: NSCursor.pointingHand]
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        let proposed = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if let proposed, proposed != context.coordinator.width {
            context.coordinator.width = proposed
            show(in: view, context.coordinator)
        }
        // Asked for its ideal size, the text is as wide as its longest line, up to the measure.
        let width = proposed ?? Metric.measure
        // Laid out again on every redraw, at the ideal width and then the real one, the text pulled
        // the scroll view it sits in back up a paragraph at a time.
        if let size = context.coordinator.measured[width] { return size }
        // A table sizes its columns by the text view's frame, not the container's.
        if view.frame.width != width { view.setFrameSize(NSSize(width: width, height: view.frame.height)) }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        // As wide as the longest line, so a short message makes a small bubble. Text that wraps,
        // or holds a table, keeps the whole width: narrower, it would wrap onto more lines than
        // the height measured here.
        var longest: CGFloat = 0, lines = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, line, _, _, _ in
            longest = max(longest, line.maxX)
            lines += 1
        }
        let paragraphs = view.string.utf16.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
        let full = lines > paragraphs || Cmark.hasTable(text)
        let size = CGSize(width: full ? width : min(width, ceil(longest)), height: ceil(used.height))
        context.coordinator.measured[width] = size
        return size
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, NSTextViewDelegate {
        var shown = ""
        var text = ""
        var width: CGFloat?
        /// The size of the text as shown, by the width it was laid out at.
        var measured: [CGFloat: CGSize] = [:]
        var openURL: OpenURLAction?
        private var fading: Timer?
        private static let fade = 0.3
        private static let frame = 1.0 / 60

        /// Brings in what streamed after `old` from clear to its own colours.
        func fade(in view: NSTextView, after old: String) {
            fading?.invalidate()
            guard let layout = view.layoutManager, let storage = view.textStorage else { return }
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
            let kept = zip(old.utf16, view.string.utf16).prefix { $0 == $1 }.count
            let range = NSRange(location: kept, length: storage.length - kept)
            let colours = storage.attributedSubstring(from: range)
            let start = Date()
            let step = { [weak layout] in
                guard let layout, NSMaxRange(range) <= layout.textStorage?.length ?? 0 else { return }
                let done = min(1, Date().timeIntervalSince(start) / Self.fade)
                colours.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: colours.length)) { colour, part, _ in
                    let colour = (colour as? NSColor ?? .textColor).withAlphaComponent(done)
                    layout.addTemporaryAttribute(.foregroundColor, value: colour, forCharacterRange: NSRange(location: kept + part.location, length: part.length))
                }
            }
            step()
            fading = Timer.scheduledTimer(withTimeInterval: Self.frame, repeats: true) { [weak self, weak layout] timer in
                MainActor.assumeIsolated {
                    step()
                    guard Date().timeIntervalSince(start) >= Self.fade else { return }
                    timer.invalidate()
                    layout?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
                    self?.fading = nil
                }
            }
        }

        func textView(_ view: NSTextView, clickedOnLink link: Any, at index: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return false }
            openURL?(url)
            return true
        }
    }
}

/// A Markdown Document to read, in an AppKit scroll view of its own. In a SwiftUI one, every
/// redraw of the window, such as a machine's status changing, moved the text a paragraph.
struct ProseDocument: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    let text: String
    @Binding var scrolled: CGPoint

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = ReadingTextView()
        view.isEditable = false
        view.isSelectable = true
        view.usesFindBar = true
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.autoresizingMask = .width
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.replaceLayoutManager(ChipLayout())
        view.delegate = context.coordinator
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ReadingTextView else { return }
        context.coordinator.openURL = openURL
        view.resized = { [weak view] in if let view { show(in: view, context.coordinator) } }
        show(in: view, context.coordinator)
        context.coordinator.memory.keep(scroll, in: $scrolled)
    }

    /// Renders the text again when it or the theme changes, or, for a table, the width its columns share.
    private func show(in view: ReadingTextView, _ coordinator: Coordinator) {
        let flavour: Catppuccin.Flavour = colorScheme == .dark ? .mocha : .latte
        let tables = Cmark.hasTable(text)
        let width = tables ? view.textContainer?.size.width : nil
        let key = "\(colorScheme)\(width ?? 0)\(text)"
        guard coordinator.shown != key else { return }
        coordinator.shown = key
        view.textStorage?.setAttributedString(Renderer(flavour: flavour, width: width).render(text))
        view.tables = tables
        view.linkTextAttributes = [.foregroundColor: NSColor(flavour(.blue)), .cursor: NSCursor.pointingHand]
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: Prose.Coordinator {
        let memory = MainActor.assumeIsolated { ScrollMemory() }
    }
}

/// Text centred in a column no wider than the reading measure, which a table's columns follow.
private final class ReadingTextView: LinkTextView {
    var resized: () -> Void = {}
    private static let column: CGFloat = 820

    override func setFrameSize(_ size: NSSize) {
        let side = max(Metric.wide, (size.width - Self.column) / 2 + Metric.wide)
        let changed = size.width != frame.width
        textContainerInset = NSSize(width: side, height: Metric.wide)
        super.setFrameSize(size)
        if changed, tables { DispatchQueue.main.async { [weak self] in self?.resized() } }
    }
}

/// A read-only text view whose links answer the pointer: a hand and an underline while over one.
private class LinkTextView: NSTextView {
    private var lit: NSRange?
    var tables = false

    /// A table cell's padding lies outside its lines, so a redraw of part of the view, such as
    /// one tile of its layer, that starts inside the padding would leave that band undrawn.
    override func draw(_ dirtyRect: NSRect) { super.draw(tables ? bounds : dirtyRect) }

    /// The renderer breaks lines with U+2028, which other apps paste as a stray character.
    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard super.writeSelection(to: board, types: types) else { return false }
        if let text = board.string(forType: .string) {
            board.setString(text.replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: ChipLayout.pad, with: ""), forType: .string)
        }
        return true
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        var range = NSRange()
        let index = characterIndexForInsertion(at: point)
        let link = index < textStorage?.length ?? 0 ? textStorage?.attribute(.link, at: index, effectiveRange: &range) : nil
        light(link == nil ? nil : range)
        (link == nil ? NSCursor.iBeam : NSCursor.pointingHand).set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        light(nil)
        NSCursor.arrow.set()
    }

    private func light(_ range: NSRange?) {
        guard range != lit, let layout = layoutManager else { return }
        if let lit { layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: lit) }
        if let range { layout.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: range) }
        lit = range
    }
}

#else
import SwiftUI
import UIKit

/// An Agent's Markdown as one native text view, drawn by the renderer the Mac uses, so a
/// reply looks the same on both and a selection can run across paragraphs.
struct Prose: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.flavour) private var flavour
    @Environment(\.openURL) private var openURL
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let layout = ChipLayout()
        context.coordinator.storage.addLayoutManager(layout)
        let container = NSTextContainer(size: .zero)
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let view = CopyTextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.openURL = openURL
        let flavour: Catppuccin.Flavour = colorScheme == .dark ? .mocha : .latte
        let key = "\(colorScheme)\(text)"
        let coordinator = context.coordinator
        guard coordinator.shown != key else { return }
        let grown = !coordinator.text.isEmpty && text.count > coordinator.text.count && text.hasPrefix(coordinator.text)
        let old = view.textStorage.string
        coordinator.shown = key
        coordinator.text = text
        coordinator.fading?.invalidate()
        view.attributedText = Renderer(flavour: flavour).render(text)
        if grown { coordinator.fade(in: view.textStorage, after: old) }
        view.linkTextAttributes = [.foregroundColor: UIColor(flavour(.blue))]
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? Metric.measure
        let height = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: Self.width(of: view.attributedText, in: width), height: ceil(height))
    }

    /// As wide as the text when it fits on its lines unwrapped, so a short message or cell
    /// takes no more room than it needs; text that wraps keeps the whole width, or it would wrap
    /// again onto more lines than were measured.
    static func width(of text: NSAttributedString, in width: CGFloat) -> CGFloat {
        let natural = text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width
        return natural > width ? width : ceil(natural)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate {
        /// The text view's storage, which its layout does not keep.
        let storage = NSTextStorage()
        var shown = ""
        var text = ""
        var openURL: OpenURLAction?
        var fading: Timer?
        private static let fade = 0.3
        private static let frame = 1.0 / 60

        /// Brings in what streamed after `old` from clear to its own colours. UIKit's layout has
        /// no temporary attributes, as the Mac's does, so the colours are set on the text itself.
        func fade(in storage: NSTextStorage, after old: String) {
            let kept = zip(old.utf16, storage.string.utf16).prefix { $0 == $1 }.count
            let range = NSRange(location: kept, length: storage.length - kept)
            let colours = storage.attributedSubstring(from: range)
            let start = Date()
            let step = { [weak storage] in
                guard let storage, NSMaxRange(range) <= storage.length else { return }
                let done = min(1, Date().timeIntervalSince(start) / Self.fade)
                storage.beginEditing()
                colours.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: colours.length)) { colour, part, _ in
                    let colour = colour as? UIColor ?? .label
                    storage.addAttribute(.foregroundColor, value: colour.withAlphaComponent(colour.cgColor.alpha * done), range: NSRange(location: kept + part.location, length: part.length))
                }
                storage.endEditing()
            }
            step()
            fading = Timer.scheduledTimer(withTimeInterval: Self.frame, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    step()
                    guard Date().timeIntervalSince(start) >= Self.fade else { return }
                    timer.invalidate()
                    self?.fading = nil
                }
            }
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content, let openURL else { return defaultAction }
            return UIAction { _ in openURL(url) }
        }
    }
}

/// A text view whose copy leaves out the padding around inline code.
private final class CopyTextView: UITextView {
    override func copy(_ sender: Any?) {
        super.copy(sender)
        if let text = UIPasteboard.general.string { UIPasteboard.general.string = text.replacingOccurrences(of: ChipLayout.pad, with: "") }
    }
}

/// A table on the phone, which cannot draw one inside text: a grid that scrolls sideways,
/// each cell drawn by the same renderer. A column wraps at a share of the row's width, so
/// at least two show at once, but never inside a word.
struct ProseTable: View {
    @Environment(\.flavour) private var flavour
    @Environment(\.rowWidth) private var rowWidth
    let text: String
    private static let column: CGFloat = 0.6

    var body: some View {
        let rows = Renderer(flavour: flavour).cells(text)
        let widest = min((rowWidth ?? Metric.measure) * Self.column, Metric.measure)
        let caps = (0..<(rows.map(\.count).max() ?? 0)).map { column in
            max(widest, rows.compactMap { $0[safe: column]?.word }.max() ?? 0)
        }
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(rows.indices, id: \.self) { row in
                    GridRow {
                        ForEach(rows[row].indices, id: \.self) { column in
                            Cell(text: rows[row][column].text, cap: caps[column])
                                .frame(maxWidth: caps[column], alignment: .leading)
                                .padding(.vertical, Renderer.Cell.down)
                                .padding(.leading, column == 0 ? 0 : Renderer.Cell.across / 2)
                                .padding(.trailing, column == rows[row].count - 1 ? 0 : Renderer.Cell.across / 2)
                        }
                    }
                    if row < rows.count - 1 {
                        Rectangle()
                            .fill(flavour(row == 0 ? Renderer.Cell.headerRule : Renderer.Cell.rule))
                            .frame(height: row == 0 ? 1 : Renderer.Cell.hairline)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, Metric.pad)
    }

    /// One cell's text, already styled.
    private struct Cell: UIViewRepresentable {
        let text: NSAttributedString
        let cap: CGFloat

        func makeUIView(context: Context) -> UILabel {
            let label = UILabel()
            label.numberOfLines = 0
            return label
        }

        func updateUIView(_ label: UILabel, context: Context) {
            if label.attributedText != text { label.attributedText = text }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView label: UILabel, context: Context) -> CGSize? {
            let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? min($0, cap) : nil } ?? cap
            let fitted = Prose.width(of: text, in: width)
            let size = text.boundingRect(with: CGSize(width: fitted, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            return CGSize(width: fitted, height: ceil(size.height))
        }
    }
}
#endif

