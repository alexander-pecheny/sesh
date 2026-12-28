import SwiftUI

/// What is typed in a Conversation's message box and not sent, observed apart from the
/// Conversation so that typing redraws the box alone.
@MainActor
final class Outbox: ObservableObject {
    @Published var text = "" { didSet { if text != oldValue { save?(text) } } }
    /// Messages on their way to the follower.
    @Published var sending = 0
    var save: ((String) -> Void)?

    var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// The message box under a Conversation, with its send or stop button.
struct MessageBox: View {
    @Environment(\.flavour) private var flavour
    @ObservedObject var conversation: Conversation
    @ObservedObject var outbox: Outbox
    let fresh: Bool
    let hidden: Bool
    /// How tall the box may grow with its text: half the Chat, as in Telegram.
    var tallest: CGFloat = 0
    @StateObject private var field = PlainField()
    @State private var picking = false

    private var stops: Bool { conversation.stops }

    var body: some View {
        HStack(alignment: .bottom, spacing: Metric.gap) {
            #if os(iOS)
            if let link = conversation.runner?.uploads {
                UploadButton(link: link) { picking = true }
            } else {
                Image.lucide("image-up", size: 20).foregroundStyle(flavour(.overlay0))
                    .frame(width: Metric.control, height: Metric.control)
            }
            #else
            PastedRing(uploads: field.pasted)
            #endif
            // A send from the full-screen editor jumps while the chat is covered, by sizes that
            // change as it closes; the jump is made again once it has.
            MessageField(field: field, outbox: outbox, prompt: "Message", lines: 6, tallest: tallest, runner: conversation.runner,
                         closed: { if conversation.scroll.atBottom { conversation.scroll.jump() } }) { Task { await conversation.sendDraft() } }
            Button { Task { await conversation.sendOrStop() } } label: {
                Image.lucide(stops ? "square" : "arrow-up", size: 18)
                    .foregroundStyle(flavour(.base))
                    .frame(width: Metric.control, height: Metric.control)
                    .background(flavour(stops ? .red : .mauve).opacity(!outbox.empty || stops ? 1 : 0.4), in: .circle)
            }
            .disabled(outbox.empty && !stops)
            .accessibilityLabel(stops ? "Stop" : "Send")
            .help(stops ? "Stop the Agent" : "Send")
        }
        .padding(.horizontal, Metric.pad)
        .padding(.vertical, Metric.gap)
        .background(flavour(.mantle), ignoresSafeAreaEdges: .vertical)
        #if os(iOS)
        .sheet(isPresented: $picking) {
            PhotoPicker { results in
                picking = false
                conversation.runner?.uploads?.upload(results) { field.insertPaths($0) }
            }
            .ignoresSafeArea()
        }
        #endif
        .onAppear(perform: appeared)
        #if os(macOS)
        .onChange(of: hidden) { field.catchesTyping = !hidden }
        #endif
    }

    private func appeared() {
        if fresh { DispatchQueue.main.async { field.focus() } }
        let conversation = conversation
        field.recall = { [weak conversation] in
            conversation?.rows.flatMap(\.entries).last { $0.kind == "user" && $0.text?.isEmpty == false }?.text
        }
        #if os(macOS)
        field.pasteImage = { [weak conversation] data, ext, progress in
            let path = await conversation?.upload(data, ext: ext, progress: progress)
            if path == nil, !Task.isCancelled { conversation?.problem = "Sesh could not upload the pasted image." }
            return path
        }
        field.escape = { [weak conversation] in
            guard let conversation, conversation.state == "working" else { return }
            Task { await conversation.stop() }
        }
        field.catchesTyping = !hidden
        #endif
    }
}

/// The text of a message and the button that opens it on the whole screen, for every message box.
struct MessageField: View {
    @Environment(\.flavour) private var flavour
    let field: PlainField
    @ObservedObject var outbox: Outbox
    let prompt: String
    let lines: Int
    var tallest: CGFloat = 0
    let runner: Runner?
    /// Called once the full-screen editor has closed.
    var closed: () -> Void = {}
    let send: () -> Void
    @State private var composing = false

    var body: some View {
        PlainText(field: field, text: $outbox.text, font: .systemFont(ofSize: Metric.title), lines: lines, tallest: tallest, submit: send)
            .overlay(alignment: .leading) {
                if outbox.text.isEmpty {
                    Text(prompt).font(.ui(Metric.title)).foregroundStyle(flavour(.overlay0)).allowsHitTesting(false)
                }
            }
            .padding(.leading, Metric.pad)
            .padding(.trailing, Metric.control)
            .padding(.vertical, Metric.gap)
            .frame(minHeight: Metric.control)
            .overlay(alignment: .bottomTrailing) {
                Button { composing = true } label: {
                    Image.lucide("maximize-2", size: Metric.label).foregroundStyle(flavour(.overlay1))
                        .frame(width: Metric.control, height: Metric.control)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand")
            }
            .background(flavour(.base), in: .rect(cornerRadius: Metric.control / 2))
            .foregroundStyle(flavour(.text))
            .onChange(of: composing) { if !composing { closed() } }
            .cover(isPresented: $composing) {
                #if os(iOS)
                Composer(text: $outbox.text, canSend: !outbox.empty, uploads: runner?.uploads, send: send)
                #else
                Composer(text: $outbox.text, canSend: !outbox.empty, send: send)
                #endif
            }
    }
}

/// The whole screen for a long message, on the same text as the message box.
private struct Composer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.flavour) private var flavour
    @Binding var text: String
    let canSend: Bool
    #if os(iOS)
    let uploads: HostLink?
    #endif
    let send: () -> Void
    @StateObject private var field = PlainField()
    @State private var picking = false

    var body: some View {
        NavigationStack {
            PlainText(field: field, text: $text)
                .padding(Metric.gap)
                #if os(macOS)
                .frame(minWidth: 640, idealWidth: 760, minHeight: 420, idealHeight: 560)
                #endif
                .background(flavour(.base))
                .navigationTitle("Message")
                .inlineTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    #if os(iOS)
                    if let uploads {
                        ToolbarItem(placement: .primaryAction) { UploadButton(link: uploads) { picking = true } }
                    }
                    #endif
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") {
                            send()
                            dismiss()
                        }
                        .disabled(!canSend)
                    }
                }
                .onAppear { field.focus() }
                #if os(iOS)
                .sheet(isPresented: $picking) {
                    PhotoPicker { results in
                        picking = false
                        uploads?.upload(results) { field.insertPaths($0) }
                    }
                    .ignoresSafeArea()
                }
                #endif
        }
        .tint(flavour(.mauve))
    }
}

#if os(iOS)
struct UploadButton: View {
    @Environment(\.flavour) private var flavour
    @ObservedObject var link: HostLink
    let pick: () -> Void

    var body: some View {
        Group {
            if let uploading = link.uploading {
                UploadStatus(fraction: uploading.shown, previews: uploading.previews, cancel: link.cancelUpload)
            } else {
                Button(action: pick) {
                    Image.lucide("image-up", size: 20)
                        .foregroundStyle(flavour(.subtext0))
                        .frame(width: Metric.control, height: Metric.control)
                }
                .disabled(!link.canUpload)
                .accessibilityLabel("upload")
            }
        }
        .uploadFailure($link.uploadError)
    }
}
#endif
