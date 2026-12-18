import SwiftUI

/// ⌘K: the Tasks and Tabs shown lately, then folders and Tasks by title as soon as a key is typed,
/// and what Search Everything finds.
struct CommandBar: View {
    @EnvironmentObject private var library: Library
    @StateObject private var search = Search()
    @State private var chosen = 0
    @FocusState private var focused: Bool
    /// What the bar opens with, for a debug launch to show it filled.
    var typed = ""
    var close: () -> Void = {}

    enum Row: Identifiable {
        case record(Vault, Record)
        case visit(Vault, Record, TabItem)
        case hit(Hit)

        var id: String {
            switch self {
            case .record(_, let record): record.id
            case .visit(_, let task, let tab): "visit:\(task.id):\(tab)"
            case .hit(let hit): "hit:\(hit.kind):\(hit.id)"
            }
        }
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            HStack(spacing: Metric.gap) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                // A one-line field clips the descenders of a font larger than the system's while it is edited.
                TextField("Go to a Task or folder, or search everything", text: $search.query, axis: .vertical)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .textFieldStyle(.plain)
                    .font(.ui(Metric.title))
                    .focused($focused)
                    .onSubmit { if rows.indices.contains(chosen) { open(rows[chosen]) } }
                    .onKeyPress(.downArrow) { move(1, in: rows) }
                    .onKeyPress(.upArrow) { move(-1, in: rows) }
                    .onExitCommand(perform: close)
                if search.searching { ProgressView().controlSize(.small) }
            }
            .padding(Metric.pad)
            if !rows.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                label(row)
                                    .padding(.horizontal, Metric.pad)
                                    .padding(.vertical, Metric.tiny)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(index == chosen ? Color.accentColor.opacity(0.2) : .clear)
                                    .contentShape(.rect)
                                    .onTapGesture { open(row) }
                                    .id(row.id)
                            }
                        }
                    }
                    .onChange(of: chosen) { if rows.indices.contains(chosen) { proxy.scrollTo(rows[chosen].id) } }
                }
            }
        }
        .frame(width: 600)
        .frame(maxHeight: 460, alignment: .top)
        .background(.regularMaterial, in: .rect(cornerRadius: Metric.corner))
        .overlay { RoundedRectangle(cornerRadius: Metric.corner).strokeBorder(.separator) }
        .shadow(radius: Metric.wide)
        .onAppear {
            search.library = library
            search.query = typed
            // The terminal holds the keyboard until the field is on screen.
            Task { focused = true }
        }
        .onChange(of: search.query) { chosen = 0 }
    }

    @ViewBuilder private func label(_ row: Row) -> some View {
        switch row {
        case .record(let vault, let record):
            line(icon(record), record.body.title ?? "Untitled", place(of: record, in: vault))
        case .visit(let vault, let task, .journal):
            line(icon(task), task.body.title ?? "Untitled", place(of: task, in: vault))
        case .visit(let vault, let task, let tab):
            line(tab.icon(in: vault), tab.title(in: vault), task.body.title ?? "Untitled")
        case .hit(let hit): HitRow(hit: hit)
        }
    }

    private func line(_ icon: String, _ title: String, _ place: String) -> some View {
        HStack(spacing: Metric.gap) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: Metric.wide)
            Text(title).lineLimit(1)
            Spacer()
            Text(place).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        }
        .padding(.vertical, Metric.tiny)
    }

    private func icon(_ record: Record) -> String {
        if record.kind == .folder { return "folder" }
        if record.scratchpad { return "square.and.pencil" }
        return record.body.archived == true ? "archivebox" : "checklist"
    }

    /// The Vault and folders a record sits in.
    private func place(of record: Record, in vault: Vault) -> String {
        let folders = sequence(first: record) { $0.body.parent.flatMap { vault.records[$0] } }.dropFirst()
        return ([vault.name] + folders.reversed().map { $0.body.title ?? "Folder" }).joined(separator: " › ")
    }

    /// Folders and Tasks whose titles hold every typed word, open Tasks first and closed ones last,
    /// then the search hits that are not one of them.
    private var rows: [Row] {
        let words = search.query.split(separator: " ")
        guard !words.isEmpty else { return visits }
        let records = library.vaults.flatMap { vault in
            (vault.all(.task) + vault.all(.folder))
                .filter { record in words.allSatisfy { (record.body.title ?? "").localizedCaseInsensitiveContains($0) } }
                .map { (vault, $0) }
        }
        .sorted { (rank($0.1), $0.1.body.title ?? "") < (rank($1.1), $1.1.body.title ?? "") }
        let shown = Set(records.map(\.1.id))
        return records.map { Row.record($0, $1) } + search.hits.filter { !(shown.contains($0.id) && $0.kind == "task") }.map(Row.hit)
    }

    /// Where the user has been, but not where they are, nor a Task closed or a Terminal gone since;
    /// then the other open Tasks that changed last.
    private var visits: [Row] {
        let here = library.selection.map { Library.Visit(task: $0, tab: library.current[$0] ?? .journal) }
        let tasks = library.vaults.flatMap { vault in Tree.open(in: vault).map { ($0.id, library.changed($0, in: vault)) } }
            .sorted { $0.1 > $1.1 }
            .map { Library.Visit(task: $0.0, tab: .journal) }
        let visits = library.visits + tasks.filter { task in !library.visits.contains { $0.task == task.task } }
        return visits.filter { $0 != here }.prefix(20).compactMap { visit in
            guard let vault = library.vault(of: visit.task), let task = vault.records[visit.task],
                  !task.deleted, task.body.archived != true else { return nil }
            let open = visit.tab == .journal || library.tabs[visit.task]?.contains(visit.tab) == true
            let alive = visit.tab.record.flatMap { vault.records[$0] }.map { !$0.deleted && $0.body.task == task.id } ?? false
            return open || alive ? .visit(vault, task, visit.tab) : nil
        }
    }

    private func rank(_ record: Record) -> Int {
        record.kind == .folder ? 1 : record.body.archived == true ? 2 : 0
    }

    private func move(_ step: Int, in rows: [Row]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        chosen = min(max(chosen + step, 0), rows.count - 1)
        return .handled
    }

    /// A Task opens and a folder unfolds, and the sidebar scrolls to either; a closed Task reopens.
    private func open(_ row: Row) {
        switch row {
        case .record(let vault, let record):
            if record.kind == .task { library.selection = record.id }
            library.reveal(record.id, in: vault)
        case .visit(_, let task, let tab): library.open(tab, in: task.id)
        case .hit(let hit): library.open(hit)
        }
        close()
    }
}

extension Library {
    /// Unfolds the Vault and folders a record sits in, and has the sidebar scroll to it and light it up.
    func reveal(_ id: String, in vault: Vault) {
        guard let record = vault.records[id] else { return }
        let folders = sequence(first: record) { $0.body.parent.flatMap { vault.records[$0] } }.filter { $0.kind == .folder }
        for key in ["open." + vault.name] + folders.map({ "open." + $0.id }) { UserDefaults.standard.set(true, forKey: key) }
        NotificationCenter.default.post(name: .reveal, object: id)
    }
}
