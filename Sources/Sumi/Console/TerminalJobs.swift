import AppKit

/// A PID plus its birth time prevents a delayed close from signalling a reused PID.
struct TerminalProcess: Sendable {
    let pid: pid_t
    let parent: pid_t
    let startedSeconds: UInt64
    let startedMicroseconds: UInt64
    let name: String
    /// Device number of the controlling terminal.
    let terminal: UInt32

    init?(_ pid: pid_t) {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        self.pid = pid
        parent = pid_t(bitPattern: info.pbi_ppid)
        startedSeconds = info.pbi_start_tvsec
        startedMicroseconds = info.pbi_start_tvusec
        terminal = info.e_tdev
        name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    var startedAt: Date {
        Date(timeIntervalSince1970: Double(startedSeconds) + Double(startedMicroseconds) / 1_000_000)
    }

    /// Bytes of memory that belong to this process alone, as Activity Monitor counts them.
    var memory: UInt64 {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage.ri_phys_footprint : 0
    }

    /// The command line, and the environment variables named in `names`; other variables are not kept.
    func launch(environment names: Set<String>) -> (arguments: [String], environment: [String: String]) {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return ([], [:]) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return ([], [:]) }
        // Layout: argument count, executable path, padding zeros, arguments, environment.
        let count = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        let bytes = buffer[MemoryLayout<Int32>.size..<size]
        guard count > 0, let pathEnd = bytes.firstIndex(of: 0),
              let start = bytes[pathEnd...].firstIndex(where: { $0 != 0 }) else { return ([], [:]) }
        let strings = bytes[start...].split(separator: 0, omittingEmptySubsequences: false)
        guard strings.count > count else { return ([], [:]) }
        var environment: [String: String] = [:]
        for entry in strings[count...] {
            guard let equals = entry.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let name = String(decoding: entry[..<equals], as: UTF8.self)
            if names.contains(name) { environment[name] = String(decoding: entry[(equals + 1)...], as: UTF8.self) }
        }
        return (strings[..<count].map { String(decoding: $0, as: UTF8.self) }, environment)
    }

    /// The name the program was started with: Claude Code's own process name is its version number.
    var displayName: String {
        launch(environment: []).arguments.first.map { ($0 as NSString).lastPathComponent } ?? name
    }

    /// The engine starts the shell through login(1), which runs as root and cannot be inspected. The shell
    /// is the process below one of Sumi's children that has the given terminal device.
    static func shell(on device: UInt32) -> TerminalProcess? {
        for child in children(of: getpid()) ?? [] {
            for pid in [child] + (children(of: child) ?? []) {
                if let process = TerminalProcess(pid), process.terminal == device { return process }
            }
        }
        return nil
    }

    /// `exec command` replaces the login shell without adding a child process.
    var isLoginShell: Bool { Self.loginShellNames.contains(name) }

    /// The engine starts the account's shell, or $SHELL when Sumi itself was started from a terminal.
    private static let loginShellNames: Set<String> = {
        let account = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
        return Set([account, ProcessInfo.processInfo.environment["SHELL"]].compactMap { $0 }.map { ($0 as NSString).lastPathComponent })
    }()

    func signal(_ value: Int32) {
        guard let current = TerminalProcess(pid),
              current.startedSeconds == startedSeconds,
              current.startedMicroseconds == startedMicroseconds else { return }
        kill(pid, value)
    }

    static func directory(of pid: pid_t) -> URL? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    static func children(of pid: pid_t) -> [pid_t]? {
        // This wrapper returns a PID count, unlike proc_pidinfo's byte count.
        let count = proc_listchildpids(pid, nil, 0)
        guard count >= 0 else { return nil }
        var children = [pid_t](repeating: 0, count: max(32, Int(count) + 32))
        let capacity = Int32(children.count * MemoryLayout<pid_t>.size)
        let received = proc_listchildpids(pid, &children, capacity)
        guard received >= 0, received < children.count else { return nil }
        return children.prefix(Int(received)).filter { $0 > 0 }
    }

    /// Include background jobs and grandchildren, not only the foreground process group.
    static func descendants(of pid: pid_t) -> [TerminalProcess]? {
        var pending = [pid]
        var visited = Set<pid_t>()
        var result: [TerminalProcess] = []
        while let parent = pending.popLast() {
            guard visited.insert(parent).inserted else { continue }
            guard let children = children(of: parent) else { return nil }
            for child in children {
                if let process = TerminalProcess(child) {
                    result.append(process)
                    pending.append(child)
                }
            }
        }
        return result
    }
}

@MainActor
enum TerminalCloseConfirmation {
    static func alert(jobs: [String]) -> NSAlert? {
        guard !jobs.isEmpty else { return nil }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Close running terminal sessions?")
        alert.informativeText = L("These processes will be stopped:") + "\n\n" + jobs.joined(separator: "\n")
        alert.addButton(withTitle: L("Cancel"))
        let close = alert.addButton(withTitle: L("Close"))
        close.keyEquivalent = ""
        close.hasDestructiveAction = true
        return alert
    }
}
