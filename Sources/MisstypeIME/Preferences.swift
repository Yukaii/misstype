import Cocoa
import MisstypeMacKit

/// User preferences: UserDefaults-backed, read live (no caching, so the
/// panel and `defaults write` take effect on the next keystroke).
/// - repairStrength: tiered edit repair (transpose/neighbor/phonetic/insert/
///   delete) and how readily it competes with exact input (`RepairStrength`).
///   Off = exact + toneless readings only.
/// - toneTolerance: wrong-tone variants stay viable with a penalty. Off =
///   explicit tones must match exactly (toneless input still decodes via
///   toneless variants — strictness applies to asserted tones).
/// - candidateKeys: selection keys, active only in selection mode (Down/Tab
///   or the syllable cursor); they are Zhuyin keys while typing.
enum MisstypePrefs {
    static let trialDirectory: String? = {
        guard Bundle.main.object(forInfoDictionaryKey: "MisstypeV82Trial") as? Bool == true else { return nil }
        return Bundle.main.resourceURL?.appendingPathComponent("V82").path
    }()
    static let trialKey = "MisstypeV82Mode"

    static func rerankerDirectory(commitRevision: Bool) -> String? {
        guard let trialDirectory, commitRevision,
              UserDefaults.standard.string(forKey: trialKey) == "smart" else { return nil }
        return trialDirectory
    }

