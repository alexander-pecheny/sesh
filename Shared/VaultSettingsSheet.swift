import SwiftUI

/// Settings that every device opening the Vault shares, kept in the Vault itself.
struct VaultSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.flavour) private var flavour
    @ObservedObject var vault: Vault
    @State private var links: [LinkRule] = []
    @State private var remote = true
    @State private var bypass = true
    @State private var code = false

    private var kept: [LinkRule] { links.filter { !$0.pattern.isEmpty && !$0.url.isEmpty } }
    private var valid: Bool { kept.allSatisfy { (try? Regex($0.pattern)) != nil } }

    var body: some View {
        #if os(macOS)
        Form { sections }
            .formStyle(.grouped)
            .frame(width: 560)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(!valid) }
            }
            .onAppear(perform: load)
        #else
        SheetForm(title: vault.name, action: "Save", enabled: valid, working: false, perform: save) { sections }
            .onAppear(perform: load)
        #endif
    }

    @ViewBuilder private var sections: some View {
        Section {
            Toggle("Claude remote control", isOn: $remote)
        } footer: {
            Text("New Claude sessions can be reached from the Claude app. Each new session can still choose otherwise.")
        }
        Section {
            Toggle("Claude Code Mode", isOn: $code)
        } footer: {
            Text("New Claude sessions start in Code Mode, where Claude writes JavaScript that runs several tools at once. It turns remote control off. Each new session can still choose otherwise, but a running one cannot switch.")
        }
        Section {
            Toggle("Skip permissions", isOn: $bypass)
        } footer: {
            Text("New Claude and Codex sessions act without asking. When off, the chat shows each request to approve. A session's Tab menu can change it later, which restarts its Agent.")
        }
        Section {
            ForEach($links) { $rule in
                VStack(alignment: .leading) {
                    HStack {
                        TextField("Pattern", text: $rule.pattern, prompt: Text(verbatim: "[A-Z]+-[0-9]+"))
                        Button(role: .destructive) { links.removeAll { $0.id == rule.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove link")
                    }
                    TextField("Link", text: $rule.url, prompt: Text(verbatim: "https://linear.app/team/issue/$0"))
                    if !rule.pattern.isEmpty, (try? Regex(rule.pattern)) == nil {
                        Text("Not a regular expression.").font(.ui(Metric.caption)).foregroundStyle(flavour(.red))
                    }
                }
                .font(.system(size: Metric.label, design: .monospaced))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            }
            Button("Add Link") { links.append(LinkRule()) }
        } header: {
            Text("Links in Agent messages")
        } footer: {
            Text("Text matching a pattern becomes a link. In the link, $0 stands for the matched text and $1 for its first group.")
        }
    }

    private func load() {
        links = vault.settings.body.links ?? []
        remote = vault.settings.body.remote ?? true
        bypass = vault.settings.body.bypass ?? true
        code = vault.settings.body.code ?? false
    }

    private func save() {
        var settings = vault.settings
        settings.body.links = kept
        settings.body.remote = remote
        settings.body.bypass = bypass
        settings.body.code = code
        vault.write(settings)
        dismiss()
    }
}
