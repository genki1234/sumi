import AppKit
import TerminalEngine

/// Program output passes through here on the terminal's reader thread, so that file paths show as
/// links that open in the editor.
private final class OutputLinker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.sumi.terminal.output", qos: .userInitiated)
    private let startDirectory: URL
    private let directoryLock = NSLock()
    private var reportedDirectory: URL?  // directoryLock also guards outputAt

    /// Guards the fields below, and keeps a held word in front of the output that follows it.
    private let lock = NSLock()
    private var linkifier = PathLinkifier()
    private var batch = 0
    private var closed = false
    private var previousScreen: String?
    private var outputAt = Date.distantPast

    init(directory: URL, previousScreen: String?) {
        startDirectory = directory
        self.previousScreen = previousScreen
    }

    func received(_ bytes: UnsafeBufferPointer<UInt8>, from output: TerminalOutput) {
        directoryLock.withLock { outputAt = Date() }
        lock.withLock {
            if let screen = previousScreen {
                previousScreen = nil
                output.display(Array("\u{1b}[2m\(screen)\u{1b}[0m\r\n\r\n".utf8))
            }
            let directories = searchDirectories(output)
            output.display(linkifier.process(Array(bytes)[...], holdTrailingWord: bytes.count >= 256) {
                Self.resolve($0, in: directories)
            })
            batch += 1
            guard linkifier.hasPendingWord else { return }
            queue.asyncAfter(deadline: .now() + 0.03) { [weak self, batch] in self?.flush(after: batch, to: output) }
        }
    }

    private func flush(after batch: Int, to output: TerminalOutput) {
        lock.withLock {
            guard !closed, batch == self.batch else { return }
            let directories = searchDirectories(output)
            output.display(linkifier.flush { Self.resolve($0, in: directories) })
        }
    }

    var lastOutput: Date { directoryLock.withLock { outputAt } }

    func reportDirectory(_ directory: URL) {
        directoryLock.withLock { reportedDirectory = directory }
    }

    /// Nothing is displayed from the queue after this returns, so the terminal can be freed.
    @MainActor
    func close() {
        // The lock's holder may be waiting for the main thread to empty the engine's mailbox.
        while !lock.try() {
            TerminalRuntime.shared?.tick()
            usleep(200)
        }
        closed = true
        lock.unlock()
    }

    private func searchDirectories(_ output: TerminalOutput) -> [URL] {
        var result: [URL] = []
        let reported = directoryLock.withLock { reportedDirectory }
        for url in [TerminalProcess.directory(of: output.foregroundPID), reported, startDirectory].compactMap({ $0 })
        where !result.contains(url) {
            result.append(url)
        }
        return result
    }

    private static func resolve(_ path: String, in directories: [URL]) -> URL? {
        let expanded = (path as NSString).expandingTildeInPath
        let candidates = expanded.hasPrefix("/") ? [URL(fileURLWithPath: expanded)] : directories.map { $0.appendingPathComponent(expanded) }
        for url in candidates where FileManager.default.fileExists(atPath: url.path) { return url.standardizedFileURL }
        return nil
    }
}

/// One shell session in the console. The shell is the user's login shell, started in the given folder.
@MainActor
final class TerminalSession {
    /// The terminal with its scroller.
    let view = NSView()
    let terminal: ConsoleTerminalView
    private let linker: OutputLinker
    private let startDirectory: URL
    private var terminationTask: Task<Void, Never>?
    private var snapshot: TerminalSnapshot?
    private var programStatus: SurfaceView.ProgramStatus?
    private(set) var lastInput = Date.distantPast
    private var hasUnsentInput = false
    private var outputSince: Date?
    private(set) var activity = TerminalActivity.shell
    var onTitleChange: ((String) -> Void)?
    var onExit: (() -> Void)?
    /// A path in the output was clicked. The URL fragment carries `line` or `line:column` when the output had one.
    var onOpenLink: ((URL) -> Void)?

