import Foundation

/// What Sesh asks of sesh-mux, its terminal server, on any machine, through whichever Runner
/// reaches it.
@MainActor
enum Mux {
    nonisolated static let command = "~/.sesh/bin/sesh-mux"

    /// Starts sesh-mux in place of a running server, keeping its panes; installed with it.
    nonisolated static let importer = """
        cat > ~/.sesh/bin/sesh-mux-import <<'EOF'
        #!/bin/sh
        unset SESH_MUX_SOCKET_PATH
        exec "$HOME/.sesh/bin/sesh-mux" "$@"
        EOF
        chmod 755 ~/.sesh/bin/sesh-mux-import
        """

    /// What an Agent running in Sesh reads to search Transcripts and reach other Agents.
    nonisolated static let skill = """
        ---
        name: sesh
        description: You run inside Sesh. Use to search past agent conversations on this machine, or to list, read, message or start other agents.
        ---
        ~/.sesh/bin/sesh transcripts search 'words' --limit 10  # all agent transcripts here; JSON hits with path, agent, item
        ~/.sesh/bin/sesh history --file PATH --agent AGENT --before ITEM --last 20  # what led up to a hit
        ~/.sesh/bin/sesh entry --file PATH --agent AGENT ITEM  # one message in full
        ~/.sesh/bin/sesh-mux agent list  # running agents: name, pane_id, agent_status, cwd, transcript path
        ~/.sesh/bin/sesh-mux agent read NAME --lines 80  # its screen
        ~/.sesh/bin/sesh-mux agent prompt NAME 'text' --wait  # send a message, wait until it is idle
        ~/.sesh/bin/sesh-mux tab create --cwd DIR --label TEXT  # a new tab; then `agent start NAME --kind claude --pane PANE`
        $SESH_MUX_PANE_ID is your own pane.
        """

    /// Installs sesh-mux's hooks for each Agent configured on the machine that lacks them, and in
    /// each Claude account folder. Without them sesh-mux never learns a Claude or Codex session id,
    /// and the helper cannot find its Transcript. The skill is rewritten every time, so it follows the app.
    nonisolated static let integrations = """
        skill() { mkdir -p "$1/sesh" && cat > "$1/sesh/SKILL.md" <<'EOF'
        \(skill)
        EOF
        }
        if [ -d ~/.codex ] || [ -d ~/.pi ]; then skill ~/.agents/skills; fi
        find ~ -maxdepth 1 -type d \\( -name .claude -o -name '.claude-*' \\) | while read -r config; do
            if [ -d "$config/projects" ]; then skill "$config/skills"; fi
        done
        hooks=$(\(command) integration status 2>/dev/null)
        for agent in codex pi; do
            if [ -d ~/.$agent ] && printf '%s\\n' "$hooks" | grep -q "^$agent: not installed"; then
                \(command) integration install $agent >/dev/null 2>&1
            fi
        done
        find ~ -maxdepth 1 -type d \\( -name .claude -o -name '.claude-*' \\) | while read -r config; do
            if [ -d "$config/projects" ] && [ ! -f "$config/hooks/sesh-mux-agent-state.sh" ]; then
                CLAUDE_CONFIG_DIR="$config" \(command) integration install claude >/dev/null 2>&1
            fi
        done
        true
        """

    /// Shell lines that start sesh-mux where it is down, or fail saying why they could not;
    /// `upgrade` hands a running sesh-mux over to the one just installed, panes and all.
    nonisolated static func wake(upgrade: Bool) -> String {
        let handoff = "server live-handoff --import-exe ~/.sesh/bin/sesh-mux-import"
        let up = "\(command) workspace list >/dev/null 2>&1"
        let wait = "for i in 1 2 3 4 5 6 7 8 9 10; do \(up) && break; sleep 1; done"
        return """
            if \(up); then
                \(upgrade ? "\(command) \(handoff) >/dev/null 2>&1; \(wait)" : ":")
            else
                nohup \(command) server </dev/null >/dev/null 2>&1 &
                \(wait)
            fi
            \(up) || { echo "sesh-mux did not start" >&2; exit 1; }
            """
    }

    struct Opened {
        let workspace: String
        let pane: String
        var path: String?
        var branch: String?
        /// sesh-mux already had a Workspace on this worktree, whose pane may hold an Agent.
        var reused = false
    }

    private struct Response: Decodable {
        struct Result: Decodable {
            struct Workspace: Decodable { let workspace_id: String }
            struct Pane: Decodable { let pane_id: String }
            struct Worktree: Decodable {
                let path: String
                let branch: String?
            }
            let workspace: Workspace?
            let root_pane: Pane?
            let worktree: Worktree?
            let already_open: Bool?
        }
        let result: Result
    }

    /// Runs a sesh-mux command, starting the server again and retrying once if it stopped after Sesh last woke it.
    private static func run(_ args: String, on runner: Runner) async -> Ran {
        let ran = await runner.run("\(command) \(args)")
        guard ran.err.contains("no sesh-mux server is running"), await runner.run(wake(upgrade: false)).ok else { return ran }
        return await runner.run("\(command) \(args)")
    }

    private static func opened(_ ran: Ran) -> Result<Opened, Failure> {
        guard ran.ok else { return .failure(Failure(ran.problem)) }
        guard let result = try? JSONDecoder().decode(Response.self, from: Data(ran.out.utf8)).result,
              let pane = result.root_pane?.pane_id
        else { return .failure(Failure("sesh-mux said something Sesh cannot read")) }
        return .success(Opened(
            workspace: result.workspace?.workspace_id ?? "", pane: pane,
            path: result.worktree?.path, branch: result.worktree?.branch, reused: result.already_open == true))
    }

    struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// `branch` of `repo` in its own worktree, as a sesh-mux Workspace labelled `label`: the worktree
    /// the branch already has, or else a new one.
    static func worktree(_ repo: String, branch: String, label: String, on runner: Runner) async -> Result<Opened, Failure> {
        let args = "--cwd \(quote(repo)) --branch \(quote(branch)) --label \(quote(label)) --no-focus"
        guard case .success(let found) = opened(await run("worktree open \(args)", on: runner)) else {
            return opened(await run("worktree create \(args)", on: runner))
        }
        guard found.reused, let path = found.path else { return .success(found) }
        return await tab(in: found.workspace, folder: path, label: label, on: runner).map {
            Opened(workspace: found.workspace, pane: $0.pane, path: path, branch: found.branch)
        }
    }

    static func workspace(_ folder: String, label: String, on runner: Runner) async -> Result<Opened, Failure> {
        opened(await run("workspace create --cwd \(quote(folder)) --label \(quote(label)) --no-focus", on: runner))
    }

    /// Another pane in an existing Workspace, for a second Agent session or a Terminal.
    static func tab(in workspace: String, folder: String, label: String, on runner: Runner) async -> Result<Opened, Failure> {
        let ran = await run(
            "tab create --workspace \(quote(workspace)) --cwd \(quote(folder)) --label \(quote(label)) --no-focus", on: runner)
        return opened(ran).map { Opened(workspace: workspace, pane: $0.pane) }
    }

    /// What sesh-mux says of a pane.
    struct Pane: Decodable {
        struct Session: Decodable { let path: String? }
        /// The id `sesh-mux terminal attach` takes.
        let terminal_id: String
        /// The Agent running in it; a pane whose Agent exited is a bare shell.
        let agent: String?
        let agent_session: Session?
        /// The Agent's name, and the folder the pane works in.
        var name: String?
        var cwd: String?
    }

    enum Lookup {
        case found(Pane)
        /// sesh-mux answered that it has no such pane.
        case gone
        /// The machine or sesh-mux did not answer, which says nothing of the pane.
        case unreachable(String)
    }

    static func look(for pane: String, on runner: Runner) async -> Lookup {
        struct Got: Decodable {
            struct Result: Decodable { let pane: Pane }
            let result: Result
        }
        let ran = await run("pane get \(quote(pane))", on: runner)
        if let got = try? JSONDecoder().decode(Got.self, from: Data(ran.out.utf8)) { return .found(got.result.pane) }
        return (ran.err + ran.out).contains("pane_not_found") ? .gone : .unreachable(ran.problem)
    }

    /// The command that shows a pane's terminal, taken over from any other device showing it.
    static func attach(_ terminal: String) -> String { "\(command) terminal attach \(quote(terminal)) --takeover" }

    /// Whether a pane's shell runs nothing in its foreground, so closing it loses nothing.
    static func bare(_ pane: String, on runner: Runner) async -> Bool {
        struct Got: Decodable {
            struct Result: Decodable {
                struct Info: Decodable {
                    let shell_pid: Int?
                    let foreground_process_group_id: Int?
                }
                let process_info: Info
            }
            let result: Result
        }
        let ran = await run("pane process-info --pane \(quote(pane))", on: runner)
        guard let info = try? JSONDecoder().decode(Got.self, from: Data(ran.out.utf8)).result.process_info,
              let shell = info.shell_pid else { return false }
        return info.foreground_process_group_id == shell
    }

    /// Ends a Terminal's shell.
    static func close(_ pane: String, on runner: Runner) async {
        _ = await run("pane close \(quote(pane))", on: runner)
    }

    /// The link `--remote-control` prints when it starts, which opens the Claude app on
    /// exactly this conversation.
    static func claudeLink(for pane: String, on runner: Runner) async -> URL? {
        let ran = await run("agent read \(quote(pane)) --source recent-unwrapped --lines 1000"
                + " | grep -o 'https://claude.ai/code/session_[A-Za-z0-9_]*' | tail -n 1", on: runner)
        return URL(string: ran.out.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.host == nil ? nil : $0 }
    }

    static func removeWorktree(of workspace: String, force: Bool, on runner: Runner) async -> Ran {
        await run("worktree remove --workspace \(quote(workspace))\(force ? " --force" : "")", on: runner)
    }

    static func closeWorkspace(_ workspace: String, on runner: Runner) async {
        _ = await run("workspace close \(quote(workspace))", on: runner)
    }

    static func agentNames(on runner: Runner) async -> Set<String> {
        struct List: Decodable {
            struct Result: Decodable {
                struct Agent: Decodable { let name: String? }
                let agents: [Agent]
            }
            let result: Result
        }
        let ran = await run("agent list", on: runner)
        let list = try? JSONDecoder().decode(List.self, from: Data(ran.out.utf8))
        return Set(list?.result.agents.compactMap(\.name) ?? [])
    }

    /// The Workspaces sesh-mux has open right now, by id, with their labels.
    static func workspaces(on runner: Runner) async -> [String: String] {
        struct List: Decodable {
            struct Result: Decodable {
                struct Workspace: Decodable {
                    let workspace_id: String
                    let label: String
                }
                let workspaces: [Workspace]
            }
            let result: Result
        }
        let ran = await run("workspace list", on: runner)
        let list = try? JSONDecoder().decode(List.self, from: Data(ran.out.utf8))
        return Dictionary(list?.result.workspaces.map { ($0.workspace_id, $0.label) } ?? [], uniquingKeysWith: { a, _ in a })
    }
}