    static func register() {
        // Repair was an on/off switch before 2026-10-06: carry an explicit
        // "off" over once, then drop the old key.
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "MisstypeRepairStrength") == nil,
           defaults.object(forKey: "MisstypeFuzzyRepair") as? Bool == false {
            defaults.set(RepairStrength.off.rawValue, forKey: "MisstypeRepairStrength")
        }
        defaults.removeObject(forKey: "MisstypeFuzzyRepair")
        // Jev (remote assistance) was removed 2026-10-09: drop its settings,
        // including any stored gateway key.
        for key in ["MisstypeJevEnabled", "MisstypeJevRichContext", "MisstypeJevApiKey", "MisstypeJevModel"] {
            defaults.removeObject(forKey: key)
        }
        if trialDirectory != nil { defaults.register(defaults: [trialKey: "smart"]) }
        UserDefaults.standard.register(defaults: [
            "MisstypeRepairStrength": RepairStrength.standard.rawValue,
            "MisstypeToneTolerance": true,
            "MisstypeCandidateKeys": "asdfghjkl;",
            "MisstypeUserLearning": true,
            "MisstypeChannelLearning": false,
            "MisstypeShiftToggle": true,
            "MisstypeAutoCommitSyllables": 24,
            "MisstypeAutoShowCandidates": false,
            "MisstypeReturnConfirmsSelection": true,
            "MisstypeCommitRevision": true,
            "MisstypeMixedEnglish": false,
            "MisstypeAutoSpace": false,
            "MisstypeCandidatesPerPage": SelectionKeys.defaultPageSize,
            "MisstypeKeyBindings": "",
            "MisstypeCursorCandidates": CursorCandidates.covering.rawValue,
            "MisstypeCandidateFontSize": PanelStyle.defaultFontSize,
            "MisstypeCandidateFontFamily": "",
            "MisstypeCandidateKeyFontFamily": "",
            "MisstypePanelCornerRadius": PanelStyle.defaultCornerRadius,
            "MisstypePanelAppearance": PanelStyle.Appearance.system.rawValue,
            "MisstypePanelTheme": PanelTheme.system.rawValue,
            "MisstypeUILanguage": "",
            "MisstypeCustomTheme": CustomTheme.defaultText,
            "MisstypeCandidateGrid": false,
            "MisstypePopupCompositionForElectron": false,
            "MisstypePopupCompositionClients": [String](),
            "MisstypeNativeCompositionClients": [String](),
        ])
    }

    /// Key bindings in `KeyBindings` text form (empty = all defaults).
    /// Parsed once per distinct value, since it is read every keystroke.
    static var keyBindings: KeyBindings {
        get {
            let text = UserDefaults.standard.string(forKey: "MisstypeKeyBindings") ?? ""
            if let cached = bindingsCache, cached.text == text { return cached.bindings }
            let bindings = KeyBindings.parse(text)
            bindingsCache = (text, bindings)
            return bindings
        }
        set { UserDefaults.standard.set(newValue.serialized, forKey: "MisstypeKeyBindings") }
    }
    private static var bindingsCache: (text: String, bindings: KeyBindings)?


    /// Which words the syllable cursor (←/→) lists.
    static var cursorCandidates: CursorCandidates {
        get { CursorCandidates(rawValue: UserDefaults.standard.string(forKey: "MisstypeCursorCandidates") ?? "") ?? .covering }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "MisstypeCursorCandidates") }
    }

    /// Candidates per page (clamped to `SelectionKeys.pageSizes`).
    static var candidatesPerPage: Int {
        get { SelectionKeys.clampPageSize(UserDefaults.standard.integer(forKey: "MisstypeCandidatesPerPage")) }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeCandidatesPerPage") }
    }

    /// Candidate panel look, read each time the panel redraws.
    static var panelStyle: PanelStyle {
        let defaults = UserDefaults.standard
        return PanelStyle(
            fontSize: PanelStyle.clampFontSize(defaults.double(forKey: "MisstypeCandidateFontSize")),
            fontFamily: defaults.string(forKey: "MisstypeCandidateFontFamily") ?? "",
            keyFontFamily: defaults.string(forKey: "MisstypeCandidateKeyFontFamily") ?? "",
            cornerRadius: PanelStyle.clampCornerRadius(defaults.double(forKey: "MisstypePanelCornerRadius")),
            appearance: PanelStyle.Appearance(rawValue: defaults.string(forKey: "MisstypePanelAppearance") ?? "") ?? .system,
            theme: PanelTheme(rawValue: defaults.string(forKey: "MisstypePanelTheme") ?? "") ?? .system,
            grid: defaults.bool(forKey: "MisstypeCandidateGrid"))
    }

    /// Lone-Shift-tap toggles 中/英 (default on; Shift+Space always works).
    /// Kill-switch for clients that misdeliver modifier events.
    /// Every Electron/WebView client gets a floating composition window instead
    /// of marked text (default off: probes 2026-10-06 showed Obsidian draws it
    /// natively; `defaults write` only, like vChewing's
    /// AlwaysUsePCBWithElectronBasedClients).
    static var popupCompositionForElectron: Bool {
        UserDefaults.standard.bool(forKey: "MisstypePopupCompositionForElectron")
    }

    /// Debug: send real marked text everywhere (probe the native path of a
    /// client the popup rules would otherwise cover).
    static var popupCompositionDisabled: Bool {
        UserDefaults.standard.bool(forKey: "MisstypePopupCompositionDisabled")
    }

    /// Bundle IDs forced onto the floating composition window / forced to
    /// native marked text (the menu item writes these; native wins).
    static var popupCompositionClients: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "MisstypePopupCompositionClients") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "MisstypePopupCompositionClients") }
    }
    static var nativeCompositionClients: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "MisstypeNativeCompositionClients") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "MisstypeNativeCompositionClients") }
    }

    static var shiftToggle: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeShiftToggle") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeShiftToggle") }
    }

    /// Candidate panel opens by itself while composing (default off: it
    /// shows once Tab/Down/Up or the syllable cursor starts selecting).
    static var autoShowCandidates: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeAutoShowCandidates") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeAutoShowCandidates") }
    }

    /// Return during candidate selection confirms the pick without
    /// committing (default on); off = Return commits the whole composition.
    static var returnConfirmsSelection: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeReturnConfirmsSelection") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeReturnConfirmsSelection") }
    }

    /// With no pick, Return may re-decide settled words of the sentence
    /// being typed (Zig `Settings.commit_revision`); off = Return sends
    /// exactly what is shown.
    static var commitRevision: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeCommitRevision") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeCommitRevision") }
    }

    /// Bare keys that spell an English word (or a one-letter typo of one) are
    /// offered as English and adopted when clearly better than the Chinese
    /// reading. Default off until it has been checked on real typing; needs
    /// `english.tsv` in the app bundle.
    static var mixedEnglish: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeMixedEnglish") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeMixedEnglish") }
    }

    /// Long compositions commit their settled head in chunks once they pass
    /// this many syllables (0 = off). `defaults write` only, no UI yet.
    static var autoCommitSyllables: Int {
        get { max(0, UserDefaults.standard.integer(forKey: "MisstypeAutoCommitSyllables")) }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeAutoCommitSyllables") }
    }

    static var repairStrength: RepairStrength {
        get {
            RepairStrength(rawValue: UserDefaults.standard.string(forKey: "MisstypeRepairStrength") ?? "")
                ?? .standard
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "MisstypeRepairStrength") }
    }

    static var fuzzyRepair: Bool { repairStrength != .off }

    static var toneTolerance: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeToneTolerance") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeToneTolerance") }
    }

    static var candidateKeys: String {
        get {
            SelectionKeys.sanitize(UserDefaults.standard.string(forKey: "MisstypeCandidateKeys") ?? SelectionKeys.defaultKeys,
                                   pageSize: candidatesPerPage)
        }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeCandidateKeys") }
    }

    /// User phrase learning: ON by default (single-user prototype, local
    /// JSON only — see UserLexicon.defaultURL), opt-out in Preferences or
    /// via `defaults write`. When on, an explicitly picked candidate
    /// (Tab/arrows/digit/click, not separator pinning) is recorded on commit
    /// as (readings → text) with a score bonus next time. No network, no
    /// inference.
    static var userLearning: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeUserLearning") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeUserLearning") }
    }

    /// Personal channel model (experimental, default off): learns which
    /// keys this user swaps (Backspace re-types, picks, reverted repairs)
    /// and cheapens exactly those repairs. Needs userLearning; stored as
    /// keys and counts in `ChannelLearner.defaultURL`, never text.
    static var channelLearning: Bool {
        get { UserDefaults.standard.bool(forKey: "MisstypeChannelLearning") }
        set { UserDefaults.standard.set(newValue, forKey: "MisstypeChannelLearning") }
    }

    /// Everything one keystroke reads, snapshotted per event by the session.
    static var sessionSettings: SessionSettings {
        SessionSettings(repairStrength: repairStrength, toneTolerance: toneTolerance,
                        candidateKeys: candidateKeys, userLearning: userLearning,
                        shiftToggle: shiftToggle,
                        autoCommitSyllables: autoCommitSyllables,
                        autoShowCandidates: autoShowCandidates,
                        returnConfirmsSelection: returnConfirmsSelection,
                        mixedEnglish: mixedEnglish,
                        pageSize: candidatesPerPage,
                        keyBindings: keyBindings,
                        cursorCandidates: cursorCandidates,
                        channelLearning: channelLearning,
                        arrowsTurnPages: UserDefaults.standard.bool(forKey: "MisstypeCandidateGrid"),
                        commitRevision: commitRevision,
                        autoSpace: UserDefaults.standard.bool(forKey: "MisstypeAutoSpace"))
    }
}

