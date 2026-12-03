import SwiftUI
import WebKit

/// A Document of the Task: Markdown kept in the Vault, or a file on a machine that the Vault
/// remembers the last text of. Edits to a file go to the file itself (ADR 0008); code is always
/// open for editing, while Markdown and HTML switch between reading and editing.
struct DocumentTab: View {
    @Environment(\.flavour) private var flavour
    @EnvironmentObject private var library: Library
    @ObservedObject var document: DocumentText
    /// Keeps a Preview as a Document of its Task; nil for a Document already kept.
    var keep: (() -> Void)?
    @State private var editing = false
    @StateObject private var field = PlainField()
    /// The language the user picked from the menu, "" for plain text; nil leaves it to the file.
    @State private var chosen: String?
    @State private var goTo: Int?
    @State private var asking = false
    @State private var line = ""

    private var path: String? { document.path }
    private var grammar: String? {
        if let chosen { return chosen.isEmpty ? nil : chosen }
        return Syntax.language(of: path ?? "", firstLine: String(document.text.prefix { $0 != "\n" }))
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let unreachable = document.unreachable {
                Label(unreachable, systemImage: "wifi.slash")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Metric.gap)
            }
            if document.binary {
                BinaryView(document: document)
            } else if document.code, document.editable || document.cut {
                CodeEditor(text: $document.text, scrolled: $document.scrolled, path: path ?? "",
                           grammar: grammar, editable: document.editable, goTo: $goTo)
            } else if editing {
                PlainText(field: field, text: $document.text, font: .monospacedSystemFont(ofSize: Metric.label, weight: .regular))
                    .padding(Metric.pad)
                    .onAppear { DispatchQueue.main.async { field.focus() } }
            } else {
                if let image = document.image {
                    Image(platform: image).resizable().scaledToFit()
                        .frame(maxWidth: image.size.width, maxHeight: image.size.height)
                        .padding(Metric.wide)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if document.html {
                    HTMLView(html: document.text)
                } else if !document.markdown {
                    CodeView(text: document.text, language: path.map { ($0 as NSString).pathExtension }, scrolled: $document.scrolled)
                } else {
                ScrollView {
                    Prose(text: document.text)
                        .textSelection(.enabled)
                        .padding(Metric.wide)
                        .frame(maxWidth: 820, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
                .keepsScroll($document.scrolled)
                }
            }
        }
        .background(flavour(.base), ignoresSafeAreaEdges: .vertical)
        .environment(\.openURL, OpenURLAction { url in library.follow(url) ? .handled : .systemAction })
        .task {
            // Coming back to unsaved edits keeps them, in the editor; otherwise the text is read afresh.
            if !document.dirty { await document.load() }
            editing = editing || document.dirty
            if document.text.isEmpty, document.editable { editing = true }
        }
        .alert("Go to Line", isPresented: $asking) {
            TextField("Line", text: $line)
            Button("Go") { goTo = Int(line) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("The file changed since Sesh read it", isPresented: Binding(get: { document.clash != nil }, set: { if !$0 { document.clash = nil } })) {
            Button("Keep my text", role: .destructive) { Task { await document.write(force: true) } }
            Button("Take the file's text") { document.takeClash() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Someone, probably an Agent, rewrote \(path ?? "it") while you were editing. Keeping your text overwrites theirs.")
        }
    }

    private var bar: some View {
        HStack(spacing: Metric.gap) {
            Group {
                if let path { CopyablePath(path: path) } else { Text("In the Vault") }
            }
            .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if document.cut {
                Text("Read-only: showing the first \(DocumentText.shown >> 20) MB").font(.caption).foregroundStyle(.secondary)
            }
            if document.code, !document.binary { languages }
            if document.saving { ProgressView().controlSize(.small) }
            if document.dirty { Text("Edited").font(.caption).foregroundStyle(.secondary) }
            if !document.code {
                Picker("", selection: $editing) {
                    Text("Read").tag(false)
                    Text("Edit").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(!document.editable)
                .help("Read or edit (⇧⌘E)")
                .background {
                    Button("") { if document.editable { editing.toggle() } }.keyboardShortcut("e", modifiers: [.command, .shift]).hidden()
                }
            }
            if let keep, document.adoptable {
                Button("Keep", action: keep).help("Keep this file as a Document of the Task")
            }
            Button("Save") {
                Task {
                    await document.write(force: false)
                    if !document.dirty { keep?() }
                }
            }
                .keyboardShortcut("s")
                .disabled(!document.dirty || document.saving)
        }
        .padding(.horizontal, Metric.pad)
        .frame(height: 32)
    }
}

extension DocumentTab {
    private var languages: some View {
        Menu(Syntax.titles.first { $0.name == grammar }?.title ?? "Plain Text") {
            Button("Plain Text") { chosen = "" }
            Divider()
            ForEach(Syntax.titles, id: \.name) { language in
                Button(language.title) { chosen = language.name }
            }
        }
        .menuStyle(.borderlessButton)
        .font(.caption)
        .fixedSize()
        .help("The language that colours the file; ⌃G goes to a line")
        .background {
            Button("") { line = ""; asking = true }.keyboardShortcut("g", modifiers: .control).hidden()
        }
    }
}

/// A source file that cannot be edited, coloured and selectable, at its own width: code is not reflowed.
private struct CodeView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let language: String?
    @Binding var scrolled: CGPoint

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: Metric.wide, height: Metric.pad)
        view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        defer { context.coordinator.memory.keep(scroll, in: $scrolled) }
        guard let view = scroll.documentView as? NSTextView, context.coordinator.shown != "\(colorScheme)\(text)" else { return }
        context.coordinator.shown = "\(colorScheme)\(text)"
        let dark = colorScheme == .dark
        let font = NSFont.monospacedSystemFont(ofSize: Metric.note, weight: .regular)
        let plain = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor((dark ? Catppuccin.Flavour.mocha : .latte)(.text)),
        ])
        view.textStorage?.setAttributedString(Highlight.code(text, language: language, dark: dark, size: Metric.note) ?? plain)
        view.sizeToFit()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// What the view shows, so it is coloured once rather than on every update.
    @MainActor final class Coordinator {
        var shown = ""
        let memory = ScrollMemory()
    }
}

/// An HTML file as a browser lays it out. Its relative links and assets stay on the machine,
/// so only what the file holds itself shows.
private struct HTMLView: NSViewRepresentable {
    let html: String

    func makeNSView(context: Context) -> WKWebView { WKWebView() }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard context.coordinator.shown != html else { return }
        context.coordinator.shown = html
        view.loadHTMLString(html, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var shown: String?
    }
}
