import AppKit

enum TerminalActivity {
    /// A shell at its prompt.
    case shell
    /// A program that is not an AI agent.
    case command
    /// An AI agent, busy or waiting for the user.
    case working, waiting
    case asleep

    @MainActor
    var label: String? {
        switch self {
        case .shell: nil
        case .command: L("Running a Command")
        case .working: L("Working")
        case .waiting: L("Waiting for Input")
        case .asleep: L("Asleep")
        }
    }

    var symbol: (name: String, color: NSColor)? {
        switch self {
        case .shell: nil
        case .command: ("play.fill", .systemGreen)
        case .working: ("circle.dotted.circle", .systemGreen)
        case .waiting: ("keyboard", .secondaryLabelColor)
        case .asleep: ("moon.fill", .secondaryLabelColor)
        }
    }
}

/// A tab of the terminal panel. Asleep, it runs nothing and uses no memory: it keeps the folder and either the
/// AI conversation or the last screen, and starts again from them. Tabs of a reopened project begin asleep.
@MainActor
final class TerminalTab {
    struct Saved: Codable, Equatable {
        var title: String?
        var directory: URL
        /// Typed into the shell to open the AI conversation again.
        var command: String?
        var screen: String?
    }

    /// The title set by the shell or program; until then the tab is called by its number.
    private var programTitle: String?
    private let number: Int
    private var saved: Saved
    private(set) var session: TerminalSession?
    private var wokenAt = Date.distantPast
    var onTitleChange: (() -> Void)?

    init(number: Int, saved: Saved) {
        self.number = number
        self.saved = saved
        programTitle = saved.title
    }

    var title: String { programTitle ?? (number == 1 ? L("Local") : L("Local (%ld)", number)) }
    var activity: TerminalActivity { session?.activity ?? .asleep }

    /// Running programs, named for the question before they are stopped.
    var runningJobs: [String] {
        guard let session else { return [] }
        return session.runningJobs.map { $0.map { title + ": " + $0 } } ?? [title]
    }

    /// Starts the shell, and the conversation that was open. `fallback` stands in for a deleted folder.
    func wake(fallback: URL) -> TerminalSession? {
        guard session == nil else { return session }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: saved.directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
        // A conversation can only be opened in its own folder.
        let command = exists ? saved.command.map(TerminalAgent.startable) : nil
        session = TerminalSession(directory: exists ? saved.directory : fallback, command: command, previousScreen: saved.screen)
        session?.onTitleChange = { [weak self] title in
            self?.programTitle = title
            self?.onTitleChange?()
        }
        wokenAt = Date()
        return session
    }

    /// What it takes to start this tab again later.
    func save() -> Saved {
        guard let session, !session.isClosing else { return saved }
        session.updateNow()
        let agent = session.agent
        // The shell may not have started the agent yet.
        if agent == nil, saved.command != nil, Date().timeIntervalSince(wokenAt) < 15 { return saved }
        let command = agent?.resumeCommand
        // The agent shows the conversation itself. A shell nobody typed into has only added another greeting.
        let screen = command != nil ? nil : session.lastInput == .distantPast ? saved.screen : session.screen
        saved = Saved(title: programTitle, directory: agent?.directory ?? session.currentDirectory, command: command, screen: screen)
        return saved
    }

    func sleep() -> Task<Void, Never>? {
        guard let session else { return nil }
        _ = save()
        self.session = nil
        return session.terminate()
    }
}