/// How the candidate panel draws (macOS only: what a key does never depends
/// on it). Font size scales the row height with it.
struct PanelStyle: Equatable {
    enum Appearance: String, CaseIterable {
        case system, light, dark
    }

    static let defaultFontSize: Double = 15
    static let fontSizes: ClosedRange<Double> = 12...24
    static func clampFontSize(_ size: Double) -> Double {
        size == 0 ? defaultFontSize : min(max(size, fontSizes.lowerBound), fontSizes.upperBound)
    }

    static let defaultCornerRadius: Double = 10
    static let cornerRadii: ClosedRange<Double> = 0...20
    static func clampCornerRadius(_ radius: Double) -> Double {
        min(max(radius, cornerRadii.lowerBound), cornerRadii.upperBound)
    }

    var fontSize: Double = defaultFontSize
    /// Font family of the candidate words; "" = the system font.
    var fontFamily = ""
    /// Font family of the selection-key labels; "" = the system monospaced font.
    var keyFontFamily = ""
    /// Panel corner radius; the highlighted row's follows (`rowCornerRadius`).
    var cornerRadius: Double = defaultCornerRadius
    var appearance: Appearance = .system
    var theme: PanelTheme = .system
    /// Highlight inset 4 pt from the panel edge, so its corners are the
    /// panel's minus that inset (never below 0).
    var rowCornerRadius: CGFloat { CGFloat(max(cornerRadius - 4, 0)) }

    /// Candidate-word font; an unknown or uninstalled family falls back to the system font.
    var wordFont: NSFont {
        Self.font(family: fontFamily, size: fontSize) ?? .systemFont(ofSize: fontSize)
    }

    /// Selection-key font, two points under the words (as before the setting existed).
    var keyFont: NSFont {
        Self.font(family: keyFontFamily, size: fontSize - 2)
            ?? .monospacedSystemFont(ofSize: fontSize - 2, weight: .regular)
    }

    private static func font(family: String, size: Double) -> NSFont? {
        guard !family.isEmpty else { return nil }
        return NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: CGFloat(size))
    }

    /// Show every page side by side (up to 4 columns) instead of one list.
    var grid = false
}