    /// `command` is typed into the shell once it is ready; `previousScreen` is shown above its first prompt.
    init?(directory: URL, command: String? = nil, previousScreen: String? = nil) {
        guard let app = TerminalRuntime.shared?.app else { return nil }
        startDirectory = directory
        let linker = OutputLinker(directory: directory, previousScreen: previousScreen)
        self.linker = linker
        var options = SurfaceOptions(workingDirectory: directory.path, initialInput: command.map { $0 + "\n" })
        options.onOutput = { output, bytes in linker.received(bytes, from: output) }
        terminal = ConsoleTerminalView(app: app, options: options)
        guard terminal.surface != nil else { return nil }

        terminal.setAccessibilityElement(true)
        terminal.setAccessibilityRole(.textArea)
        terminal.setAccessibilityLabel(L("Terminal"))
        for subview in [terminal, SurfaceScroller(surface: terminal)] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
            NSLayoutConstraint.activate([
                subview.topAnchor.constraint(equalTo: view.topAnchor),
                subview.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                subview.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                subview.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
        terminal.onTitleChange = { [weak self] title in
            if !title.isEmpty { self?.onTitleChange?(title) }
        }
        terminal.onDirectoryChange = { path in
            linker.reportDirectory(URL(fileURLWithPath: path, isDirectory: true))
        }
        terminal.onExit = { [weak self] in self?.onExit?() }
        terminal.onOpenLink = { [weak self] link in self?.open(link) }
        terminal.onProgramStatus = { [weak self] status in self?.programStatus = status }
        terminal.onUserInput = { [weak self] in
            self?.lastInput = Date()
            self?.hasUnsentInput = true
        }
        terminal.onReturnKey = { [weak self] in self?.hasUnsentInput = false }
    }

    var isClosing: Bool { terminationTask != nil }

    private var device: UInt32? {
        var info = stat()
        guard let path = terminal.ttyPath, stat(path, &info) == 0 else { return nil }
        return UInt32(bitPattern: info.st_rdev)
    }

    private var shell: TerminalProcess? { device.flatMap(TerminalProcess.shell(on:)) }

    var currentDirectory: URL {
        TerminalProcess.directory(of: terminal.foregroundPID)
            ?? shell.flatMap { TerminalProcess.directory(of: $0.pid) } ?? startDirectory
    }

    /// Names of the running programs; nil when they cannot be listed.
    var runningJobs: [String]? {
        guard !isClosing, let shell else { return [] }
        guard let children = TerminalProcess.descendants(of: shell.pid) else { return nil }
        return Array(Set(((shell.isLoginShell ? [] : [shell]) + children).map(\.displayName))).sorted()
    }

    // MARK: What the tab is running

    var memory: UInt64 { snapshot?.memory ?? 0 }
    var agent: TerminalAgent? { snapshot?.agent }

    var snapshotRequest: TerminalSnapshot.Request? {
        guard !isClosing, let device else { return nil }
        return .init(device: device, title: terminal.title, titleReceivedAt: terminal.titleReceivedAt, conversation: agent?.conversation)
    }

    func update(_ new: TerminalSnapshot) {
        snapshot = new
        guard let agent = new.agent else {
            activity = new.hasOtherWork ? .command : .shell
            return
        }
        let status = programStatus.flatMap { $0.at >= agent.startedAt && $0.state != .clear ? $0.state : nil }
        let isWorking = agent.isWorking ?? status.map { $0 == .working } ?? isPrinting
        activity = isWorking ? .working : .waiting
    }

    /// Reads the state now, for a decision that cannot wait for the next regular update.
    func updateNow() {
        if let request = snapshotRequest, let new = TerminalSnapshot.take(request) { update(new) }
    }

    /// An agent that does not say what it is doing counts as working while its output goes on. The echo of
    /// typed keys and a single redraw do not count.
    private var isPrinting: Bool {
        let last = linker.lastOutput
        guard Date().timeIntervalSince(last) < 4, last.timeIntervalSince(lastInput) > 1 else {
            outputSince = nil
            return false
        }
        let since = outputSince ?? last
        outputSince = since
        return last.timeIntervalSince(since) >= 2
    }

    /// The agent has finished, nothing it started is running, and the same conversation can be opened again.
    var canSleepSafely: Bool {
        guard let agent, agent.resumeCommand != nil, snapshot?.hasOtherWork == false, !hasUnsentInput else { return false }
        let status = programStatus.flatMap { $0.at >= max(agent.startedAt, lastInput) ? $0.state : nil }
        return agent.isIdle || (agent.kind == .codex && (status == .idle || status == .done))
    }

    /// The last lines as plain text, without the control characters that would act on the terminal again.
    var screen: String {
        terminal.screenText(rows: 100).split(separator: "\n", omittingEmptySubsequences: false).map { line in
            String(String.UnicodeScalarView(line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        }.joined(separator: "\r\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func terminate() -> Task<Void, Never> {
        if let terminationTask { return terminationTask }
        let root = shell
        let children = root.flatMap { TerminalProcess.descendants(of: $0.pid) } ?? []
        // Retain process identities after the shell exits so orphaned background jobs
        // are also stopped. Escalation is limited to the identities approved for close.
        let task = Task {
            try? await Task.sleep(for: .milliseconds(600))
            children.reversed().forEach { $0.signal(SIGTERM) }
            root?.signal(SIGTERM)
            try? await Task.sleep(for: .milliseconds(600))
            children.reversed().forEach { $0.signal(SIGKILL) }
            root?.signal(SIGKILL)
        }
        terminationTask = task
        children.reversed().forEach { $0.signal(SIGHUP) }
        root?.signal(SIGHUP)
        linker.close()
        terminal.close()
        return task
    }

    /// Links come from OSC 8 (file paths Sumi marked, or the program's own) or from an address in the text.
    private func open(_ link: String) {
        if let url = URL(string: link), url.scheme != nil {
            if url.isFileURL { onOpenLink?(url) } else { NSWorkspace.shared.open(url) }
            return
        }
        let path = (link as NSString).expandingTildeInPath
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : currentDirectory.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: url.path) { onOpenLink?(url) }
    }

    func applyLocalization() { terminal.setAccessibilityLabel(L("Terminal")) }
}

/// Native input, paste and focus stay on the terminal view; search UI belongs to Sumi.
final class ConsoleTerminalView: SurfaceView {
    var onFindAction: ((NSTextFinder.Action) -> Void)?
    var onExit: (() -> Void)?
    var onOpenLink: ((String) -> Void)?

    private static let windowChanges = [
        NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
    ]

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for name in Self.windowChanges {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: name, object: window)
            }
        }
        visibilityChanged()
    }

    override func viewDidHide() {
        super.viewDidHide()
        visibilityChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityChanged()
    }

    /// A terminal nobody can see stops drawing and frees its GPU memory; its programs keep running.
    @objc private func visibilityChanged() {
        let shown = window != nil && !isHiddenOrHasHiddenAncestor
        let visible = shown && window?.isMiniaturized == false && window?.occlusionState.contains(.visible) == true
        if occlusionVisible != visible { setOcclusion(visible: visible, inWindow: shown && !visible) }
        focusDidChange(visible && windowIsKey && window?.firstResponder === self)
    }

    override func performTextFinderAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let action = NSTextFinder.Action(rawValue: item.tag) else { return }
        onFindAction?(action)
    }
}
