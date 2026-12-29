// Adapted from Ghostty (https://github.com/ghostty-org/ghostty) at commit ff23824:
//   macos/Sources/Ghostty/Ghostty.App.swift (runtime callbacks, clipboard, actions)
//   macos/Sources/Helpers/Extensions/NSPasteboard+Extension.swift (ghostty(_:))
// Trimmed to what Sumi's terminal needs.
// Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors. MIT License.
// See THIRD_PARTY_NOTICES.md.

import AppKit
import GhosttyKit
import UniformTypeIdentifiers

/// Owns the `ghostty_app_t` and implements the libghostty runtime callbacks.
public final class GhosttyRuntime {
    public private(set) var app: ghostty_app_t?
    public private(set) var config: ghostty_config_t?

    /// Called when a surface asks to be closed (e.g. the shell exited).
    /// lmux: second argument is libghostty's `processAlive` (true = closing would kill a process).
    public var onCloseSurface: (@MainActor (SurfaceView, Bool) -> Void)?

    /// A link was clicked: an OSC 8 link's address, or a URL or path found in the text.
    public var onOpenLink: (@MainActor (SurfaceView, String) -> Void)?

    private var appearanceObserver: NSKeyValueObservation?

    /// Terminal background of the app-level (theme-resolved) config. New
    /// surfaces start with this; per-surface changes arrive via CONFIG_CHANGE.
    public internal(set) var background: NSColor?

    static func background(of cfg: ghostty_config_t) -> NSColor? {
        var c = ghostty_config_color_s()
        let key = "background"
        guard ghostty_config_get(cfg, &c, key, UInt(key.lengthOfBytes(using: .utf8))) else { return nil }
        return NSColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }

    static func from(_ app: ghostty_app_t) -> GhosttyRuntime? { runtime(app) }

    /// Starts libghostty. `configuration` holds its settings as `key = value` lines; no configuration
    /// file of the user is read, because Sumi's own settings decide the colors, font size and keys.
    public init?(configuration: [String]) {
        guard Self.initialized, let config = Self.makeConfig(configuration) else { return nil }
        self.config = config

        var runtime_cfg = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: { userdata in GhosttyRuntime.wakeup(userdata) },
            action_cb: { app, target, action in GhosttyRuntime.action(app!, target: target, action: action) },
            read_clipboard_cb: { userdata, loc, state, mimes, mimesLen, list in
                GhosttyRuntime.readClipboard(userdata, location: loc, state: state,
                                             mimes: mimes, mimesLen: mimesLen, list: list) },
            confirm_read_clipboard_cb: { userdata, confirm, state, request in
                GhosttyRuntime.confirmReadClipboard(userdata, confirm: confirm, state: state, request: request) },
            write_clipboard_cb: { userdata, loc, content, len, confirm in
                GhosttyRuntime.writeClipboard(userdata, location: loc, content: content, len: len, confirm: confirm) },
            close_surface_cb: { userdata, processAlive in
                GhosttyRuntime.closeSurface(userdata, processAlive: processAlive) }
        )

        guard let app = ghostty_app_new(&runtime_cfg, config) else {
            NSLog("lmux: ghostty_app_new failed")
            return nil
        }
        self.app = app
        self.background = Self.background(of: config)
        ghostty_app_set_focus(app, NSApp.isActive)