/// Color scheme of the candidate panel. Each has a light and a dark
/// palette; `PanelStyle.appearance` (or the system) picks which. `system`
/// uses the macOS semantic colors with a neutral gray highlight.
enum PanelTheme: String, CaseIterable {
    case system, solarized, nord, gruvbox, catppuccin, custom

    struct Palette: Equatable {
        /// Background, text, key, highlighted row: the custom editor's slot order.
        var colors: [NSColor] { [background, text, key, highlight] }
        var background: NSColor
        var text: NSColor
        /// Selection-key labels while they pick, and the page footer.
        var key: NSColor
        /// Labels while the keys still type Zhuyin.
        var dimKey: NSColor
        var highlight: NSColor
    }

    var title: String {
        switch self {
        case .system: return L("Default")
        case .solarized: return "Solarized"
        case .nord: return "Nord"
        case .gruvbox: return "Gruvbox"
        case .catppuccin: return "Catppuccin"
        case .custom: return L("Custom")
        }
    }

    /// Published palette values (Solarized, Nord, Gruvbox, Catppuccin
    /// Latte/Mocha); nil = system colors.
    func palette(dark: Bool, custom: CustomTheme = .current) -> Palette? {
        func c(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        }
        switch (self, dark) {
        case (.system, _): return nil
        case (.custom, _): return custom.palette(dark: dark)
        case (.solarized, false):
            return Palette(background: c(0xfdf6e3), text: c(0x586e75), key: c(0x268bd2), dimKey: c(0x93a1a1), highlight: c(0xeee8d5))
        case (.solarized, true):
            return Palette(background: c(0x002b36), text: c(0x93a1a1), key: c(0x268bd2), dimKey: c(0x586e75), highlight: c(0x073642))
        case (.nord, false):
            return Palette(background: c(0xeceff4), text: c(0x2e3440), key: c(0x5e81ac), dimKey: c(0x9aa3b5), highlight: c(0xd8dee9))
        case (.nord, true):
            return Palette(background: c(0x2e3440), text: c(0xeceff4), key: c(0x88c0d0), dimKey: c(0x4c566a), highlight: c(0x434c5e))
        case (.gruvbox, false):
            return Palette(background: c(0xfbf1c7), text: c(0x3c3836), key: c(0xaf3a03), dimKey: c(0xa89984), highlight: c(0xebdbb2))
        case (.gruvbox, true):
            return Palette(background: c(0x282828), text: c(0xebdbb2), key: c(0xfabd2f), dimKey: c(0x665c54), highlight: c(0x3c3836))
        case (.catppuccin, false):
            return Palette(background: c(0xeff1f5), text: c(0x4c4f69), key: c(0x8839ef), dimKey: c(0x9ca0b0), highlight: c(0xccd0da))
        case (.catppuccin, true):
            return Palette(background: c(0x1e1e2e), text: c(0xcdd6f4), key: c(0xcba6f7), dimKey: c(0x6c7086), highlight: c(0x313244))
        }
    }
}

/// The user's own panel colors (`ThemeColors` holds the text model and its
/// tests); this adds the NSColor palette the panel draws with.
struct CustomTheme: Equatable {
    static let userDefaultsKey = "MisstypeCustomTheme"
    static let defaultText = ThemeColors.defaultText

    var colors: ThemeColors

    static var current: CustomTheme {
        CustomTheme(text: UserDefaults.standard.string(forKey: userDefaultsKey) ?? defaultText)
    }

    init(text: String) { colors = ThemeColors(text: text) }
    init(colors: ThemeColors) { self.colors = colors }

    func palette(dark: Bool) -> PanelTheme.Palette {
        func color(_ slot: Int) -> NSColor { NSColor(rgb: colors.resolved(slot, dark: dark)) }
        let text = color(1), background = color(0)
        // Dim labels (Zhuyin still typing) are the text color faded into the background.
        let dim = text.blended(withFraction: 0.55, of: background) ?? text
        return PanelTheme.Palette(background: background, text: text, key: color(2), dimKey: dim, highlight: color(3))
    }
}

extension NSColor {
    convenience init(rgb: UInt32) {
        self.init(srgbRed: CGFloat(rgb >> 16 & 0xff) / 255, green: CGFloat(rgb >> 8 & 0xff) / 255,
                  blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }

    /// 0xRRGGBB in sRGB (alpha dropped).
    var rgb: UInt32 {
        let c = usingColorSpace(.sRGB) ?? self
        func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
        return byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent)
    }
}
