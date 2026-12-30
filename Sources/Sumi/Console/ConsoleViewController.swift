import AppKit

/// Console panel: terminal tabs.
/// It sits at the bottom by default and can be swapped with the Project view to the left side.
final class ConsoleViewController: NSViewController {
    let directory: URL
    private var tabs: [TerminalTab] = []
    private var selectedIndex = -1
    private var tabCounter = 0
    private var monitor: Task<Void, Never>?
    private var savedConversations: [String?] = []
    private let tabStrip = NSStackView()
    private let container = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var closingTasks: [Task<Void, Never>] = []
    private var closeConfirmationPending = false
    private let searchField = NSSearchField()
    private let searchBar = NSStackView()
    private var searchButtons: [NSButton] = []
    private var headerButtons: [NSButton] = []
    /// No tab is running any more: the last one was closed, ended (e.g. `exit`) or put to sleep. The window hides the console.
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

    private var currentTab: TerminalTab? { tabs.indices.contains(selectedIndex) ? tabs[selectedIndex] : nil }
    var currentSession: TerminalSession? { currentTab?.session }

    /// True when keyboard focus is inside the console (⌘W / tab switching then act on terminal tabs).
    var isFocused: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: view)
    }

    /// Called when the console becomes visible: wakes the selected tab, or opens a first one.
    func ensureSession() {
        if tabs.isEmpty { newSession(in: directory) } else if currentSession == nil { select(selectedIndex) }
    }

    func newSession(in directory: URL) { addTab(.init(directory: directory)); select(tabs.count - 1) }

    private func addTab(_ saved: TerminalTab.Saved) {
        tabCounter += 1
        let tab = TerminalTab(number: tabCounter, saved: saved)
        tab.onTitleChange = { [weak self] in self?.updateTabs() }
        tabs.append(tab)
    }

    /// Tabs of the last time this project was open. They stay asleep until they are selected.
    func restore(_ saved: SavedTabs) {
        saved.tabs.forEach(addTab)
        selectedIndex = min(max(saved.selected, 0), tabs.count - 1)
    }

    struct SavedTabs: Codable {
        var tabs: [TerminalTab.Saved] = []
        var selected = 0
    }

    func save() -> SavedTabs { SavedTabs(tabs: tabs.map { $0.save() }, selected: max(selectedIndex, 0)) }

    private func wake(_ tab: TerminalTab) -> TerminalSession? {
        if let session = tab.session { return session }
        guard let session = tab.wake(fallback: directory) else { return nil }
        session.terminal.onFindAction = { [weak self] action in self?.performFindAction(action) }
        session.onOpenLink = { [weak self] url in self?.onOpenLink?(url) }
        session.onExit = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.close(tab)
        }
        startMonitor()
        return session
    }

    func select(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        _ = view
        currentSession?.view.removeFromSuperview()
        selectedIndex = index
        guard let terminal = wake(tabs[index])?.view else { return updateTabs() }
        terminal.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            terminal.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        updateTabs()
        if !searchBar.isHidden { searchChanged() }
        focus()
    }

    func selectNext() {
        guard !tabs.isEmpty else { return }
        select((selectedIndex + 1) % tabs.count)
    }

    func selectPrevious() {
        guard !tabs.isEmpty else { return }
        select((selectedIndex - 1 + tabs.count) % tabs.count)
    }

    func focus() {
        guard let terminal = currentSession?.terminal else { return }
        view.window?.makeFirstResponder(terminal)
    }

    var runningJobs: [String] { tabs.flatMap(\.runningJobs) }
    var hasPendingCloseConfirmation: Bool { closeConfirmationPending }

    func closeCurrentSession() {
        if let tab = currentTab { requestClose(tab) }
    }

    private func requestClose(_ tab: TerminalTab) { confirm(stopping: tab.runningJobs) { [weak self] in self?.close(tab) } }

    /// Asks first when the programs in `jobs` are going to be stopped.
    private func confirm(stopping jobs: [String], then action: @escaping () -> Void) {
        guard !closeConfirmationPending else { return }
        guard let alert = TerminalCloseConfirmation.alert(jobs: jobs), let window = view.window else { return action() }
        closeConfirmationPending = true
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.closeConfirmationPending = false
            if response == .alertSecondButtonReturn { action() }
        }
    }

    private func close(_ tab: TerminalTab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        if let session = tab.session {
            closingTasks.append(session.terminate())
            session.view.removeFromSuperview()
        }
        tabs.remove(at: index)
        if index == selectedIndex {
            selectNearestAwake(to: index)
        } else {
            if index < selectedIndex { selectedIndex -= 1 }
            updateTabs()
        }
    }

    /// The selected tab has been closed or put to sleep. Another one is not woken just to be shown.
    private func selectNearestAwake(to index: Int) {
        let awake = tabs.indices.filter { tabs[$0].session != nil }
        if let nearest = awake.min(by: { abs($0 - index) < abs($1 - index) }) {
            selectedIndex = -1
            select(nearest)
        } else {
            selectedIndex = min(index, tabs.count - 1)
            updateTabs()
            onAllSessionsClosed?()
        }
    }

    func terminateAll() { closingTasks.append(contentsOf: tabs.compactMap { $0.session?.terminate() }) }

    func terminateAllAndWait() async {
        let tasks = closingTasks + tabs.compactMap { $0.session?.terminate() }
        for task in tasks { await task.value }
    }

    // MARK: Sleep

    /// An agent that has finished, and whose conversation opens again later, is stopped without asking.
    private func requestSleep(_ tab: TerminalTab) {
        tab.session?.updateNow()
        confirm(stopping: tab.session?.canSleepSafely == true ? [] : tab.runningJobs) { [weak self] in self?.sleep([tab]) }
    }

    private var idleAgentTabs: [TerminalTab] {
        tabs.enumerated().filter { $0.offset != selectedIndex && $0.element.session?.canSleepSafely == true }.map(\.element)
    }
    var hasIdleAgents: Bool { !idleAgentTabs.isEmpty }

    /// Every tab but the selected one in which an agent has nothing left to do.
    @objc func sleepIdleAgents() {
        tabs.forEach { $0.session?.updateNow() }
        sleep(idleAgentTabs)
    }

    private func sleep(_ sleeping: [TerminalTab]) {
        for tab in sleeping {
            tab.session?.view.removeFromSuperview()
            if let task = tab.sleep() { closingTasks.append(task) }
        }
        if currentTab?.session == nil { selectNearestAwake(to: selectedIndex) } else { updateTabs() }
    }

    /// Keeps the state and memory shown on the tabs up to date while they can be seen.
    private func startMonitor() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while await self?.refresh() == true { try? await Task.sleep(for: .seconds(3)) }
        }
    }

    private func refresh() async -> Bool {
        // Saved as they change, so that a crash does not lose them. Closing the project saves everything.
        let conversations = tabs.map { $0.session?.agent?.conversation }
        if conversations != savedConversations {
            savedConversations = conversations
            Preferences.saveTerminals(for: directory, save())
        }
        let running = tabs.compactMap(\.session)
        guard !running.isEmpty else {
            monitor = nil
            return false
        }
        guard !view.isHiddenOrHasHiddenAncestor, view.window?.occlusionState.contains(.visible) == true else { return true }
        let requests = running.map(\.snapshotRequest)
        let snapshots = await Task.detached(priority: .utility) { requests.map { $0.flatMap(TerminalSnapshot.take) } }.value
        for (session, snapshot) in zip(running, snapshots) {
            if let snapshot, !session.isClosing { session.update(snapshot) }
        }
        updateTabs()
        return true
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
        tabs.forEach { $0.session?.applyLocalization() }
        updateTabs()
    }

    /// Tab buttons are reused, so that an update does not interrupt a click on one of them.
    private func updateTabs() {
        for extra in tabStrip.arrangedSubviews.dropFirst(tabs.count) { extra.removeFromSuperview() }
        while tabStrip.arrangedSubviews.count < tabs.count { tabStrip.addArrangedSubview(ConsoleTabButton()) }
        for (index, tab) in tabs.enumerated() {
            guard let button = tabStrip.arrangedSubviews[index] as? ConsoleTabButton else { continue }
            button.show(tab, selected: index == selectedIndex)
            button.onSelect = { [weak self] in self?.select(index) }
            button.onClose = { [weak self, weak tab] in tab.map { self?.requestClose($0) } }
            button.onSleep = { [weak self, weak tab] in tab.map { self?.requestSleep($0) } }
            button.onSleepIdle = { [weak self] in self?.sleepIdleAgents() }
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
    var onSleep: (() -> Void)?
    var onSleepIdle: (() -> Void)?
    private var isSelected = false
    private var isAsleep = false
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let memory = NSTextField(labelWithString: "")
    private let close = NSButton()

    init() {
        super.init(frame: .zero)
        icon.symbolConfiguration = .init(pointSize: 9, weight: .regular)
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        memory.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        memory.textColor = .tertiaryLabelColor
        close.isBordered = false
        close.contentTintColor = .tertiaryLabelColor
        close.target = self
        close.action = #selector(closeClicked)
        let row = NSStackView(views: [icon, label, memory, close])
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

    func show(_ tab: TerminalTab, selected: Bool) {
        if isSelected != selected { needsDisplay = true }
        isSelected = selected
        let activity = tab.activity
        isAsleep = activity == .asleep
        label.stringValue = tab.title
        label.textColor = selected ? .labelColor : isAsleep ? .tertiaryLabelColor : .secondaryLabelColor
        icon.isHidden = activity.symbol == nil
        if let symbol = activity.symbol {
            icon.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: activity.label)
            icon.contentTintColor = symbol.color
        }
        let bytes = activity == .shell ? 0 : tab.session?.memory ?? 0
        memory.isHidden = bytes == 0
        memory.stringValue = Self.format(bytes)
        toolTip = [tab.title, activity.label].compactMap { $0 }.joined(separator: "\n")
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: L("Close Tab"))?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
    }

    /// Whole megabytes below a gigabyte, so that the tabs do not keep changing their width.
    private static func format(_ bytes: UInt64) -> String {
        let megabyte: UInt64 = 1 << 20
        let rounded = bytes < 1 << 30 ? max(1, bytes / megabyte) * megabyte : bytes
        return ByteCountFormatter.string(fromByteCount: Int64(rounded), countStyle: .memory)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.userInterfaceLayoutDirection = AppLocalization.isRightToLeft ? .rightToLeft : .leftToRight
        if !isAsleep { menu.addItem(withTitle: L("Sleep Tab"), action: #selector(sleepClicked), keyEquivalent: "") }
        menu.addItem(withTitle: L("Sleep Idle AI Tabs"), action: #selector(sleepIdleClicked), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Close Tab"), action: #selector(closeClicked), keyEquivalent: "")
        menu.items.forEach { $0.target = self }
        return menu
    }

    override func updateLayer() {
        layer?.backgroundColor = isSelected ? Theme.tabHover.cgColor : NSColor.clear.cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    override func mouseDown(with event: NSEvent) { onSelect?() }
    @objc private func closeClicked() { onClose?() }
    @objc private func sleepClicked() { onSleep?() }
    @objc private func sleepIdleClicked() { onSleepIdle?() }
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
