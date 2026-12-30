import Foundation
import SQLite3

/// The AI coding agent running in a terminal tab, as told by its processes and by the records it keeps itself.
struct TerminalAgent: Sendable {
    enum Kind: Sendable { case claude, codex, antigravity, opencode }

    let kind: Kind
    let startedAt: Date
    let directory: URL?
    /// nil when the agent leaves no record of what it is doing.
    var isWorking: Bool?
    /// The agent itself says that it waits for the next prompt, not for a permission or an answer.
    var isIdle = false
    var conversation: String?
    /// Opens the same conversation with the same settings; nil unless both are known for certain.
    var resumeCommand: String?
}

/// What one terminal tab is running at the moment.
struct TerminalSnapshot: Sendable {
    /// Read on the main thread, for `take` to run on any other.
    struct Request: Sendable {
        let device: UInt32
        let title: String
        let titleReceivedAt: Date
        /// The conversation found by the previous snapshot.
        let conversation: String?
    }

    /// Bytes used by the shell and everything started from it.
    let memory: UInt64
    let agent: TerminalAgent?
    /// Something is running besides the shell and `agent`.
    let hasOtherWork: Bool

    static func take(_ request: Request) -> TerminalSnapshot? {
        guard let shell = TerminalProcess.shell(on: request.device),
              let children = TerminalProcess.descendants(of: shell.pid) else { return nil }
        let running = (shell.isLoginShell ? [] : [shell]) + children
        let (agent, processes) = TerminalAgent.find(in: running, request: request)
        return TerminalSnapshot(memory: ([shell] + children).reduce(0) { $0 + $1.memory }, agent: agent,
                                hasOtherWork: running.contains { !processes.contains($0.pid) })
    }
}

extension TerminalAgent {
    private struct Launch {
        let process: TerminalProcess
        let kind: Kind
        let arguments: ArraySlice<String>
        let environment: [String: String]
        /// A script started by node or bun; the npm packages start the real program from one, with the same arguments.
        let isScript: Bool
    }

    private static let conversationVariables = [
        "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "ANTIGRAVITY_ROOT_CONVERSATION_ID", "ANTIGRAVITY_CONVERSATION_ID", "OPENCODE_SESSION_ID",
    ]

    /// The agent the user talks to in this tab, and the processes that make it up. Agents that it started
    /// itself count as its work. Two agents side by side cannot be told apart, so neither is returned.
    fileprivate static func find(in processes: [TerminalProcess], request: TerminalSnapshot.Request) -> (TerminalAgent?, Set<pid_t>) {
        var launches: [pid_t: Launch] = [:]
        var environments: [pid_t: [String: String]] = [:]
        for process in processes {
            let (arguments, environment) = process.launch(environment: Set(conversationVariables))
            environments[process.pid] = environment
            launches[process.pid] = launch(process, arguments, environment)
        }
        let parents = Dictionary(processes.map { ($0.pid, $0.parent) }) { first, _ in first }
        func startedByAgent(_ launch: Launch) -> Bool {
            var pid = launch.process.parent
            while let parent = parents[pid] {
                if launches[pid] != nil { return true }
                pid = parent
            }
            return false
        }
        let top = launches.values.filter { !startedByAgent($0) }
        guard top.count == 1, var launch = top.first else { return (nil, []) }
        var own: Set = [launch.process.pid]
        if launch.isScript, let program = launches.values.first(where: {
            $0.process.parent == launch.process.pid && $0.kind == launch.kind && !$0.isScript && $0.arguments == launch.arguments
        }) {
            launch = program
            own.insert(program.process.pid)
        }
        // Claude Code keeps the Mac awake with this for five minutes after each answer.
        own.formUnion(processes.filter { $0.parent == launch.process.pid && $0.name == "caffeinate" }.map(\.pid))
        // A conversation inherited from the environment is the one Sumi itself was started from.
        let childConversations = processes.filter { $0.parent == launch.process.pid }.compactMap { child in
            conversation(in: environments[child.pid] ?? [:], kind: launch.kind)
        }.filter { $0 != conversation(in: launch.environment, kind: launch.kind) }
        return (inspect(launch, childConversations: childConversations, request: request), own)
    }

    private static func inspect(_ launch: Launch, childConversations: [String], request: TerminalSnapshot.Request) -> TerminalAgent {
        let process = launch.process
        var agent = TerminalAgent(kind: launch.kind, startedAt: process.startedAt, directory: TerminalProcess.directory(of: process.pid))
        let options = Options(launch.arguments, kind: launch.kind)
        // What the agent has open now goes before the arguments: they keep the first conversation after a switch.
        var open: Set<String> = []
        switch launch.kind {
        case .claude:
            if let record = ClaudeRecord(process) {
                open = [record.sessionId.lowercased()]
                agent.isWorking = record.isWorking
                agent.isIdle = record.status == "idle"
            }
        case .codex:
            // The history is written by a server that all terminals share. The title names the conversation.
            if request.titleReceivedAt >= process.startedAt, let name = codexName(inTitle: request.title),
               let id = codexConversation(named: name, directory: agent.directory, known: request.conversation) {
                open = [id]
            } else {
                open = openConversations(process, kind: .codex)
            }
        case .antigravity: open = openConversations(process, kind: .antigravity)
        case .opencode: break
        }
        if open.isEmpty { open = Set(childConversations + [options?.conversation].compactMap { $0 }) }
        if open.count == 1, let id = open.first {
            agent.conversation = id
            agent.resumeCommand = options?.resumeCommand(id)
        }
        return agent
    }

