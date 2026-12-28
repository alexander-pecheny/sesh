import SwiftUI

#if os(iOS)

/// Text for a shell or an Agent, so no autocorrect and no typographic quotes or dashes. Unlike
/// TextEditor, it keeps the caret in sight when a taller keyboard shrinks it or an Upload path lands.
final class PlainField: UITextView, ObservableObject {
    private var height = 0.0
    /// Whether it is as tall as its text while there is room, and scrolls only once there is none.
    var grows = false

    func fittingHeight(width: CGFloat) -> CGFloat {
        sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scrolls = !grows || fittingHeight(width: bounds.width) > bounds.height + 1
        let starts = scrolls && !isScrollEnabled
        if isScrollEnabled != scrolls { isScrollEnabled = scrolls }
        if starts || bounds.height < height, isFirstResponder { scrollRangeToVisible(selectedRange) }
        height = bounds.height
    }

    /// At the caret, over any selection, and never glued to the word in front of it.
    func insertPaths(_ paths: String) {
        let before = (text as NSString).substring(to: selectedRange.location)
        let gap = before.last.map { $0.isWhitespace } ?? true
        insertText((gap ? "" : " ") + paths)
    }

    func focus() { becomeFirstResponder() }

    /// Command-Return sends from a hardware keyboard; Return alone starts a line, as on screen.
    var submit: (() -> Void)?
    /// The last message sent, which Up in an empty box brings back, as in the Agent's terminal.
    var recall: (() -> String?)?

    override var keyCommands: [UIKeyCommand]? {
        guard submit != nil else { return super.keyCommands }
        let send = UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(send))
        send.discoverabilityTitle = "Send"
        guard text.isEmpty, recall != nil else { return (super.keyCommands ?? []) + [send] }
        let up = UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(recallLast))
        up.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [send, up]
    }

    @objc private func send() { submit?() }

    @objc private func recallLast() {
        if let last = recall?() { insertText(last) }
    }
}

struct PlainText: UIViewRepresentable {
    let field: PlainField
    @Binding var text: String
    var font = UIFont.preferredFont(forTextStyle: .body)
    /// Grows with its text up to this many lines; without it, fills what it is given.
    var lines: Int?
    /// Lets it grow past `lines` up to this height.
    var tallest: CGFloat = 0

    func makeUIView(context: Context) -> PlainField {
        field.font = font
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.backgroundColor = .clear
        field.delegate = context.coordinator
        if lines != nil {
            field.grows = true
            field.textContainerInset = .zero
            field.textContainer.lineFragmentPadding = 0
        }
        return field
    }

    func updateUIView(_ field: PlainField, context: Context) {
        if field.text != text { field.text = text }
        field.submit = submit
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: PlainField, context: Context) -> CGSize? {
        guard let lines, let width = proposal.width else { return nil }
        let room = max(proposal.height ?? .infinity, font.lineHeight)
        let most = min(max(font.lineHeight * CGFloat(lines), tallest), room)
        return CGSize(width: width, height: min(field.fittingHeight(width: width), most))
    }

    var submit: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ field: UITextView) { text.wrappedValue = field.text }
    }
}
#else
/// The Mac's text for a shell or an Agent: no autocorrect, no typographic quotes or dashes.
final class PlainField: NSTextView, ObservableObject {
    private static let returnKey: UInt16 = 36
    private static let upKey: UInt16 = 126
    var submit: (() -> Void)?
    /// The last message sent, which Up in an empty box brings back, as in the Agent's terminal.
    var recall: (() -> String?)?
    /// Escape in an empty box, as in the Agent's terminal.
    var escape: (() -> Void)?
    /// Takes a pasted image and returns where it now lives, for its path to go in the text.
    var pasteImage: ((Data, String, @escaping (Double) -> Void) async -> String?)?
    let pasted = PastedUploads()

