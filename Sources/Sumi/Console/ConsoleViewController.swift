import AppKit

/// Console panel: terminal tabs.
/// It sits at the bottom by default and can be swapped with the Project view to the left side.
final class ConsoleViewController: NSViewController {
    let directory: URL
    private var sessions: [TerminalSession] = []
    private var selectedIndex = -1
    private var sessionCounter = 0
    private let tabStrip = NSStackView()
    private let container = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var closingTasks: [Task<Void, Never>] = []
    private var closeConfirmationPending = false
    private let searchField = NSSearchField()
    private let searchBar = NSStackView()
    private var searchButtons: [NSButton] = []
    private var headerButtons: [NSButton] = []
    /// The last session ended (e.g. `exit`); the window hides the console.
    var onAllSessionsClosed: (() -> Void)?
    var onSwap: (() -> Void)?
    var onToggleMaximize: (() -> Void)?
    var onHide: (() -> Void)?
    var onOpenLink: ((URL) -> Void)?

    init(directory: URL) {
        self.directory = directory
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = AppearanceObservingView()
        root.onAppearanceChange = { [weak root] in root.map { TerminalRuntime.applySettings(for: $0.effectiveAppearance) } }

        let title = titleLabel
        title.stringValue = L("Terminal")
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor
        tabStrip.orientation = .horizontal
        tabStrip.spacing = 2
        let add = Self.iconButton("plus", L("New Terminal Tab"), target: self, action: #selector(newTabClicked))
        let swap = Self.iconButton("rectangle.2.swap", L("Swap Terminal and Project"), target: self, action: #selector(swapClicked))
        let maximize = Self.iconButton("arrow.up.left.and.arrow.down.right", L("Maximize Terminal"), target: self, action: #selector(maximizeClicked))
        let hide = Self.iconButton("minus", L("Hide Terminal"), target: self, action: #selector(hideClicked))
        headerButtons = [add, swap, maximize, hide]
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [title, tabStrip, add, spacer, swap, maximize, hide])
        header.orientation = .horizontal
        header.spacing = 8
        header.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8)

        searchField.placeholderString = L("Find…")
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.delegate = self
        let previous = Self.iconButton("chevron.up", L("Find Previous"), target: self, action: #selector(findPrevious))
        let next = Self.iconButton("chevron.down", L("Find Next"), target: self, action: #selector(findNext))
        let closeSearch = Self.iconButton("xmark", L("Close"), target: self, action: #selector(hideSearch))
        searchButtons = [previous, next, closeSearch]
        searchBar.orientation = .horizontal
        searchBar.spacing = 6
        searchBar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        [searchField, previous, next, closeSearch].forEach { searchBar.addArrangedSubview($0) }
        searchBar.isHidden = true
        let body = NSStackView(views: [searchBar, container])
        body.orientation = .vertical
        body.alignment = .width
        body.spacing = 0

        let separator = NSBox()
        separator.boxType = .separator
        for view in [header, separator, body] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 30),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.topAnchor.constraint(equalTo: separator.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
        view = root
        applyLocalization()
    }

    private static func iconButton(_ symbol: String, _ tip: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: target, action: action)
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tip
        return button
    }

    var hasSessions: Bool { !sessions.isEmpty }

    var currentSession: TerminalSession? {
        sessions.indices.contains(selectedIndex) ? sessions[selectedIndex] : nil
    }

    /// True when keyboard focus is inside the console (⌘W / tab switching then act on terminal tabs).
    var isFocused: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: view)
    }

    func ensureSession() {
        if sessions.isEmpty { newSession(in: directory) }
    }

    func newSession(in directory: URL) {
        _ = view
        sessionCounter += 1
        let title = sessionCounter == 1 ? L("Local") : L("Local (%ld)", sessionCounter)
        guard let session = TerminalSession(title: title, directory: directory) else { return }
        session.number = sessionCounter
        session.terminal.onFindAction = { [weak self] action in self?.performFindAction(action) }
        session.onTitleChange = { [weak self] in self?.rebuildTabs() }
        session.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
        session.onExit = { [weak self, weak session] in
            guard let self, let session else { return }
            self.close(session)
        }
        sessions.append(session)
        select(sessions.count - 1)
    }

    func select(_ index: Int) {
        guard sessions.indices.contains(index) else { return }
        currentSession?.view.removeFromSuperview()
        selectedIndex = index
        let terminal = sessions[index].view
        terminal.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            terminal.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        rebuildTabs()
        if !searchBar.isHidden { searchChanged() }
        focus()
    }

    func selectNext() {
        guard !sessions.isEmpty else { return }
        select((selectedIndex + 1) % sessions.count)
    }

    func selectPrevious() {
        guard !sessions.isEmpty else { return }
        select((selectedIndex - 1 + sessions.count) % sessions.count)
    }

    func focus() {
        guard let terminal = currentSession?.terminal else { return }
        view.window?.makeFirstResponder(terminal)
    }

    var runningJobs: [String] { sessions.flatMap(\.runningJobs) }
    var hasPendingCloseConfirmation: Bool { closeConfirmationPending }

    func closeCurrentSession() {
        guard let session = currentSession else { return }
        requestClose(session)
    }

    private func requestClose(_ session: TerminalSession) {
        guard !session.isClosing, !closeConfirmationPending else { return }
        guard let alert = TerminalCloseConfirmation.alert(jobs: session.runningJobs), let window = view.window else {
            close(session)
            return
        }
        closeConfirmationPending = true
        alert.beginSheetModal(for: window) { [weak self, weak session] response in
            guard let self else { return }
            self.closeConfirmationPending = false
            if response == .alertSecondButtonReturn, let session { self.close(session) }
        }
    }

    private func close(_ session: TerminalSession) {
        guard !session.isClosing else { return }
        closingTasks.append(session.terminate())
        remove(session)
    }

    func terminateAll() { closingTasks.append(contentsOf: sessions.map { $0.terminate() }) }

    func terminateAllAndWait() async {
        let tasks = closingTasks + sessions.map { $0.terminate() }
        for task in tasks { await task.value }
    }

    func performFindAction(_ action: NSTextFinder.Action) {
        switch action {
        case .showFindInterface:
            searchBar.isHidden = false
            view.window?.makeFirstResponder(searchField)
        case .nextMatch: findNext()
        case .previousMatch: findPrevious()
        case .hideFindInterface: hideSearch()
        case .setSearchString:
            if let selected = currentSession?.terminal.selectedText { searchField.stringValue = selected }
            searchChanged()
        default: break
        }
    }

    @objc private func searchChanged() {
        currentSession?.terminal.performBindingAction("search:" + searchField.stringValue)
    }
    // The engine counts matches from the newest line up: its "next" match is the one above.
    @objc private func findNext() { currentSession?.terminal.performBindingAction("navigate_search:previous") }
    @objc private func findPrevious() { currentSession?.terminal.performBindingAction("navigate_search:next") }
    @objc private func hideSearch() {
        searchBar.isHidden = true
        currentSession?.terminal.performBindingAction("end_search")
        focus()
    }

    func applyFontSize() {
        if isViewLoaded { TerminalRuntime.applySettings(for: view.effectiveAppearance) }
    }

    func applyLocalization() {
        guard isViewLoaded else { return }
        titleLabel.stringValue = L("Terminal")
        searchField.placeholderString = L("Find…")
        searchField.userInterfaceLayoutDirection = AppLocalization.isRightToLeft ? .rightToLeft : .leftToRight
        for (button, tip) in zip(searchButtons, [L("Find Previous"), L("Find Next"), L("Close")]) {
            button.toolTip = tip
            button.setAccessibilityLabel(tip)
        }
        titleLabel.userInterfaceLayoutDirection = AppLocalization.isRightToLeft ? .rightToLeft : .leftToRight
        let tips = [L("New Terminal Tab"), L("Swap Terminal and Project"), L("Maximize Terminal"), L("Hide Terminal")]
        for (button, tip) in zip(headerButtons, tips) {
            button.toolTip = tip
            button.setAccessibilityLabel(tip)
        }
        sessions.forEach { $0.applyLocalization() }
        rebuildTabs()
    }

    private func remove(_ session: TerminalSession) {
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        let wasSelected = index == selectedIndex
        session.view.removeFromSuperview()
        sessions.remove(at: index)
        if sessions.isEmpty {
            selectedIndex = -1
            rebuildTabs()
            onAllSessionsClosed?()
        } else if wasSelected {
            selectedIndex = -1
            select(min(index, sessions.count - 1))
        } else {
            if index < selectedIndex { selectedIndex -= 1 }
            rebuildTabs()
        }
    }

    private func rebuildTabs() {
        tabStrip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, session) in sessions.enumerated() {
            let tab = ConsoleTabButton(title: session.title, selected: index == selectedIndex)
            tab.onSelect = { [weak self] in self?.select(index) }
            tab.onClose = { [weak self, weak session] in
                guard let self, let session else { return }
                self.requestClose(session)
            }
            tabStrip.addArrangedSubview(tab)
        }
    }

    @objc private func newTabClicked() { newSession(in: currentSession?.currentDirectory ?? directory) }
    @objc private func swapClicked() { onSwap?() }
    @objc private func maximizeClicked() { onToggleMaximize?() }
    @objc private func hideClicked() { onHide?() }
}

/// Re-applies terminal colors when the system switches between light and dark.
private final class AppearanceObservingView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

private final class ConsoleTabButton: NSView {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    private let isSelected: Bool

    init(title: String, selected: Bool) {
        isSelected = selected
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.textColor = selected ? .labelColor : .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: L("Close Tab"))?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold)) ?? NSImage(), target: nil, action: nil)
        close.isBordered = false
        close.contentTintColor = .tertiaryLabelColor
        close.target = self
        close.action = #selector(closeClicked)
        let row = NSStackView(views: [label, close])
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        wantsLayer = true
        layer?.cornerRadius = 5
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        layer?.backgroundColor = isSelected ? Theme.tabHover.cgColor : NSColor.clear.cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    override func mouseDown(with event: NSEvent) { onSelect?() }
    @objc private func closeClicked() { onClose?() }
}

extension ConsoleViewController: NSSearchFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { hideSearch(); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { findPrevious() } else { findNext() }
            return true
        }
        return false
    }
}
