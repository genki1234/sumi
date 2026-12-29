import AppKit
import TerminalEngine

/// The terminal engine, shared by every session and set up with Sumi's colors, font size and keys.
@MainActor
enum TerminalRuntime {
    private static var applied: [String] = []

    static let shared: GhosttyRuntime? = {
        applied = configuration(for: NSApp.effectiveAppearance)
        guard let runtime = GhosttyRuntime(configuration: applied) else {
            NSLog("The terminal engine could not start")
            return nil
        }
        runtime.onCloseSurface = { view, _ in (view as? ConsoleTerminalView)?.onExit?() }
        runtime.onOpenLink = { view, link in (view as? ConsoleTerminalView)?.onOpenLink?(link) }
        return runtime
    }()

    /// Applies the current font size and colors to every session. Each window reports an appearance
    /// change, so unchanged settings are skipped.
    static func applySettings(for appearance: NSAppearance) {
        let settings = configuration(for: appearance)
        guard settings != applied, let shared else { return }
        applied = settings
        shared.update(configuration: settings)
    }

    private static func configuration(for appearance: NSAppearance) -> [String] {
        func color(_ color: NSColor) -> String {
            let rgb = Theme.resolved(color, for: appearance).usingColorSpace(.sRGB) ?? .black
            let parts = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { Int(($0 * 255).rounded()) }
            return String(format: "#%02x%02x%02x", parts[0], parts[1], parts[2])
        }
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // Palette 4 also colors links (scripts/ghostty/ghostty.patch).
        var palette = dark ? darkPalette : lightPalette
        palette[4] = color(Theme.link)
        return [
            "font-size = \(Double(Preferences.fontSize))",
            "background = \(color(Theme.editorBackground))",
            "foreground = \(color(Theme.text))",
            "cursor-color = \(color(Theme.caret))",
            "selection-background = \(color(Theme.selection))",
            "selection-foreground = cell-foreground",
            // Programs choose colors for a dark or a light terminal; text that would be unreadable on
            // this background is drawn black or white instead.
            "minimum-contrast = 2",
            "window-padding-x = 4",
            "window-padding-y = 2",
            "scrollback-limit-lines = 1000",
            "macos-option-as-alt = true",
            // Sumi asks before closing a terminal that is running something, and pastes without asking.
            "confirm-close-surface = false",
            "clipboard-paste-protection = false",
            "clipboard-read = deny",
            "clipboard-write = allow",
            // Remote machines rarely know this terminal's TERM value.
            "shell-integration-features = ssh-env",
            // Only keys that edit the command line or scroll; everything else belongs to Sumi's menus.
            "keybind = clear",
            "keybind = super+k=clear_screen",
            "keybind = super+arrow_left=text:\\x01",
            "keybind = super+arrow_right=text:\\x05",
            "keybind = super+backspace=text:\\x15",
            "keybind = alt+arrow_left=esc:b",
            "keybind = alt+arrow_right=esc:f",
            "keybind = super+arrow_up=jump_to_prompt:-1",
            "keybind = super+arrow_down=jump_to_prompt:1",
            "keybind = super+home=scroll_to_top",
            "keybind = super+end=scroll_to_bottom",
            "keybind = super+page_up=scroll_page_up",
            "keybind = super+page_down=scroll_page_down",
        ] + palette.enumerated().map { "palette = \($0.offset)=\($0.element)" }
    }

    // Nord and its light variant (MIT, see THIRD_PARTY_NOTICES.md).
    private static let darkPalette = [
        "#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
        "#596377", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4",
    ]
    private static let lightPalette = [
        "#3b4252", "#bf616a", "#89a76f", "#bd9950", "#81a1c1", "#b48ead", "#67a7ba", "#a5abb6",
        "#4c566a", "#bf616a", "#89a76f", "#bd9950", "#81a1c1", "#b48ead", "#75a7a6", "#eceff4",
    ]
}