    /// Plain text has nothing to paste when the clipboard holds only an image, so AppKit
    /// would disable Paste before `paste` could upload it.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), pasteImage != nil, PastedImage.available(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        guard let pasteImage, let (data, ext) = PastedImage.read(.general) else { return super.paste(sender) }
        Task { @MainActor in
            if let path = await pasted.send(data, ext, by: pasteImage) { insertPaths(quote(path)) }
        }
    }

    convenience init() {
        self.init(frame: .zero)
        isRichText = false
        allowsUndo = true
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        smartInsertDeleteEnabled = false
        drawsBackground = false
        isVerticallyResizable = true
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
    }

    /// Return sends when there is somewhere to send; shift or option with it starts a new line.
    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.shift, .option, .command, .control]).isEmpty
        // Return while an input method is composing a word confirms the word.
        if event.keyCode == Self.returnKey, plain, !hasMarkedText(), let submit { return submit() }
        if event.keyCode == Self.upKey, plain, string.isEmpty, let last = recall?() {
            return insertText(last, replacementRange: selectedRange())
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard string.isEmpty, let escape else { return super.cancelOperation(sender) }
        escape()
    }

    func insertPaths(_ paths: String) {
        let before = (string as NSString).substring(to: selectedRange().location)
        let gap = before.last.map { $0.isWhitespace } ?? true
        insertText((gap ? "" : " ") + paths, replacementRange: selectedRange())
    }

    func focus() { window?.makeFirstResponder(self) }

    /// Typing anywhere in the window goes here, as in a chat app, unless something else that
    /// takes text has the keyboard.
    var catchesTyping = false
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let self, self.catches(event) { self.focus() }
            return event
        }
    }

    private func catches(_ event: NSEvent) -> Bool {
        guard catchesTyping, let window, event.window === window, !isHiddenOrHasHiddenAncestor,
              event.modifierFlags.intersection([.command, .control]).isEmpty,
              let scalar = event.characters?.unicodeScalars.first,
              scalar.value >= 0x20, scalar.value != 0x7F, !(0xF700...0xF8FF).contains(scalar.value) else { return false }
        switch window.firstResponder {
        case self: return false
        case let text as NSTextView: return !text.isEditable
        case is NSTextInputClient: return false
        default: return true
        }
    }

    var lineHeight: CGFloat { layoutManager?.defaultLineHeight(for: font ?? .systemFont(ofSize: 13)) ?? 17 }

    private var measured: (text: String, heights: [CGFloat: CGFloat]) = ("", [:])

    /// Measured from the text, not the layout, so asking never resizes anything mid-layout.
    /// SwiftUI asks at several widths per keystroke, and shaping a long message each time made typing lag.
    func fittingHeight(width: CGFloat) -> CGFloat {
        let string = string
        if measured.text != string { measured = (string, [:]) }
        if let height = measured.heights[width] { return height }
        let text = string.hasSuffix("\n") || string.isEmpty ? string + " " : string
        let box = (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize)])
        let height = max(lineHeight, ceil(box.height))
        measured.heights[width] = height
        return height
    }
}

struct PlainText: NSViewRepresentable {
    let field: PlainField
    @Binding var text: String
    var font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    /// Grows with its text up to this many lines; without it, fills what it is given.
    var lines: Int?
    /// Lets it grow past `lines` up to this height.
    var tallest: CGFloat = 0
    var submit: (() -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        field.font = font
        field.delegate = context.coordinator
        field.textContainerInset = lines == nil ? NSSize(width: 4, height: 6) : .zero
        if lines != nil { field.textContainer?.lineFragmentPadding = 0 }
        let scroll = NSScrollView()
        scroll.documentView = field
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if field.string != text { field.string = text }
        field.submit = submit
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let lines, let width = proposal.width else { return nil }
        return CGSize(width: width, height: min(field.fittingHeight(width: width), max(field.lineHeight * CGFloat(lines), tallest)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextView else { return }
            text.wrappedValue = field.string
        }
    }
}
#endif

#if os(macOS)
/// An image on the pasteboard, as PNG, or a copied image file as it is.
enum PastedImage {
    static func available(_ board: NSPasteboard) -> Bool {
        board.availableType(from: [.png, .tiff, .fileURL]) != nil
    }

    static func read(_ board: NSPasteboard) -> (Data, String)? {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first, ["png", "jpg", "jpeg", "gif", "heic", "webp"].contains(url.pathExtension.lowercased()),
           let data = try? Data(contentsOf: url) {
            return (data, url.pathExtension.lowercased())
        }
        guard board.string(forType: .string) == nil else { return nil }
        if let png = board.data(forType: .png) { return (png, "png") }
        if let tiff = board.data(forType: .tiff), let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        return nil
    }
}

/// The images pasted into one view that are still on their way.
@MainActor
final class PastedUploads: ObservableObject {
    private struct Item {
        let id: UUID
        let preview: NSImage?
        var fraction: Double?
        let task: Task<String?, Never>
    }

    @Published private var items: [Item] = []

    var busy: Bool { !items.isEmpty }
    var previews: [NSImage] { items.compactMap(\.preview) }
    /// The share sent so far, once every upload has reported one.
    var fraction: Double? {
        let known = items.compactMap(\.fraction)
        return known.count == items.count && !known.isEmpty ? known.reduce(0, +) / Double(known.count) : nil
    }

    func cancel() { items.forEach { $0.task.cancel() } }

    /// Where `upload` put the image, or nil if it failed or was cancelled.
    func send(_ data: Data, _ ext: String, by upload: @escaping (Data, String, @escaping (Double) -> Void) async -> String?) async -> String? {
        let id = UUID()
        let task = Task {
            await upload(data, ext) { [weak self] fraction in
                guard let self, let index = items.firstIndex(where: { $0.id == id }) else { return }
                items[index].fraction = fraction
            }
        }
        items.append(Item(id: id, preview: NSImage(data: data), task: task))
        defer { items.removeAll { $0.id == id } }
        return await task.value
    }
}

/// The ring of a view's pasted images, while any are on their way.
struct PastedRing: View {
    @ObservedObject var uploads: PastedUploads

    var body: some View {
        if uploads.busy { UploadStatus(fraction: uploads.fraction, previews: uploads.previews, cancel: uploads.cancel) }
    }
}
#endif
