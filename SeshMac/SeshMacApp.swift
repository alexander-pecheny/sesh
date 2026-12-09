import SwiftUI

struct SeshMacApp: App {
    @StateObject private var library = Library()

    init() {
        sesh_forget_session_environment()
        Device.name()
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            root
                .onOpenURL { _ = library.follow($0) }
                // A link opens in the window that is already there, not a new one.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    Machine.stopAll()
                }
                #if DEBUG
                .background(Offscreen())
                #endif
        }
        // A first window fills the screen; after that macOS restores the size it was left at.
        .defaultWindowPlacement { _, context in
            WindowPlacement(context.defaultDisplay.visibleRect.origin, size: context.defaultDisplay.visibleRect.size)
        }
        .commands {
            // One window: its sidebar and Tabs would only mirror a second's.
            CommandGroup(replacing: .newItem) {
                Button("New Task…") { NotificationCenter.default.post(name: .newTask, object: nil) }.keyboardShortcut("n")
                Button("New Tab") { NotificationCenter.default.post(name: .newTab, object: library.selection) }.keyboardShortcut("t")
            }
            // Command-W closes a Tab, as in a browser, never the window.
            CommandGroup(replacing: .saveItem) {
                Button("Close Tab") { library.closeCurrent() }.keyboardShortcut("w")
            }
            CommandGroup(before: .windowArrangement) {
                Button("Show Next Tab") { library.cycle(by: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Show Previous Tab") { library.cycle(by: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                Divider()
            }
            // Find in whatever text has the focus: a file, a Document, an editor.
            CommandGroup(after: .textEditing) {
                Button("Find…") { find(.showFindInterface) }.keyboardShortcut("f")
                Button("Find Next") { find(.nextMatch) }.keyboardShortcut("g")
                Button("Find Previous") { find(.previousMatch) }.keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Search Everything…") { NotificationCenter.default.post(name: .searchAll, object: nil) }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                Button("Go to…") { NotificationCenter.default.post(name: .commandBar, object: nil) }.keyboardShortcut("k")
            }
        }
    }

    @ViewBuilder private var root: some View {
        #if DEBUG
        if let file = UserDefaults.standard.string(forKey: "markdown") {
            MarkdownWindow(file: file)
        } else if let file = UserDefaults.standard.string(forKey: "stream") {
            StreamDemo(file: file).frame(width: 800, height: 600)
        } else if let file = UserDefaults.standard.string(forKey: "document") {
            DocumentWindow(file: file).environmentObject(library)
        } else if let folder = UserDefaults.standard.string(forKey: "files") {
            FilesWindow(left: folder, right: UserDefaults.standard.string(forKey: "filesRight")).environmentObject(library)
        } else if let repo = UserDefaults.standard.string(forKey: "newtab") {
            NewTabWindow(repo: repo).environmentObject(library)
        } else if let folder = UserDefaults.standard.string(forKey: "picker") {
            FolderPicker(machine: .mac, start: folder, home: NSHomeDirectory()) { _ in }
        } else if let typed = UserDefaults.standard.string(forKey: "startsheet") {
            StartSheetWindow(typed: typed).environmentObject(library)
        } else if let typed = UserDefaults.standard.string(forKey: "commandbar") {
            CommandBar(typed: typed).environmentObject(library)
        } else {
            RootView().environmentObject(library)
        }
        #else
        RootView().environmentObject(library)
        #endif
    }

    private func find(_ action: NSTextFinder.Action) {
        // A Conversation is no text view, so it takes Find itself.
        if let task = library.selection, library.current[task]?.conversation == true {
            return NotificationCenter.default.post(name: .findInConversation, object: action)
        }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
    }
}

extension Notification.Name {
    static let newTask = Notification.Name("newTask")
    static let searchAll = Notification.Name("searchAll")
    static let commandBar = Notification.Name("commandBar")
    static let reveal = Notification.Name("reveal")
    /// Asks the Task it names to open a new Tab.
    static let newTab = Notification.Name("newTab")
}

#if DEBUG
/// `-markdown FILE` shows the file as an Agent's reply in a Conversation, `-width` points wide,
/// so a reply's drawing can be checked with `-snapshot` and no Host; a `.jsonl` FILE holds the entries themselves.
private struct MarkdownWindow: View {
    @StateObject private var conversation = Conversation(pane: "markdown", agent: nil, runner: nil)
    let file: String