        // Report the app appearance so `theme = light:X,dark:Y` resolves.
        appearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.new, .initial]) { [weak self] app, _ in
            guard let ghostty = self?.app else { return }
            let dark = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ghostty_app_set_color_scheme(ghostty, dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
        }

        let center = NotificationCenter.default
        center.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            if let app = self?.app { ghostty_app_keyboard_changed(app) }
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                           object: nil, queue: .main) { [weak self] _ in
            if let app = self?.app { ghostty_app_set_focus(app, true) }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification,
                           object: nil, queue: .main) { [weak self] _ in
            if let app = self?.app { ghostty_app_set_focus(app, false) }
        }
    }

    /// Applies new settings to the app and every surface.
    public func update(configuration: [String]) {
        guard let app, let fresh = Self.makeConfig(configuration) else { return }
        if let old = config { ghostty_config_free(old) }
        config = fresh
        ghostty_app_update_config(app, fresh)
        background = Self.background(of: fresh)
    }

    private static let initialized = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS

    private static func makeConfig(_ lines: [String]) -> ghostty_config_t? {
        guard let config = ghostty_config_new() else { return nil }
        // libghostty reads settings from files only.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Sumi-terminal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        do { try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8) }
        catch { NSLog("Terminal settings could not be written: %@", error.localizedDescription) }
        ghostty_config_load_file(config, file.path)
        ghostty_config_finalize(config)
        for index in 0..<ghostty_config_diagnostics_count(config) {
            NSLog("Terminal setting: %@", String(cString: ghostty_config_get_diagnostic(config, UInt32(index)).message))
        }
        return config
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let app { ghostty_app_free(app) }
        if let config { ghostty_config_free(config) }
    }

    public func tick() {
        guard let app else { return }
        ghostty_app_tick(app)
    }

    // MARK: Callbacks

    static func wakeup(_ userdata: UnsafeMutableRawPointer?) {
        let state = Unmanaged<GhosttyRuntime>.fromOpaque(userdata!).takeUnretainedValue()
        // Wakeup can be called from any thread so we schedule the tick on main.
        DispatchQueue.main.async { state.tick() }
    }

    private static func runtime(_ app: ghostty_app_t) -> GhosttyRuntime? {
        guard let ud = ghostty_app_userdata(app) else { return nil }
        return Unmanaged<GhosttyRuntime>.fromOpaque(ud).takeUnretainedValue()
    }

    private static func surfaceUserdata(from userdata: UnsafeMutableRawPointer?) -> SurfaceView {
        Unmanaged<SurfaceView>.fromOpaque(userdata!).takeUnretainedValue()
    }

    private static func surfaceView(from surface: ghostty_surface_t) -> SurfaceView? {
        guard let ud = ghostty_surface_userdata(surface) else { return nil }
        return Unmanaged<SurfaceView>.fromOpaque(ud).takeUnretainedValue()
    }

    static func closeSurface(_ userdata: UnsafeMutableRawPointer?, processAlive: Bool) {
        let view = surfaceUserdata(from: userdata)
        DispatchQueue.main.async {
            guard let surface = view.surface, let app = ghostty_surface_app(surface),
                  let rt = runtime(app) else { return }
            rt.onCloseSurface?(view, processAlive)
        }
    }

    static func action(_ app: ghostty_app_t, target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        var view: SurfaceView?
        if target.tag == GHOSTTY_TARGET_SURFACE, let s = target.target.surface {
            view = surfaceView(from: s)
        }
        let rt = runtime(app)

        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            guard let view, let cstr = action.action.set_title.title,
                  let title = String(cString: cstr, encoding: .utf8) else { return false }
            view.titleArrived(title)
            return true

        case GHOSTTY_ACTION_PROGRAM_STATUS:
            guard let view else { return false }
            let v = action.action.program_status
            let state: SurfaceView.ProgramStatus.State
            switch v.state {
            case GHOSTTY_PROGRAM_STATUS_IDLE: state = .idle
            case GHOSTTY_PROGRAM_STATUS_WORKING: state = .working
            case GHOSTTY_PROGRAM_STATUS_DONE: state = .done
            case GHOSTTY_PROGRAM_STATUS_BLOCKED: state = .blocked
            case GHOSTTY_PROGRAM_STATUS_ERROR: state = .error
            default: state = .clear
            }
            let kind: String?
            switch v.kind {
            case GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION: kind = "permission"
            case GHOSTTY_PROGRAM_STATUS_KIND_QUESTION: kind = "question"
            case GHOSTTY_PROGRAM_STATUS_KIND_AUTH: kind = "auth"
            default: kind = nil
            }
            let app = withUnsafeBytes(of: v.app) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let status = SurfaceView.ProgramStatus(state: state, kind: kind, app: app, at: Date())
            DispatchQueue.main.async { view.onProgramStatus?(status) }
            return true

        case GHOSTTY_ACTION_CELL_SIZE:
            guard let view else { return false }
            let v = action.action.cell_size
            let backing = NSSize(width: Double(v.width), height: Double(v.height))
            DispatchQueue.main.async { view.cellSize = view.convertFromBacking(backing) }
            return true

        case GHOSTTY_ACTION_MOUSE_SHAPE:
            view?.setCursorShape(action.action.mouse_shape)
            return true

        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            // As Ghostty.App.setMouseOverLink: an empty URL means the pointer left the link.
            guard let view else { return false }
            let v = action.action.mouse_over_link
            let url = v.len > 0 && v.url != nil
                ? String(data: Data(bytes: v.url!, count: Int(v.len)), encoding: .utf8) : nil
            DispatchQueue.main.async { view.hoverURL = url }
            return true

        case GHOSTTY_ACTION_SCROLLBAR:
            guard let view else { return false }
            let v = action.action.scrollbar
            let sb = SurfaceView.Scrollbar(total: v.total, offset: v.offset, len: v.len)
            DispatchQueue.main.async { view.scrollbar = sb }
            return true

        case GHOSTTY_ACTION_PWD:
            guard let view, let path = action.action.pwd.pwd.map({ String(cString: $0) }) else { return false }
            DispatchQueue.main.async { view.onDirectoryChange?(path) }
            return true

        case GHOSTTY_ACTION_RING_BELL:
            DispatchQueue.main.async { NSSound.beep() }
            return true

        case GHOSTTY_ACTION_OPEN_URL:
            let v = action.action.open_url
            guard let view, let ptr = v.url,
                  let link = String(data: Data(bytes: ptr, count: Int(v.len)), encoding: .utf8) else { return false }
            // Runs with the renderer mutex held: open on the next main-loop turn.
            DispatchQueue.main.async { rt?.onOpenLink?(view, link) }
            // Always handled: false would make the core retry with its unrestricted opener.
            return true

        case GHOSTTY_ACTION_RELOAD_CONFIG:
            // A surface's light/dark state changed: apply the current settings again.
            guard let cfg = rt?.config else { return false }
            if target.tag == GHOSTTY_TARGET_SURFACE, let s = target.target.surface {
                ghostty_surface_update_config(s, cfg)
            } else {
                ghostty_app_update_config(app, cfg)
            }
            return true

        case GHOSTTY_ACTION_CONFIG_CHANGE:
            // Theme-resolved colors changed (e.g. light/dark switch). Read the
            // background now: the config pointer is only valid during the callback.
            guard let cfg = action.action.config_change.config,
                  let color = background(of: cfg) else { return true }
            if let view {
                DispatchQueue.main.async { view.terminalBackground = color }
            } else {
                rt?.background = color
            }
            return true

        default:
            return false
        }
    }

    /// A config value of enum type (e.g. `scrollbar`: "system" / "never").
    static func enumValue(_ cfg: ghostty_config_t, _ key: String) -> String? {
        var v: UnsafePointer<Int8>?
        guard ghostty_config_get(cfg, &v, key, UInt(key.lengthOfBytes(using: .utf8))), let v else { return nil }
        return String(cString: v)
    }

    /// Ghostty's `scrollbar` setting: false for `never` (no scroller, like Ghostty).
    public var showsScrollbar: Bool {
        guard let config else { return true }
        return Self.enumValue(config, "scrollbar") != "never"
    }

    // MARK: Clipboard

    /// lmux: the clipboard copy/paste use. Tests swap in a private named pasteboard so
    /// they never touch the user's clipboard.
    public static var standardPasteboard: NSPasteboard = .general

    static func pasteboard(_ location: ghostty_clipboard_e) -> NSPasteboard? {
        switch location {
        case GHOSTTY_CLIPBOARD_STANDARD: return standardPasteboard
        case GHOSTTY_CLIPBOARD_SELECTION: return NSPasteboard(name: .init("com.mitchellh.ghostty.selection"))
        default: return nil
        }
    }

    static func readClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?,
        mimes: UnsafePointer<UnsafePointer<CChar>?>?,
        mimesLen: Int,
        list: Bool
    ) -> ghostty_clipboard_read_result_e {
        let view = surfaceUserdata(from: userdata)
        guard let surface = view.surface, let pb = pasteboard(location) else {
            return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
        }

        // lmux: text/plain the way Ghostty serves it (copied files = escaped paths), plus an
        // image on the clipboard as the path of a temp PNG (R18; Claude Code attaches it).
        var contents: [(String, Data)] = []
        let wantsText = mimes.map { m in (0..<mimesLen).contains { m[$0].map { String(cString: $0) } == "text/plain" } } ?? false
        if wantsText, let str = PasteContents.string(from: pb) {
            contents.append(("text/plain", Data(str.utf8)))
        }
        let available: [String] = list && PasteContents.hasContents(pb) ? ["text/plain"] : []
        if contents.isEmpty && !list { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }

        complete(surface, contents: contents, available: available, state: state)
        return GHOSTTY_CLIPBOARD_READ_STARTED
    }

    static func confirmReadClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        confirm: UnsafePointer<ghostty_clipboard_confirm_s>?,
        state: UnsafeMutableRawPointer?,
        request: ghostty_clipboard_request_e
    ) {
        let view = surfaceUserdata(from: userdata)
        guard let surface = view.surface else { return }
        // Only a program reading the clipboard asks (pasting is never questioned), and the settings
        // deny that before it gets here.
        ghostty_surface_deny_clipboard_request(surface, state)
    }

    private static func complete(
        _ surface: ghostty_surface_t,
        contents: [(String, Data)],
        available: [String],
        state: UnsafeMutableRawPointer?,
        confirmed: Bool = false
    ) {
        var cStrings: [UnsafeMutablePointer<CChar>] = []
        var cDatas: [UnsafeMutableRawPointer] = []
        defer {
            cStrings.forEach { free($0) }
            cDatas.forEach { $0.deallocate() }
        }

        var cContents: [ghostty_clipboard_content_s] = []
        for (mime, data) in contents {
            guard let m = strdup(mime) else { continue }
            cStrings.append(m)
            let buf = UnsafeMutableRawPointer.allocate(byteCount: max(data.count, 1), alignment: 1)
            cDatas.append(buf)
            data.withUnsafeBytes { src in
                if let base = src.baseAddress { buf.copyMemory(from: base, byteCount: src.count) }
            }
            cContents.append(ghostty_clipboard_content_s(
                mime: m, data: buf.assumingMemoryBound(to: CChar.self), len: data.count))
        }
        var cAvailable: [UnsafePointer<CChar>?] = []
        for mime in available {
            guard let s = strdup(mime) else { continue }
            cStrings.append(s)
            cAvailable.append(UnsafePointer(s))
        }

        cContents.withUnsafeBufferPointer { contentsBuf in
            cAvailable.withUnsafeBufferPointer { availableBuf in
                var done = ghostty_clipboard_complete_s(
                    contents: contentsBuf.baseAddress,
                    contents_len: contentsBuf.count,
                    available: availableBuf.baseAddress,
                    available_len: availableBuf.count,
                    confirmed: confirmed,
                    remember: false)
                ghostty_surface_complete_clipboard_request(surface, &done, state)
            }
        }
    }

    static func writeClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        content: UnsafePointer<ghostty_clipboard_content_s>?,
        len: Int,
        confirm: Bool
    ) {
        guard let pb = pasteboard(location), let content, len > 0 else { return }
        // The settings allow a program to copy without asking; anything that would ask is dropped.
        guard !confirm else { return }
        let items: [(NSPasteboard.PasteboardType, Data)] = (0..<len).compactMap { i in
            let c = content[i]
            guard let mime = c.mime, let data = c.data else { return nil }
            let m = String(cString: mime)
            let type: NSPasteboard.PasteboardType? = m == "text/plain" ? .string
                : NSPasteboard.PasteboardType(mimeType: m)
            guard let type else { return nil }
            return (type, Data(bytes: data, count: c.len))
        }
        guard !items.isEmpty else { return }
        pb.declareTypes(items.map(\.0), owner: nil)
        for (type, data) in items { pb.setData(data, forType: type) }
    }
}

private extension NSPasteboard.PasteboardType {
    init?(mimeType: String) {
        guard let ut = UTType(mimeType: mimeType) else { return nil }
        self.init(ut.identifier)
    }
}
