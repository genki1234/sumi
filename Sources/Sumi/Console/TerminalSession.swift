import AppKit
import TerminalEngine

/// Program output passes through here on the terminal's reader thread, so that file paths show as
/// links that open in the editor.
private final class OutputLinker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.sumi.terminal.output", qos: .userInitiated)
    private let startDirectory: URL
    private let directoryLock = NSLock()
    private var reportedDirectory: URL?

    /// Guards the fields below, and keeps a held word in front of the output that follows it.
    private let lock = NSLock()
    private var linkifier = PathLinkifier()
    private var batch = 0
    private var closed = false

    init(directory: URL) { startDirectory = directory }

    func received(_ bytes: UnsafeBufferPointer<UInt8>, from output: TerminalOutput) {
        lock.withLock {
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
    private(set) var title: String
    private var hasShellTitle = false
    var number = 1
    var onTitleChange: (() -> Void)?
    var onExit: (() -> Void)?
    /// A path in the output was clicked. The URL fragment carries `line` or `line:column` when the output had one.
    var onOpenLink: ((URL) -> Void)?

    init?(title: String, directory: URL) {
        guard let app = TerminalRuntime.shared?.app else { return nil }
        self.title = title
        startDirectory = directory
        let linker = OutputLinker(directory: directory)
        self.linker = linker
        var options = SurfaceOptions(workingDirectory: directory.path)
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
            guard let self, !title.isEmpty else { return }
            self.title = title
            self.hasShellTitle = true
            self.onTitleChange?()
        }
        terminal.onDirectoryChange = { path in
            linker.reportDirectory(URL(fileURLWithPath: path, isDirectory: true))
        }
        terminal.onExit = { [weak self] in self?.onExit?() }
        terminal.onOpenLink = { [weak self] link in self?.open(link) }
    }

    var isClosing: Bool { terminationTask != nil }

    /// The engine starts the shell through login(1), which runs as root and cannot be inspected. The shell
    /// is the process below one of Sumi's children that has this session's terminal device.
    private var shell: TerminalProcess? {
        var device = stat()
        guard let path = terminal.ttyPath, stat(path, &device) == 0 else { return nil }
        for child in TerminalProcess.children(of: getpid()) ?? [] {
            for pid in [child] + (TerminalProcess.children(of: child) ?? []) {
                if let process = TerminalProcess(pid), process.terminal == UInt32(bitPattern: device.st_rdev) { return process }
            }
        }
        return nil
    }

    var currentDirectory: URL {
        TerminalProcess.directory(of: terminal.foregroundPID)
            ?? shell.flatMap { TerminalProcess.directory(of: $0.pid) } ?? startDirectory
    }

    var runningJobs: [String] {
        guard !isClosing, let shell else { return [] }
        guard let children = TerminalProcess.descendants(of: shell.pid) else { return [title] }
        var names = children.map(\.name)
        // `exec command` replaces the login shell without adding a child PID.
        if !Self.loginShellNames.contains(shell.name) { names.append(shell.name) }
        return Array(Set(names)).sorted().map { title + ": " + $0 }
    }

    /// The engine starts the account's shell, or $SHELL when Sumi itself was started from a terminal.
    private static let loginShellNames: Set<String> = {
        let account = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
        return Set([account, ProcessInfo.processInfo.environment["SHELL"]].compactMap { $0 }.map { ($0 as NSString).lastPathComponent })
    }()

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

    func applyLocalization() {
        terminal.setAccessibilityLabel(L("Terminal"))
        if !hasShellTitle { title = number == 1 ? L("Local") : L("Local (%ld)", number) }
    }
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