    var body: some View {
        let width = UserDefaults.standard.double(forKey: "width")
        ConversationView(conversation: conversation, title: file, fresh: false)
            .frame(width: width > 0 ? width : 900, height: 1000)
            .task {
                let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
                if file.hasSuffix(".jsonl") {
                    text.split(separator: "\n").forEach { conversation.receive(String($0)) }
                    return conversation.receive(#"{"t": "cursor", "cursor": "0"}"#)
                }
                let entry: [String: Any] = ["t": "entry", "id": "md", "kind": "text", "summary": "", "at": "2026-10-09T12:00:00Z", "text": text]
                guard let data = try? JSONSerialization.data(withJSONObject: entry) else { return }
                conversation.receive(String(decoding: data, as: UTF8.self))
                conversation.receive(#"{"t": "cursor", "cursor": "0"}"#)
            }
    }
}

/// `-document FILE` opens a file, or a folder to browse, on the Mac in a Document Tab, in a Vault kept apart and never
/// sent anywhere, so a Document's drawing can be checked with `-snapshot`.
private struct DocumentWindow: View {
    @StateObject private var document: DocumentText

    init(file: String) {
        _document = StateObject(wrappedValue: {
            let vault = Vault(.init(name: "document-check", alias: nil))
            let record = vault.records.values.first { $0.body.path == file }
                ?? vault.create(.document, .init(title: (file as NSString).lastPathComponent, path: file))
            return DocumentText(vault: vault, id: record.id)
        }())
    }

    var body: some View {
        Group {
            if document.folder {
                FolderBrowser(document: document)
            } else {
                DocumentTab(document: document)
            }
        }
        .frame(width: 900, height: 700)
    }
}

/// `-files FOLDER` shows a Files Tab with both Sides on the Mac's FOLDER; either `-files` or
/// `-filesRight` as `MACHINE|FOLDER` puts a Side elsewhere, such as `phone:UDID|/Media/`, in a Vault kept
/// apart, to check them with `-snapshot`.
private struct FilesWindow: View {
    @EnvironmentObject private var library: Library
    let left: String
    let right: String?
    @StateObject private var vault = Vault(.init(name: "files-check", alias: nil))
    @ObservedObject private var asking = Asking.shared

    var body: some View {
        let task = vault.all(.task).first { !$0.scratchpad } ?? vault.create(.task, .init(title: "Check Files"))
        let side = { (text: String) in
            let parts = text.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return parts.count > 1 ? FileSide(machine: parts[0].isEmpty ? nil : parts[0], path: parts[1]) : FileSide(path: text)
        }
        let (one, other) = (side(left), side(right ?? left))
        let record = vault.children(.document, task: task.id).first { $0.body.kind == "files" }.map { found in
            var record = found
            record.body.sides = [one, other]
            if record != found { vault.write(record) }
            return record
        } ?? vault.create(.document, .init(title: "Files", task: task.id, path: "/", kind: "files", sides: [one, other]))
        FilesView(model: FilesModel.of(record.id, in: vault), task: task.id)
            .frame(width: 1100, height: 700)
            .background { if let link = asking.link { Questions(link: link) } }
    }
}

/// `-newtab REPO` warms an Agent in a new Tab working in REPO, in a Vault kept apart, and with
/// `-newtabClose SECONDS` closes the Tab that long after, to check what taking it back leaves;
/// `-newtabSwitch REPO` moves it to REPO first, twelve seconds in.
private struct NewTabWindow: View {
    @EnvironmentObject private var library: Library
    let repo: String
    @State private var tab: NewAgentTab?

    var body: some View {
        Group { if let tab { NewAgentTabView(tab: tab) } else { Color.clear } }
            .frame(width: 900, height: 600)
            .task {
                let vault = Vault(.init(name: "newtab-check", alias: nil))
                let task = vault.all(.task).first { !$0.scratchpad } ?? vault.create(.task, .init(title: "Check new tab", branch: "check/new-tab"))
                let made = NewAgentTab(task: task, in: vault, library: library)
                made.repo = repo
                tab = made
                if let other = UserDefaults.standard.string(forKey: "newtabSwitch") {
                    try? await Task.sleep(for: .seconds(12))
                    made.repo = other
                }
                let wait = UserDefaults.standard.double(forKey: "newtabClose")
                guard wait > 0 else { return }
                try? await Task.sleep(for: .seconds(wait))
                made.close()
            }
    }
}

/// `-picker FOLDER` shows the folder picker on the Mac, and `-startsheet TEXT` the New Tab
/// sheet with TEXT typed as its repository, or as it opens when TEXT is blank, in a Vault kept
/// apart, to check them with `-snapshot`.
private struct StartSheetWindow: View {
    let typed: String
    @StateObject private var vault = Vault(.init(name: "sheet-check", alias: nil))

    var body: some View {
        let task = vault.all(.task).first { !$0.scratchpad } ?? vault.create(.task, .init(title: "Check the sheet"))
        let draft = NewTabSheet.Draft(tab: .session, agent: .claude, alias: nil, choice: "\u{0}other", typed: typed, config: "", remote: true,
                                      bypass: true, code: false, parallel: false, newBranch: "")
        NewTabSheet(vault: vault, task: task, shown: typed.trimmingCharacters(in: .whitespaces).isEmpty ? .init() : .init(draft: draft), failed: { _ in }, terminal: { _ in })
    }
}

/// `-snapshot PATH` draws the window into a PNG every two seconds, or every
/// `-snapshotEvery SECONDS`, so a test can look at an app launched hidden (`open -j`) without
/// its window ever reaching the screen. A `{t}` in PATH becomes the time in milliseconds.
private struct Offscreen: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        guard let path = UserDefaults.standard.string(forKey: "snapshot") else { return view }
        let every = UserDefaults.standard.double(forKey: "snapshotEvery")
        Timer.scheduledTimer(withTimeInterval: every > 0 ? every : 2, repeats: true) { [weak view] _ in
            MainActor.assumeIsolated {
                guard let content = view?.window?.contentView,
                      let image = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
                content.cacheDisplay(in: content.bounds, to: image)
                let file = path.replacingOccurrences(of: "{t}", with: String(Int(Date().timeIntervalSince1970 * 1000)))
                try? image.representation(using: .png, properties: [:])?.write(to: URL(filePath: file))
            }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#endif

extension Library {
    /// The selected Task's current Tab, unless it is the Journal, which never closes.
    func closeCurrent() {
        guard let task = selection, let tab = current[task], tab != .journal else { return }
        close(tab, in: task)
    }

    /// Moves to the selected Task's next or previous Tab, round from the last to the Journal.
    func cycle(by step: Int) {
        guard let task = selection else { return }
        let all = [TabItem.journal] + (tabs[task] ?? [])
        let index = all.firstIndex(of: current[task] ?? .journal) ?? 0
        current[task] = all[(index + step + all.count) % all.count]
    }
}
