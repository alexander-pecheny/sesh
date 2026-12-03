import Foundation

extension Library {
    /// Opens the Task's Files Tab, making one if it has none, with the focused Side on `path` on
    /// `machine`, or where it was when `path` is nil.
    func openFiles(_ path: String?, on machine: String?, in task: String) {
        guard let vault = vault(of: task) else { return }
        let record = vault.children(.document, task: task).first { $0.body.kind == "files" }
            ?? vault.create(.document, .init(title: "Files", task: task, path: "/", kind: "files",
                                              sides: path == nil && machine != nil ? [FileSide(machine: machine, path: ""), FileSide(path: "")] : nil))
        open(.document(record.id), in: task)
        guard let path else { return }
        Task { await FilesModel.of(record.id, in: vault).reveal(path, on: machine) }
    }
}