    private static func launch(_ process: TerminalProcess, _ arguments: [String], _ environment: [String: String]) -> Launch? {
        guard let program = arguments.first.map({ ($0 as NSString).lastPathComponent }) else { return nil }
        var rest = arguments.dropFirst()
        let kind: Kind
        var isScript = false
        switch program {
        case "claude": kind = .claude
        case "codex": kind = .codex
        case "agy", "antigravity": kind = .antigravity
        case "opencode": kind = .opencode
        case "node", "nodejs", "bun":
            guard let script = rest.popFirst() else { return nil }
            isScript = true
            if script.hasSuffix("/@anthropic-ai/claude-code/cli.js") { kind = .claude }
            else if script.hasSuffix("/@openai/codex/bin/codex.js") { kind = .codex }
            else if script.hasSuffix("/opencode-ai/bin/opencode") { kind = .opencode }
            else { return nil }
        default: return nil
        }
        // Codex also runs as a server for other programs, which nobody talks to in the terminal.
        if kind == .codex, rest.first == "app-server" { return nil }
        return Launch(process: process, kind: kind, arguments: rest, environment: environment, isScript: isScript)
    }

    // MARK: Conversations

    private static func conversation(_ value: String, kind: Kind) -> String? {
        if kind == .opencode {
            let id = value.dropFirst(4)
            return value.hasPrefix("ses_") && !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? value : nil
        }
        return UUID(uuidString: value) == nil ? nil : value.lowercased()
    }

    private static func conversation(in environment: [String: String], kind: Kind) -> String? {
        let value = switch kind {
        case .claude: environment["CLAUDE_CODE_SESSION_ID"]
        case .codex: environment["CODEX_THREAD_ID"]
        case .antigravity: environment["ANTIGRAVITY_ROOT_CONVERSATION_ID"] ?? environment["ANTIGRAVITY_CONVERSATION_ID"]
        case .opencode: environment["OPENCODE_SESSION_ID"]
        }
        return value.flatMap { conversation($0, kind: kind) }
    }

    /// Claude Code keeps ~/.claude/sessions/<pid>.json up to date while it runs.
    private struct ClaudeRecord: Decodable {
        let pid: pid_t
        let sessionId: String
        let kind: String
        let status: String?

        var isWorking: Bool? {
            switch status {
            case "busy", "working": true
            case "idle", "waiting", "blocked": false
            default: nil
            }
        }

        init?(_ process: TerminalProcess) {
            let url = home.appendingPathComponent(".claude/sessions/\(process.pid).json")
            // An older file is left over from another process that had the same number.
            guard let written = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  written >= process.startedAt, let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(Self.self, from: data),
                  record.pid == process.pid, record.kind == "interactive",
                  conversation(record.sessionId, kind: .claude) != nil else { return nil }
            self = record
        }
    }

    /// Conversations whose files the process is writing to or, for Antigravity, watching.
    private static func openConversations(_ process: TerminalProcess, kind: Kind) -> Set<String> {
        let needed = proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0, nil, 0)
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard needed > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 1)
        let received = files.withUnsafeMutableBytes { proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard received > 0 else { return [] }
        let antigravity = home.appendingPathComponent(".gemini/antigravity-cli").path
        var result: Set<String> = []
        for file in files.prefix(Int(received) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(process.pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let isWriting = info.pfi.fi_openflags & UInt32(FWRITE) != 0
            let name: Substring?
            if kind == .codex {
                // …/sessions/2026/12/29/rollout-2026-12-29T10-00-00-<conversation>[_<history>].jsonl
                name = isWriting && path.contains("/sessions/")
                    ? path.firstMatch(of: #/\/rollout-[-0-9]{10}T[-0-9]{8}-([-0-9a-fA-F]{36})(_[-0-9a-fA-F]{36})?\.jsonl$/#)?.1 : nil
            } else if isWriting {
                name = path.hasPrefix(antigravity + "/presence/") && path.hasSuffix(".lock")
                    ? path.dropFirst(antigravity.count + 10).dropLast(5) : nil
            } else {
                name = info.pfi.fi_openflags & UInt32(O_EVTONLY) != 0 && path.hasPrefix(antigravity + "/brain/")
                    ? path.dropFirst(antigravity.count + 7) : nil
            }
            if let name, let id = conversation(String(name), kind: kind) { result.insert(id) }
        }
        return result
    }

    /// Codex titles read "<progress> <conversation> | <project>"; without a conversation name there is no bar.
    private static func codexName(inTitle title: String) -> String? {
        guard let bar = title.range(of: " | ", options: .backwards) else { return nil }
        var name = title[..<bar.lowerBound]
        for status in ["[ ! ] Action Required", "[ . ] Action Required"] where name.hasPrefix(status) {
            name = name.dropFirst(status.count)
            guard name.hasPrefix(" | ") else { return nil }
            name = name.dropFirst(3)
        }
        if let first = name.first, "●⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏".contains(first), name.dropFirst().first == " " { name = name.dropFirst(2) }
        return name.isEmpty ? nil : String(name)
    }

    /// The conversation with the name shown in the title. Of several with that name, the one already known
    /// goes first, then the only one in the same folder.
    private static func codexConversation(named name: String, directory: URL?, known: String?) -> String? {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let file = home.appendingPathComponent(".codex/state_5.sqlite").absoluteString
        guard sqlite3_open_v2(file, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = "SELECT id, name, cwd FROM threads WHERE archived = 0 AND name IS NOT NULL AND coalesce(thread_source, 'user') = 'user'"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        var found: [(id: String, directory: String)] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            let row = (0..<3).map { sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? "" }
            let stored = row[1].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            // Codex shortens names in titles to 48 characters.
            if stored == name || (stored.count > 48 && stored.prefix(45) + "..." == name) { found.append((row[0].lowercased(), row[2])) }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { return nil }
        if let known, found.contains(where: { $0.id == known }) { return known }
        if found.count > 1 { found.removeAll { $0.directory != directory?.path } }
        return found.count == 1 ? conversation(found[0].id, kind: .codex) : nil
    }

    /// Claude Code has a conversation number before the first prompt, but nothing to go back to: it then
    /// starts anew. `command` is one made by `Options.resumeCommand`.
    static func startable(_ command: String) -> String {
        guard command.hasPrefix("claude "), let resume = command.range(of: " --resume ", options: .backwards) else { return command }
        let projects = home.appendingPathComponent(".claude/projects")
        let file = command[resume.upperBound...] + ".jsonl"
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        let exists = folders.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent(String(file)).path) }
        return exists ? command : String(command[..<resume.lowerBound])
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser

    // MARK: Arguments

    /// The settings an agent was started with. Anything not listed here (a prompt, a subcommand, a setting that
    /// needs quoting) makes the result nil, so that a conversation never continues with other settings.
    private struct Options {
        private let kind: Kind
        private var settings: [String] = []
        private(set) var conversation: String?

        init?(_ arguments: ArraySlice<String>, kind: Kind) {
            self.kind = kind
            let conversationOptions: Set<String>, ignored: Set<String>, switches: Set<String>, parameters: Set<String>
            switch kind {
            case .claude:
                conversationOptions = ["--resume", "-r", "--session-id"]
                ignored = ["--continue", "-c"]
                switches = ["--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--verbose", "--chrome", "--no-chrome"]
                parameters = ["--model", "--permission-mode", "--effort", "--agent"]
            case .codex:
                conversationOptions = ["resume"]
                ignored = ["--last"]
                switches = ["--full-auto", "--yolo", "--dangerously-bypass-approvals-and-sandbox", "--search", "--no-alt-screen", "--no-daemon"]
                parameters = ["-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval", "-p", "--profile"]
            case .antigravity:
                conversationOptions = ["--conversation", "--resume", "-r"]
                ignored = []
                switches = ["--dangerously-skip-permissions", "--sandbox", "--no-server", "--server"]
                parameters = ["--mode", "--model", "--effort", "--agent", "--project"]
            case .opencode:
                conversationOptions = ["--session", "-s"]
                ignored = ["--continue", "-c"]
                switches = ["--auto", "--mini"]
                parameters = ["-m", "--model", "--agent"]
            }
            var rest = arguments
            while let argument = rest.popFirst() {
                let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
                let name = parts.first ?? ""
                if ignored.contains(argument) {
                    continue
                } else if switches.contains(argument) {
                    if !settings.contains(argument) { settings.append(argument) }
                } else if conversationOptions.contains(name) {
                    // Without a conversation the agent lets the user pick one.
                    if let id = TerminalAgent.conversation(parts.count == 2 ? parts[1] : rest.first ?? "", kind: kind) {
                        conversation = id
                        if parts.count == 1 { rest.removeFirst() }
                    }
                } else if kind == .codex, conversation == nil, let id = TerminalAgent.conversation(argument, kind: kind) {
                    conversation = id  // codex resume --search <conversation>
                } else if parameters.contains(name), let value = parts.count == 2 ? parts[1] : rest.popFirst(),
                          let first = value.first, first.isLetter || first.isNumber,
                          value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.,:@%+".contains($0)) }) {
                    settings += [name, value]
                } else {
                    return nil
                }
            }
        }

        func resumeCommand(_ id: String) -> String {
            let words = switch kind {
            case .claude: ["claude"] + settings + ["--resume", id]
            case .codex: ["codex", "resume"] + settings + [id]
            case .antigravity: ["agy"] + settings + ["--conversation", id]
            case .opencode: ["opencode"] + settings + ["--session", id]
            }
            return words.joined(separator: " ")
        }
    }
}
