import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import CoreImage
import Security
import SwiftUI

/// Sections of the Settings window, in sidebar order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, panel, launcher, snippets, clipboard, ai, notch, notifications, dictation, translation, agents, privacy, updates, thanks

    var id: String { rawValue }
    /// The sidebar: what Nook shows, its tools, and Nook itself. `.notch` has no row of its own: what the notch
    /// shows is set up under "Уведомления" (`--show settings:notch` opens it there).
    static let groups: [(title: String?, panes: [SettingsPane])] = [
        (nil, [.general, .panel, .notifications, .agents]),
        (L("Инструменты"), [.launcher, .ai, .snippets, .clipboard, .dictation, .translation]),
        ("Nook", [.privacy, .updates, .thanks]),
    ]

    var title: String {
        switch self {
        case .general: L("Основные")
        case .panel: L("Панель")
        case .launcher: L("Поиск")
        case .snippets: L("Сниппеты")
        case .clipboard: L("Буфер обмена")
        case .ai: "AI"
        case .notch: L("Вырез")
        case .notifications: L("Уведомления")
        case .dictation: L("Диктовка")
        case .translation: L("Перевод")
        case .agents: L("Агенты")
        case .privacy: L("Доступы")
        case .updates: L("Обновления")
        case .thanks: L("Спасибо автору")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .panel: "rectangle.3.group.fill"
        case .launcher: "magnifyingglass"
        case .snippets: "text.quote"
        case .clipboard: "doc.on.clipboard.fill"
        case .ai: "sparkles"
        case .notch: "rectangle.topthird.inset.filled"
        case .notifications: "bell.badge.fill"
        case .dictation: "waveform"
        case .translation: "character.bubble.fill"
        case .agents: "sparkles"
        case .privacy: "hand.raised.fill"
        case .updates: "arrow.down.circle.fill"
        case .thanks: "heart.fill"
        }
    }

    /// The pane's colour from the panel's palette: the same hue means the same thing in the notch and here.
    var color: Color {
        switch self {
        case .general, .notch: Tone.ink
        case .panel, .clipboard, .privacy: Tone.info
        case .launcher: Tone.limit
        case .snippets, .updates: Tone.done
        case .ai, .dictation, .translation: Tone.meeting
        case .notifications: Tone.attention
        case .agents: Tone.ink
        case .thanks: Tone.focus
        }
    }

    /// One line under the pane's title: what is set up here.
    var summary: String {
        switch self {
        case .general: L("Язык, запуск, экран с вырезом и горячие клавиши")
        case .panel: L("Какие вкладки и кнопки видны в шапке панели")
        case .launcher: L("Поиск программ, команд и калькулятор по ⌥Space")
        case .snippets: L("Короткие слова, которые разворачиваются в готовый текст")
        case .clipboard: L("Сколько хранить скопированное и что не запоминать")
        case .ai: L("Ответы AI прямо в поиске")
        case .notch: L("Что показывает вырез, когда панель закрыта")
        case .notifications: L("Что появляется из выреза: уведомления, громкость, нагрузка")
        case .dictation: L("Голос в текст по правому ⌥, без интернета")
        case .translation: L("Диктуйте или выделите текст и получите его на другом языке")
        case .agents: L("Claude Code, Codex и T3 Code: статус, запросы и лимиты")
        case .privacy: L("Разрешения macOS, приватность и данные Nook")
        case .updates: L("Новые версии Nook")
        case .thanks: L("Поддержать автора")
        }
    }
}

// MARK: Window

/// Nook's settings in a normal window. Opened from the gear in the panel, the menu bar icon or
/// `Nook --show settings[:pane]`.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let state: SettingsState
    private var window: NSWindow?
    /// The app the person was in before: it gets the keyboard back when the window closes.
    private var previousApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    init(state: SettingsState) {
        self.state = state
    }

    func show(_ pane: SettingsPane? = nil) {
        if let pane { state.pane = pane == .notch ? .notifications : pane }
        let window = self.window ?? makeWindow()
        self.window = window
        if activationObserver == nil {
            remember(NSWorkspace.shared.frontmostApplication)
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                self?.remember(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            }
        }
        state.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        previousApp = app
    }

    private func makeWindow() -> NSWindow {
        let window = SettingsNSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                      backing: .buffered, defer: false)
        window.title = L("Настройки Nook")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // Nook is a dark app: the settings look like its panel, whatever the system appearance.
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0.043, green: 0.043, blue: 0.051, alpha: 1)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        let host = NSHostingController(rootView: SettingsView(state: state))
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.setContentSize(NSSize(width: 820, height: 600))
        window.center()
        window.setFrameAutosaveName("NookSettings")
        window.delegate = self
        return window
    }

    /// Back from System Settings: a permission may have changed.
    func windowDidBecomeKey(_ notification: Notification) { state.refresh() }

    func windowWillClose(_ notification: Notification) {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        // An accessory app without a window would keep the keyboard: typing would go nowhere.
        if NSApp.isActive, let previousApp, !previousApp.isTerminated { previousApp.activate() }
        previousApp = nil
    }
}

private final class SettingsNSWindow: NSWindow {
    /// Nook's main menu has no Close or Quit (they would close the notch), so ⌘W and ⌘Q close this window here.
    /// Matched by key code: with a Cyrillic layout the characters are «ц» and «й».
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           [UInt16(kVK_ANSI_W), UInt16(kVK_ANSI_Q)].contains(event.keyCode) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: State

/// What the Settings window shows. Switches that only store a value write `Settings` directly;
/// everything with a side effect (panel, menu bar icon, files) goes through here.
final class SettingsState: ObservableObject {
    struct Note: Equatable {
        var ok: Bool
        var text: String
    }

    struct NamedApp: Identifiable, Equatable {
        var id: String
        var name: String
    }

    @Published var pane: SettingsPane = .general
    @Published private(set) var accessibility = AXIsProcessTrusted()
    @Published private(set) var fullDiskAccess = false
    @Published private(set) var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published private(set) var loginItem = false
    @Published private(set) var shellConnected = false
    @Published private(set) var mutedApps: [NamedApp] = []
    @Published private(set) var checking = false
    @Published private(set) var launcherKeyTaken = false
    @Published private(set) var selectionKeyTaken = false
    @Published private(set) var updateText = ""
    @Published private(set) var checkedAt: Date?
    @Published var agentsNote: Note?
    @Published var shellNote: Note?

    let model: NotchModel
    weak var app: AppDelegate?
    /// Files are read here, never on the main thread: a first-time permission prompt would block it.
    private let io = DispatchQueue(label: "nook.settings")
    private var bag = Set<AnyCancellable>()

    init(model: NotchModel, app: AppDelegate) {
        self.model = model
        self.app = app
        // Full Disk Access: whether the notification database opens (TCC.db stays closed even with it on macOS 27).
        model.notifications.$hasAccess.removeDuplicates().sink { [weak self] in self?.fullDiskAccess = $0 }.store(in: &bag)
    }

    /// A binding to a stored value; the window redraws when it changes.
    func bind<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> {
        Binding(get: get, set: { [weak self] value in
            self?.objectWillChange.send()
            set(value)
        })
    }

    /// Reads permissions and files again (window opened or back in front).
    func refresh() {
        objectWillChange.send()
        accessibility = AXIsProcessTrusted()
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        model.dictation.apply()
        if !checking { updateText = model.updater.status }
        model.agents.checkHooks()
        let shellScript = AgentHub.shellScriptURL.path
        let muted = Settings.mutedApps
        io.async { [weak self] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let zshrc = (try? String(contentsOf: home.appendingPathComponent(".zshrc"), encoding: .utf8)) ?? ""
            let login = LoginItem.isEnabled
            let apps = muted.map { NamedApp(id: $0, name: Self.appName($0)) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.shellConnected != zshrc.contains(shellScript) { self.shellConnected = zshrc.contains(shellScript) }
                if self.loginItem != login { self.loginItem = login }
                if self.mutedApps != apps { self.mutedApps = apps }
            }
        }
    }

    private static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    // General

    func setLoginItem(_ on: Bool) {
        LoginItem.setEnabled(on)
        loginItem = on
    }

    func setMenuIcon(_ on: Bool) {
        objectWillChange.send()
        app?.setMenuIcon(on)
    }

    func chooseScreen(_ id: String?) {
        objectWillChange.send()
        app?.chooseScreen(id)
    }

    func setGameSleep(_ mode: GameSleep) {
        objectWillChange.send()
        Settings.gameSleep = mode
        model.gameWatch.check()
    }

    // Privacy

    func setHideFromCapture(_ on: Bool) {
        objectWillChange.send()
        Settings.hideFromCapture = on
        model.panel?.sharingType = on ? .none : .readOnly
    }

    /// Puts Nook into the Accessibility list (with the system prompt) and opens that list.
    func askAccessibility() {
        model.volume.askAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func openFullDiskAccess() { NotificationWatcher.openSettings() }

    func showData() { NSWorkspace.shared.activateFileViewerSelecting([supportDir]) }

    func unmute(_ bundleID: String?) {
        if let bundleID { Settings.mutedApps.remove(bundleID) } else { Settings.mutedApps = [] }
        mutedApps.removeAll { bundleID == nil || $0.id == bundleID }
    }

    func unignore(_ name: String?) {
        objectWillChange.send()
        if let name { Settings.ignoredProcesses.remove(name) } else { Settings.ignoredProcesses = [] }
    }

    // Agents

    func connectAgents() {
        agentsNote = nil
        io.async { [weak self] in
            let result = AgentHub.installHooks()
            DispatchQueue.main.async {
                self?.agentsNote = Note(ok: result.ok, text: result.message)
                self?.model.agents.checkHooks()
            }
        }
    }

    func connectShell() {
        shellNote = nil
        io.async { [weak self] in
            let result = AgentHub.installShellIntegration()
            DispatchQueue.main.async {
                self?.shellNote = Note(ok: result.ok, text: result.message)
                if result.ok { self?.shellConnected = true }
            }
        }
    }

    // Panel

    /// A tab or header button on or off; the notch redraws at once.
    func setShown(_ id: String, _ shown: Bool) {
        objectWillChange.send()
        var hidden = Settings.headerHidden
        if shown { hidden.remove(id) } else { hidden.insert(id) }
        Settings.headerHidden = hidden
        model.objectWillChange.send()
    }

    // Search

    func setLauncher(_ on: Bool) {
        objectWillChange.send()
        Settings.launcher = on
        applyShortcuts()
    }

    func setLauncherShortcut(_ shortcut: Shortcut) {
        objectWillChange.send()
        Settings.launcherShortcut = shortcut
        applyShortcuts()
    }

    func setItemShortcut(_ shortcut: Shortcut?, for id: String) {
        model.launcher.setHotkey(shortcut, for: id)
        applyShortcuts()
    }

    // Shortcuts

    /// While one is being recorded: pressing a combination that Nook already has records it instead of using it.
    func pauseShortcuts(_ paused: Bool) {
        model.dictation.paused = paused
        launcherKeyTaken = !(app?.applyLauncherHotKey(paused: paused) ?? true)
        selectionKeyTaken = !(app?.applySelectionHotKey(paused: paused) ?? true)
        model.launcher.pauseHotkeys(paused)
    }

    /// All of them anew: one may have waited for a combination that another one has just given up.
    private func applyShortcuts() {
        pauseShortcuts(true)
        pauseShortcuts(false)
    }

    /// Why a combination does not work: something else in Nook has it, or another app does (`taken`: macOS refused it).
    /// Its owner is a language's code, a search item's id, or `launcher`, `dictation` and `translation` (the selected text),
    /// as their panes are called.
    func conflict(_ shortcut: Shortcut, of owner: String, taken: Bool) -> String? {
        if let holder = holder(of: shortcut, besides: owner) { return L("\(shortcut.title) уже занято: \(holder)") }
        return taken ? L("Сочетание занято другой программой") : nil
    }

    private func holder(of shortcut: Shortcut, besides owner: String) -> String? {
        let search = SettingsPane.launcher, dictation = SettingsPane.dictation
        if owner != search.id, Settings.launcher, shortcut == Settings.launcherShortcut { return search.title }
        if owner != dictation.id, Settings.dictation, shortcut == Settings.dictationShortcut { return dictation.title }
        if owner != SettingsPane.translation.id, shortcut == Settings.selectionShortcut { return L("Выделенный текст") }
        if let other = Settings.translations.first(where: { $0.code != owner && $0.shortcut == shortcut }) {
            return Translation.ownName(other.code)
        }
        let item = Settings.launcherHotkeys.first { $0.key != owner && Shortcut(stored: $0.value) == shortcut }
        return item.map { item in model.launcher.everything.first { $0.id == item.key }?.title ?? search.title }
    }

    // Dictation

    func setDictation(_ on: Bool) {
        objectWillChange.send()
        Settings.dictation = on
        applyShortcuts()
        if on { askForVoice() }
    }

    func setDictationShortcut(_ shortcut: Shortcut) {
        objectWillChange.send()
        Settings.dictationShortcut = shortcut
        applyShortcuts()
    }

    /// What speaking and pasting need from macOS.
    private func askForVoice() {
        if !AXIsProcessTrusted() { askAccessibility() }
        if microphone == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { self.microphone = AVCaptureDevice.authorizationStatus(for: .audio) }
            }
        }
    }

    // Translation

    func addTranslation(_ code: String) {
        objectWillChange.send()
        Settings.translations.append(Translation(code: code))
    }

    func removeTranslation(_ code: String) {
        objectWillChange.send()
        Settings.translations.removeAll { $0.code == code }
        applyShortcuts()
    }

    /// False when something in Nook already has this combination: the language keeps the one it had.
    func setTranslationShortcut(_ shortcut: Shortcut, for code: String) -> Bool {
        guard holder(of: shortcut, besides: code) == nil else { return false }
        objectWillChange.send()
        Settings.translations = Settings.translations.map { $0.code == code ? Translation(code: code, shortcut: shortcut) : $0 }
        applyShortcuts()
        askForVoice()
        return true
    }

    /// For the selected text; nil takes it away. False when something in Nook already has this combination.
    func setSelectionShortcut(_ shortcut: Shortcut?) -> Bool {
        if let shortcut, holder(of: shortcut, besides: SettingsPane.translation.id) != nil { return false }
        objectWillChange.send()
        Settings.selectionShortcut = shortcut
        applyShortcuts()
        if shortcut != nil, !AXIsProcessTrusted() { askAccessibility() }
        return true
    }

    func openMicrophone() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    // Updates

    func checkUpdates() {
        guard !checking else { return }
        checking = true
        model.updater.check(manual: true) { [weak self] text in
            guard let self else { return }
            self.checking = false
            self.updateText = text
            self.checkedAt = Date()
        }
    }
}

// MARK: Root view

struct SettingsView: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(state: state)
            Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1)
            Group {
                switch state.pane {
                case .general: GeneralPane(state: state)
                case .panel: PanelPane(state: state)
                case .launcher: LauncherPane(state: state)
                case .snippets: SnippetsPane(state: state, snippets: state.model.snippets)
                case .clipboard: ClipboardPane(state: state)
                case .ai: AIPane(assistant: state.model.assistant)
                case .notifications, .notch: NotificationsPane(state: state)
                case .dictation: DictationPane(state: state, dictation: state.model.dictation)
                case .translation: TranslationPane(state: state, dictation: state.model.dictation)
                // Only this pane follows the agents: they change on every tool call.
                case .agents: AgentsPane(state: state, agents: state.model.agents, t3: state.model.t3)
                case .privacy: PrivacyPane(state: state)
                case .updates: UpdatesPane(state: state)
                case .thanks: ThanksPane()
                }
            }
            .id(state.pane)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(hex: 0x0B0B0D))
        }
        .ignoresSafeArea()
        // The height of the sidebar: it does not scroll.
        .frame(minWidth: 760, minHeight: 564)
    }
}

// MARK: Building blocks

/// The pane's symbol in a tinted square, like the icons of the panel's tiles.
struct PaneIcon: View {
    let pane: SettingsPane
    var size: CGFloat = 20

    var body: some View { TileIcon(symbol: pane.symbol, color: pane.color, size: size) }
}

/// The top of a pane: its icon, its name and one line about what is set up here.
struct PaneHeader: View {
    let pane: SettingsPane

    var body: some View {
        HStack(spacing: 14) {
            PaneIcon(pane: pane, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(pane.title).font(.system(size: 20, weight: .bold)).tracking(-0.3)
                Text(pane.summary).font(.system(size: 12.5)).foregroundStyle(muted).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

/// "● Разрешено" or "● Нет доступа": the dot carries the state, the words stay grey.
struct StatusText: View {
    let ok: Bool
    let yes: String
    let no: String

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(ok ? Tone.done : Tone.attention).frame(width: 7, height: 7)
            Text(ok ? yes : no).font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }
}

/// Result of an action (connecting agents, zsh) under its row.
struct NoteText: View {
    let note: SettingsState.Note

    var body: some View {
        Label(note.text, systemImage: note.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.system(size: 11.5))
            .foregroundStyle(note.ok ? Color.secondary : Tone.attention)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A warning line inside a group: "Сочетание занято другой программой".
struct WarningLine: View {
    let text: String
    var body: some View {
        SettingsLine {
            Label(text, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Tone.attention)
        }
    }
}

/// A key combination shown as text: "⌃⌘V".
struct KeysText: View {
    let keys: String
    var body: some View {
        Text(keys).font(.system(size: 12, weight: .medium, design: .rounded))
            .padding(.horizontal, 8).frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.08)))
    }
}

// MARK: Panes

struct GeneralPane: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        SettingsPage(pane: .general) {
            LanguageSection()
            SettingsGroup("Запуск") {
                SettingsToggle("Запускать при входе в систему", isOn: state.bind({ state.loginItem }, state.setLoginItem))
                SettingsToggle("Значок в строке меню", isOn: state.bind({ Settings.showMenuIcon }, state.setMenuIcon))
            }
            SettingsGroup("Экран") {
                SettingsPicker("Вырез на экране", selection: state.bind({ Settings.screenID }, state.chooseScreen)) {
                    Text(NSScreen.screens.contains { $0.safeAreaInsets.top > 0 } ? L("Автоматически (экран с вырезом)") : L("Автоматически"))
                        .tag(String?.none)
                    Divider()
                    ForEach(NSScreen.screens, id: \.self) { screen in
                        if let id = NotchGeometry.uuid(of: screen) {
                            Text(screen.localizedName).tag(Optional(id))
                        }
                    }
                }
                SettingsPicker("Засыпать", subtitle: L("Вырез прячется и не открывается наведением, уведомления ждут конца игры. Сочетания клавиш работают."),
                               selection: state.bind({ Settings.gameSleep }, state.setGameSleep)) {
                    ForEach(GameSleep.allCases) { Text($0.title).tag($0) }
                }
            }
            SettingsGroup("Горячие клавиши", footer: "Меняются в разделах «Поиск», «Диктовка» и «Перевод».") {
                SettingsRow("Поиск") { KeysText(keys: Settings.launcherShortcut.title) }
                SettingsRow("Буфер обмена") { KeysText(keys: "⌃⌘V") }
                SettingsRow("Диктовка") { KeysText(keys: Settings.dictationShortcut.title) }
                ForEach(Settings.translations) { item in
                    if let shortcut = item.shortcut {
                        SettingsRow("Перевод: \(Translation.title(item.code))") { KeysText(keys: shortcut.title) }
                    }
                }
                if let shortcut = Settings.selectionShortcut {
                    SettingsRow("Перевод: \(L("Выделенный текст"))") { KeysText(keys: shortcut.title) }
                }
            }
            HStack {
                Spacer()
                Button("Выйти из Nook") { NSApp.terminate(nil) }
            }
        }
    }
}

/// The interface language; a new one needs a restart (macOS picks the language when an app starts).
struct LanguageSection: View {
    @State private var choice = Language.chosen

    var body: some View {
        SettingsGroup("Язык") {
            SettingsPicker("Язык", selection: Binding(get: { choice }, set: { choice = $0; Language.chosen = $0 })) {
                ForEach(Language.allCases) { Text($0.title).tag($0) }
            }
            if choice.resolved != Language.shown {
                SettingsRow("Язык сменится после перезапуска") {
                    Button("Перезапустить Nook") { Language.restartNook() }
                }
            }
        }
    }
}

struct PanelPane: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        let shown = Tab.shown
        SettingsPage(pane: .panel) {
            SettingsGroup("Вкладки", footer: "⌘1–⌘8 открывают вкладки. Календарь — в плитке на «Главной» или ⌘7. Одна вкладка остаётся всегда.") {
                ForEach(Tab.buttons) { tab in
                    SettingsToggle(isOn: state.bind({ Tab.shown.contains(tab) }, { state.setShown(tab.rawValue, $0) })) {
                        Label(tab.title, systemImage: tab.icon)
                    }
                    // One tab stays: the panel needs something to open.
                    .disabled(shown == [tab])
                }
            }
            SettingsGroup("Кнопки в шапке") {
                ForEach(HeaderItem.allCases) { item in
                    SettingsToggle(isOn: state.bind({ item.isShown }, { state.setShown(item.rawValue, $0) })) {
                        Label(item.title, systemImage: item.symbol)
                    }
                }
            }
        }
    }
}

struct LauncherPane: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        SettingsPage(pane: .launcher) {
            SettingsGroup {
                SettingsToggle("Поиск в вырезе", isOn: state.bind({ Settings.launcher }, state.setLauncher))
                SettingsRow("Сочетание клавиш") {
                    ShortcutRecorder(shortcut: Settings.launcherShortcut, fallback: .launcher,
                                     onRecording: state.pauseShortcuts,
                                     onChange: { state.setLauncherShortcut($0 ?? .launcher) })
                }
                .disabled(!Settings.launcher)
                if Settings.launcher, let conflict = state.conflict(Settings.launcherShortcut, of: SettingsPane.launcher.id,
                                                                    taken: state.launcherKeyTaken) {
                    WarningLine(text: conflict)
                }
            }
            SettingsGroup("Искать") {
                SettingsToggle("Программы", isOn: state.bind({ Settings.launcherApps }, { Settings.launcherApps = $0 }))
                SettingsToggle("Системные настройки", isOn: state.bind({ Settings.launcherSettings }, { Settings.launcherSettings = $0 }))
                SettingsToggle("Команды Nook", isOn: state.bind({ Settings.launcherCommands }, { Settings.launcherCommands = $0 }))
                SettingsToggle("Файлы (Spotlight)", isOn: state.bind({ Settings.launcherFiles }, { Settings.launcherFiles = $0 }))
                SettingsToggle("Пункты меню программы впереди", isOn: state.bind({ Settings.launcherMenus }, { Settings.launcherMenus = $0 }))
                SettingsToggle("Открытые окна", isOn: state.bind({ Settings.launcherOpenWindows }, { Settings.launcherOpenWindows = $0 }))
                SettingsToggle("Быстрые команды macOS", isOn: state.bind({ Settings.launcherShortcuts }, { Settings.launcherShortcuts = $0 }))
                SettingsToggle("Google и словарь внизу списка",
                               isOn: state.bind({ Settings.launcherFallbacks }, { Settings.launcherFallbacks = $0 }))
            }
            SettingsGroup("Окна") {
                SettingsToggle("Команды для окон: половины, трети, развернуть",
                               isOn: state.bind({ Settings.launcherWindows }, { Settings.launcherWindows = $0 }))
                SettingsRow("Сочетания клавиш") {
                    Button("Как в Rectangle (⌃⌥ + стрелки)") { state.model.launcher.useRectangleShortcuts() }
                }
                .disabled(!Settings.launcherWindows)
            }
            PairsSection(title: "Быстрые ссылки", first: L("имя"), second: "https://…{query}…",
                         load: { Settings.quicklinks }, save: { Settings.quicklinks = $0 })
            PairsSection(title: "Свои команды", first: L("название"), second: L("команда для zsh"),
                         load: { Settings.customCommands }, save: { Settings.customCommands = $0 })
            LauncherItemsSection(state: state, launcher: state.model.launcher)
            SettingsGroup {
                SettingsRow("История запусков") {
                    Button("Очистить") { state.model.launcher.clearHistory() }
                }
            }
        }
    }
}

/// Name + text rows (quicklinks, commands), saved when a field loses focus.
struct PairsSection: View {
    let title: LocalizedStringKey
    let first: String
    let second: String
    let load: () -> [[String]]
    let save: ([[String]]) -> Void
    @State private var rows: [[String]] = []

    var body: some View {
        SettingsGroup(title) {
            ForEach(rows.indices, id: \.self) { index in
                SettingsLine {
                    HStack(spacing: 8) {
                        TextField(first, text: binding(index, 0), prompt: Text(first)).labelsHidden().frame(width: 110)
                        TextField(second, text: binding(index, 1), prompt: Text(second)).labelsHidden()
                            .font(.system(size: 12, design: .monospaced))
                        Button { rows.remove(at: index); save(rows) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
            }
            SettingsLine { Button("Добавить") { rows.append(["", ""]) } }
        }
        .onAppear { rows = load() }
    }

    private func binding(_ row: Int, _ column: Int) -> Binding<String> {
        Binding(get: { rows.indices.contains(row) ? rows[row][column] : "" }, set: { value in
            guard rows.indices.contains(row) else { return }
            rows[row][column] = value
            save(rows.filter { !$0[0].trimmingCharacters(in: .whitespaces).isEmpty && !$0[1].isEmpty })
        })
    }
}

/// Every app, pane and command with its alias and own shortcut. Hundreds of rows: they are built lazily, only
/// the ones that scroll into view (each has a text field and a shortcut recorder).
struct LauncherItemsSection: View {
    @ObservedObject var state: SettingsState
    @ObservedObject var launcher: Launcher
    @State private var filter = ""
    @State private var revision = 0

    var body: some View {
        let _ = revision
        let aliases = Settings.launcherAliases
        let keys = Settings.launcherHotkeys
        let typed = Launcher.fold(filter)
        let items = launcher.everything.filter { typed.isEmpty || Launcher.fold($0.title).contains(typed) }
        SettingsGroup("Псевдонимы и сочетания") {
            SettingsLine {
                TextField("Найти программу или команду", text: $filter, prompt: Text("Найти программу или команду"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
            }
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    let shortcut = keys[item.id].flatMap(Shortcut.init(stored:))
                    SettingsLine {
                        HStack(spacing: 10) {
                            LaunchIcon(item: item, icon: launcher.icon(for: item), size: 20)
                            Text(item.title).lineLimit(1)
                            Spacer(minLength: 8)
                            AliasField(alias: aliases[item.id] ?? "") { launcher.setAlias($0, for: item.id); revision += 1 }
                            ShortcutRecorder(shortcut: shortcut, fallback: nil, onRecording: state.pauseShortcuts,
                                             onChange: { state.setItemShortcut($0, for: item.id); revision += 1 })
                            if let shortcut, let conflict = state.conflict(shortcut, of: item.id,
                                                                           taken: launcher.takenHotkeys.contains(item.id)) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Tone.attention)
                                    .help(conflict)
                            }
                        }
                    }
                }
            }
        }
        .onAppear { launcher.indexIfNeeded() }
    }
}

/// Saved when the field loses focus or on ↩; trimmed, blank means none.
struct AliasField: View {
    let alias: String
    let save: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("псевдоним", text: $text, prompt: Text("псевдоним"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 96)
            .focused($focused)
            .onAppear { text = alias }
            .onChange(of: alias) { _, new in if !focused { text = new } }
            .onSubmit { save(text) }
            .onChange(of: focused) { _, now in if !now { save(text) } }
    }
}

struct AIPane: View {
    @ObservedObject var assistant: Assistant
    @State private var provider = Settings.aiProvider
    @State private var tested: String?

    var body: some View {
        SettingsPage(pane: .ai) {
            SettingsGroup("Кто отвечает") {
                SettingsPicker("Отвечает", selection: $provider) {
                    ForEach(AIProvider.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: provider) { _, new in Settings.aiProvider = new; tested = nil }
                switch provider {
                case .claudeCode: ClaudeCodeRow()
                case .anthropic:
                    ClaudeKeyRow()
                    SettingsPicker("Модель", selection: Binding(get: { Settings.aiModel }, set: { Settings.aiModel = $0; tested = nil })) {
                        ForEach(Assistant.models, id: \.0) { Text($0.1).tag($0.0) }
                    }
                case .apple:
                    SettingsRow("Модель Apple") {
                        StatusText(ok: Assistant.appleStatus == nil, yes: L("Готова"), no: Assistant.appleStatus ?? "")
                    }
                }
                SettingsRow("Проверка") {
                    HStack(spacing: 8) {
                        if let tested { Text(tested).foregroundStyle(.secondary).lineLimit(1) }
                        if assistant.working { ProgressView().controlSize(.small) }
                        Button("Проверить") {
                            tested = nil
                            assistant.ask(L("Ответь одним словом: столица Франции?"), title: L("Проверка")) { result in
                                switch result {
                                case .success(let text): tested = "✓ " + text.trimmingCharacters(in: .whitespacesAndNewlines)
                                case .failure(let error): tested = "✗ " + error.localizedDescription
                                }
                            }
                        }
                        .disabled(assistant.working || !assistant.isReady)
                    }
                }
            }
            SettingsGroup("Действия с выделенным текстом") {
                ForEach(AIAction.allCases, id: \.self) { action in
                    SettingsLine { Label(action.title, systemImage: action.symbol).font(.system(size: 13)) }
                }
            }
        }
    }
}

/// Whether Claude Code is on this Mac: questions and translations go through the person's subscription.
struct ClaudeCodeRow: View {
    var body: some View {
        SettingsRow("Claude Code") {
            StatusText(ok: Assistant.claudeBinary != nil, yes: L("Найден"), no: L("Не установлен"))
        }
    }
}

/// The API key, one for questions and translations.
struct ClaudeKeyRow: View {
    @State private var key = ""
    @State private var hasKey = Keychain.exists("anthropic")

    var body: some View {
        SettingsRow("Ключ API") {
            HStack(spacing: 8) {
                SecureField(hasKey ? L("сохранён в Связке ключей") : "sk-ant-…", text: $key)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                Button("Сохранить") {
                    Keychain.save(key.trimmingCharacters(in: .whitespaces), for: "anthropic")
                    hasKey = Keychain.exists("anthropic")
                    key = ""
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                if hasKey {
                    Button { Keychain.save(nil, for: "anthropic"); hasKey = false } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Удалить ключ")
                }
            }
            // Without it a short label ("Save") lost its room to the empty space of the row.
            .fixedSize()
        }
    }
}

struct ClipboardPane: View {
    @ObservedObject var state: SettingsState
    @State private var ignored = Settings.clipboardIgnoredApps
    /// App names are looked up once, not on every redraw (it touches the disk).
    @State private var names: [String: String] = [:]

    var body: some View {
        SettingsPage(pane: .clipboard) {
            SettingsGroup {
                SettingsPicker("Хранить записи", selection: state.bind({ Settings.clipboardKeepDays }, {
                    Settings.clipboardKeepDays = $0
                    state.model.clipboard.applyKeepTime()
                })) {
                    Text("Всегда (до 300)").tag(0)
                    Text("1 день").tag(1)
                    Text("7 дней").tag(7)
                    Text("30 дней").tag(30)
                    Text("90 дней").tag(90)
                    Text("1 год").tag(365)
                }
                SettingsRow("Открыть буфер") { KeysText(keys: "⌃⌘V") }
            }
            SettingsGroup("Не записывать из программ", footer: "Пароли из менеджеров паролей не записываются никогда.") {
                ForEach(ignored, id: \.self) { id in
                    SettingsRow(names[id] ?? id) {
                        Button { ignored.removeAll { $0 == id }; Settings.clipboardIgnoredApps = ignored } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                SettingsLine { Button("Добавить программу…") { addApp() } }
            }
        }
        .onAppear { names = Dictionary(uniqueKeysWithValues: ignored.map { ($0, Self.name($0)) }) }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
              !ignored.contains(id) else { return }
        ignored.append(id)
        names[id] = Self.name(id)
        Settings.clipboardIgnoredApps = ignored
    }

    private static func name(_ id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

struct SnippetsPane: View {
    @ObservedObject var state: SettingsState
    @ObservedObject var snippets: Snippets
    @State private var editing: Snippet?
    @State private var original: Snippet?

    var body: some View {
        SettingsPage(pane: .snippets) {
            SettingsGroup {
                SettingsToggle("Раскрывать ключевые слова в любой программе", isOn: state.bind({ Settings.snippets }, {
                    Settings.snippets = $0
                    if $0 && !AXIsProcessTrusted() { state.askAccessibility() }
                    snippets.apply()
                }))
                if Settings.snippets && !state.accessibility {
                    SettingsRow("Нужен Универсальный доступ") { Button("Открыть…") { state.askAccessibility() } }
                }
            }
            if let draft = editing {
                SnippetEditor(snippet: draft, isNew: original == nil) { saved in
                    if let saved { snippets.save(saved, replacing: original) }
                    editing = nil
                    original = nil
                }
            } else {
                SettingsGroup("Сниппеты") {
                    if snippets.all.isEmpty { SettingsLine { Text("Пока нет сниппетов").foregroundStyle(.secondary) } }
                    ForEach(snippets.all) { snippet in
                        SettingsLine {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(snippet.name).lineLimit(1)
                                    Text(snippet.text.replacingOccurrences(of: "\n", with: " ⏎ "))
                                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if !snippet.keyword.isEmpty {
                                    Text(snippet.keyword).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Button("Изменить") { original = snippet; editing = snippet }
                                Button { snippets.delete(snippet) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).help("В корзину")
                            }
                            .opacity(snippet.enabled ? 1 : 0.5)
                        }
                    }
                    SettingsLine {
                        HStack {
                            Button("Новый сниппет") {
                                original = nil
                                editing = Snippet(file: Snippet.folder.appendingPathComponent("new.md"), name: "", keyword: "", text: "")
                            }
                            Spacer()
                            Button("Показать папку") {
                                try? FileManager.default.createDirectory(at: Snippet.folder, withIntermediateDirectories: true)
                                NSWorkspace.shared.activateFileViewerSelecting([Snippet.folder])
                            }
                        }
                    }
                }
            }
        }
        .onAppear { snippets.load() }
    }
}

struct SnippetEditor: View {
    @State var snippet: Snippet
    let isNew: Bool
    /// nil: cancelled.
    let done: (Snippet?) -> Void

    private static let placeholders: [(String, String)] = [
        (L("Буфер обмена"), "{clipboard}"), (L("Дата"), "{date}"), (L("Время"), "{time}"), (L("Дата и время"), "{datetime}"),
        (L("День недели"), "{day}"), (L("Дата в своём формате"), "{date format=\"dd.MM.yyyy\"}"),
        (L("Время через 1 час"), "{time offset=\"+1h\"}"), ("UUID", "{uuid}"), (L("Место курсора"), "{cursor}"),
    ]

    var body: some View {
        SettingsGroup(verbatim: isNew ? L("Новый сниппет") : snippet.name) {
            SettingsLine { TextField("Название", text: $snippet.name).textFieldStyle(.roundedBorder) }
            SettingsLine { TextField("Ключевое слово, например ;sig", text: $snippet.keyword).textFieldStyle(.roundedBorder) }
            SettingsToggle("Включён", isOn: $snippet.enabled)
            SettingsLine {
                TextEditor(text: $snippet.text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.05)))
                    .frame(minHeight: 120)
            }
            SettingsLine {
                HStack {
                    Menu("Вставить…") {
                        ForEach(Self.placeholders, id: \.1) { item in
                            Button(item.0) { snippet.text += item.1 }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Button("Отмена") { done(nil) }
                    Button(isNew ? L("Создать") : L("Сохранить")) { done(snippet) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(snippet.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

/// Everything that comes out of the notch: app notifications, the volume and Focus flashes, an overloaded Mac.
struct NotificationsPane: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        SettingsPage(pane: .notifications) {
            SettingsGroup("Уведомления программ") {
                SettingsToggle("Показывать уведомления в вырезе",
                               isOn: state.bind({ Settings.notificationIslands }, { Settings.notificationIslands = $0 }))
                SettingsToggle("Показывать текст уведомлений",
                               isOn: state.bind({ Settings.notificationText }, { Settings.notificationText = $0 }))
                    .disabled(!Settings.notificationIslands)
                SettingsRow("Полный доступ к диску", subtitle: "Нужен, чтобы видеть уведомления и режимы фокуса") {
                    HStack(spacing: 10) {
                        StatusText(ok: state.fullDiskAccess, yes: L("Разрешён"), no: L("Нет доступа"))
                        if !state.fullDiskAccess { Button("Открыть…") { state.openFullDiskAccess() } }
                    }
                }
            }
            SettingsGroup("Скрытые программы", footer: "Скрыть программу: правый щелчок по её уведомлению в вырезе.") {
                if state.mutedApps.isEmpty {
                    SettingsLine { Text("Нет скрытых программ").foregroundStyle(.secondary) }
                }
                ForEach(state.mutedApps) { app in
                    SettingsRow(app.name) {
                        Button("Показывать") { state.unmute(app.id) }
                    }
                }
            }
            SettingsGroup("Вспышки в вырезе") {
                SettingsToggle("Громкость и яркость", subtitle: "Вместо системного окна громкости", isOn: state.bind({ Settings.volumeHUD }, {
                    Settings.volumeHUD = $0
                    state.model.volume.apply()
                }))
                if Settings.volumeHUD {
                    SettingsRow("Системное окно громкости") {
                        if state.model.volume.hasKeys {
                            StatusText(ok: true, yes: L("Скрыто"), no: "")
                        } else {
                            Button("Скрыть…") {
                                if AXIsProcessTrusted() { state.model.volume.apply() } else { state.askAccessibility() }
                            }
                        }
                    }
                }
                SettingsToggle("«Не беспокоить» и другие режимы", isOn: state.bind({ Settings.focusHUD }, { Settings.focusHUD = $0 }))
                if Settings.focusHUD && !state.fullDiskAccess {
                    SettingsRow("Нужен полный доступ к диску") {
                        Button("Открыть настройки…") { state.openFullDiskAccess() }
                    }
                }
            }
            SettingsGroup("Нагрузка на Mac") {
                SettingsToggle("Процессы, которые грузят Mac", isOn: state.bind({ Settings.processWatch }, { Settings.processWatch = $0 }))
                ForEach(Settings.ignoredProcesses.sorted(), id: \.self) { name in
                    SettingsRow(name) {
                        Button("Снова следить") { state.unignore(name) }
                    }
                }
            }
        }
    }
}

struct DictationPane: View {
    @ObservedObject var state: SettingsState
    @ObservedObject var dictation: Dictation

    var body: some View {
        let selected = Settings.dictationModel
        SettingsPage(pane: .dictation) {
            SettingsGroup {
                SettingsToggle("Включить диктовку", subtitle: "Говорите, пока держите сочетание: текст появится там, где курсор",
                               isOn: state.bind({ Settings.dictation }, state.setDictation))
                if Settings.dictation && !state.accessibility {
                    SettingsRow("Нужен Универсальный доступ", subtitle: "Без него Nook не слышит сочетание и не вставляет текст") {
                        Button("Открыть…") { state.askAccessibility() }
                    }
                }
            }
            SettingsGroup("Модель") {
                SettingsPicker("Модель", subtitle: selected.detail, selection: state.bind({ Settings.dictationModel }, {
                    Settings.dictationModel = $0
                    dictation.unload()
                })) {
                    ForEach(ParakeetModel.allCases) { model in
                        Text(verbatim: "\(model.title) · \(model.engine) · \(Self.size(model.downloadSize))").tag(model)
                            .disabled(!model.isSupported)
                    }
                }
                modelStatus(selected)
                if selected == .nemotron {
                    // A named language is more accurate than the model's own guess.
                    SettingsPicker("Язык речи", selection: state.bind({ Settings.dictationLanguage }, { Settings.dictationLanguage = $0 })) {
                        Text("Определять самой").tag("auto")
                        Text(verbatim: "Русский").tag("ru")
                        Text(verbatim: "Українська").tag("uk")
                        Text(verbatim: "English").tag("en")
                        Text(verbatim: "Deutsch").tag("de")
                    }
                }
                if let error = dictation.downloadError { SettingsLine { NoteText(note: .init(ok: false, text: error)) } }
                SettingsPicker("Выгружать модель из памяти", selection: state.bind({ Settings.dictationUnloadMinutes }, {
                    Settings.dictationUnloadMinutes = $0
                })) {
                    Text("Через 5 мин").tag(5)
                    Text("Через 15 мин").tag(15)
                    Text("Через 1 час").tag(60)
                    Text("Никогда").tag(0)
                }
            }
            SettingsGroup("Управление") {
                SettingsRow("Сочетание клавиш") {
                    ShortcutRecorder(shortcut: Settings.dictationShortcut, fallback: .dictation, modifierAlone: true,
                                     onRecording: state.pauseShortcuts,
                                     onChange: { state.setDictationShortcut($0 ?? .dictation) })
                }
                if Settings.dictation, let conflict = state.conflict(Settings.dictationShortcut, of: SettingsPane.dictation.id,
                                                                     taken: dictation.shortcutTaken) {
                    WarningLine(text: conflict)
                }
                SettingsPicker("Как включать", selection: state.bind({ Settings.dictationMode }, { Settings.dictationMode = $0 })) {
                    ForEach(Dictation.Mode.allCases) { Text($0.title(for: Settings.dictationShortcut)).tag($0) }
                }
                SoundPicker(title: "Звук в начале", sound: state.bind({ Settings.dictationStartSound }, { Settings.dictationStartSound = $0 }))
                SoundPicker(title: "Звук в конце", sound: state.bind({ Settings.dictationEndSound }, { Settings.dictationEndSound = $0 }))
                SettingsToggle("Приглушать звук до 5 % во время записи", isOn: state.bind({ Settings.dictationDuck }, { Settings.dictationDuck = $0 }))
            }
            SettingsGroup("Ввод") {
                SettingsPicker("Микрофон", selection: state.bind({ Settings.dictationMicrophone }, { Settings.dictationMicrophone = $0 })) {
                    Text("Как в системе").tag(String?.none)
                    ForEach(Dictation.microphones) { Text($0.name).tag(Optional($0.id)) }
                }
                SettingsToggle("Вставлять в активное приложение", isOn: state.bind({ Settings.dictationPaste }, { Settings.dictationPaste = $0 }))
                SettingsToggle("Подстраивать заглавную букву и пробел",
                               isOn: state.bind({ Settings.dictationSmartCase }, { Settings.dictationSmartCase = $0 }))
                SettingsRow("Микрофон", subtitle: "Доступ macOS") {
                    HStack(spacing: 10) {
                        StatusText(ok: state.microphone == .authorized, yes: L("Разрешён"),
                                   no: state.microphone == .notDetermined ? L("Спросит при первой записи") : L("Нет доступа"))
                        if state.microphone == .denied || state.microphone == .restricted {
                            Button("Открыть…") { state.openMicrophone() }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func modelStatus(_ model: ParakeetModel) -> some View {
        let _ = dictation.installs
        if let download = dictation.download, download.model == model {
            SettingsRow(download.preparing ? L("Готовлю модель для этого Mac…") : L("Скачиваю \(Self.size(download.done)) из \(Self.size(download.total))")) {
                HStack(spacing: 10) {
                    if download.preparing {
                        ProgressView().controlSize(.small)
                    } else {
                        ProgressView(value: Double(download.done), total: Double(max(download.total, 1))).frame(width: 120)
                        Button("Отмена") { dictation.cancelDownload() }
                    }
                }
            }
        } else if model.isInstalled {
            SettingsRow("Установлена") {
                HStack(spacing: 10) {
                    Text("\(Self.size(model.downloadSize)) на диске").foregroundStyle(.secondary)
                    Button("Удалить") { dictation.delete(model) }
                }
            }
        } else {
            SettingsRow(model.isSupported ? L("Не скачана") : L("Нужна macOS 15")) {
                Button("Скачать") { dictation.startDownload(model) }
                    .disabled(!model.isSupported || dictation.download != nil)
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The languages one can speak into, each with its own shortcut, the two for a selected text, and who translates
/// (`Dictation`, `SelectedText`, `Translator`).
struct TranslationPane: View {
    @ObservedObject var state: SettingsState
    @ObservedObject var dictation: Dictation
    @State private var provider = Settings.translationProvider
    /// The language added last: its shortcut is recorded at once.
    @State private var added: String?
    /// A combination that was not accepted for this owner (`SettingsState.conflict`): something in Nook already has it.
    @State private var refused: (owner: String, shortcut: Shortcut)?

    var body: some View {
        SettingsPage(pane: .translation) {
            SettingsGroup("Языки", footer: "Нажмите сочетание, скажите и нажмите его ещё раз или ↩. Или держите его, пока говорите. Esc отменяет.") {
                ForEach(Settings.translations) { item in
                    row(item)
                    if let conflict = conflict(item.shortcut, of: item.code, taken: dictation.languagesTaken.contains(item.code)) {
                        WarningLine(text: conflict)
                    }
                }
                SettingsLine { addMenu }
            }
            SettingsGroup("Выделенный текст", footer: "Выделите текст в любой программе и нажмите сочетание: перевод появится в вырезе. Нажмите ещё раз или Esc, чтобы закрыть его.") {
                SettingsRow("Сочетание клавиш") {
                    ShortcutRecorder(shortcut: Settings.selectionShortcut, fallback: nil, onRecording: state.pauseShortcuts,
                                     onChange: { shortcut in
                                         let accepted = state.setSelectionShortcut(shortcut)
                                         refused = accepted ? nil : shortcut.map { (selection, $0) }
                                     })
                }
                if let conflict = conflict(Settings.selectionShortcut, of: selection, taken: state.selectionKeyTaken) {
                    WarningLine(text: conflict)
                }
                SettingsPicker("Мой язык", subtitle: L("На него переводится текст на любом другом языке"),
                               selection: state.bind({ Settings.selectionHome }, { Settings.selectionHome = $0 })) { languages }
                SettingsPicker("Второй язык", subtitle: L("На него переводится текст на моём языке"),
                               selection: state.bind({ Settings.selectionOther }, { Settings.selectionOther = $0 })) { languages }
            }
            if !Settings.dictationModel.isInstalled || !state.accessibility {
                SettingsGroup {
                    if !Settings.dictationModel.isInstalled {
                        SettingsRow("Модель речи не скачана", subtitle: "Речь распознаёт та же модель, что и в диктовке") {
                            Button("Диктовка…") { state.pane = .dictation }
                        }
                    }
                    if !state.accessibility {
                        SettingsRow("Нужен Универсальный доступ", subtitle: "Без него Nook не вставит готовый текст и не прочтёт выделенный") {
                            Button("Открыть…") { state.askAccessibility() }
                        }
                    }
                }
            }
            SettingsGroup("Кто переводит", footer: "Голос остаётся на этом Mac, в Claude уходит текст. Говорить можно на европейских языках, с моделью «Живая» — и на многих других.") {
                SettingsPicker("Переводит", selection: $provider) {
                    ForEach([AIProvider.claudeCode, .anthropic]) { Text($0.title).tag($0) }
                }
                .onChange(of: provider) { _, new in Settings.translationProvider = new }
                if provider == .claudeCode { ClaudeCodeRow() } else { ClaudeKeyRow() }
                SettingsPicker("Модель", subtitle: L("Haiku быстрее, но чаще ошибается. Opus точнее, но медленнее"),
                               selection: state.bind({ Settings.translationModel }, { Settings.translationModel = $0 })) {
                    ForEach(Assistant.models, id: \.0) { Text($0.1).tag($0.0) }
                }
            }
        }
    }

    private func row(_ item: Translation) -> some View {
        let name = Translation.ownName(item.code), title = Translation.title(item.code)
        return SettingsLine {
            HStack(spacing: 10) {
                Text(Translation.flag(item.code)).font(.system(size: 20)).frame(width: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 13))
                    if title != name { Text(title).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 12)
                ShortcutRecorder(shortcut: item.shortcut, fallback: item.shortcut, recordsAtOnce: added == item.code,
                                 onRecording: state.pauseShortcuts,
                                 onChange: { shortcut in
                                     guard let shortcut else { return }
                                     refused = state.setTranslationShortcut(shortcut, for: item.code) ? nil : (item.code, shortcut)
                                 })
                Button { state.removeTranslation(item.code) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("Убрать язык")
            }
            // A name without a second line keeps the row as tall as the others.
            .frame(minHeight: 32)
        }
    }

    private var addMenu: some View {
        let used = Set(Settings.translations.map(\.code))
        return Menu {
            ForEach(Translation.all.filter { !used.contains($0.code) }, id: \.code) { language in
                Button { added = language.code; refused = nil; state.addTranslation(language.code) } label: {
                    Text(verbatim: "\(Translation.flag(language.code)) \(language.title)")
                }
            }
        } label: {
            Label("Добавить язык", systemImage: "plus")
        }
        .fixedSize()
    }

    private let selection = SettingsPane.translation.id

    private var languages: some View {
        ForEach(Translation.all, id: \.code) { Text(verbatim: "\(Translation.flag($0.code)) \($0.title)").tag($0.code) }
    }

    /// Why a combination was not accepted, or why the one in use does not work any more.
    private func conflict(_ shortcut: Shortcut?, of owner: String, taken: Bool) -> String? {
        if let refused, refused.owner == owner,
           let conflict = state.conflict(refused.shortcut, of: owner, taken: false) { return conflict }
        return shortcut.flatMap { state.conflict($0, of: owner, taken: taken) }
    }
}

/// A system sound or none; picking one plays it.
struct SoundPicker: View {
    let title: LocalizedStringKey
    @Binding var sound: String

    var body: some View {
        SettingsPicker(title, selection: Binding(get: { sound }, set: { sound = $0; Dictation.play($0) })) {
            Text("Без звука").tag("")
            Divider()
            ForEach(Dictation.sounds, id: \.self) { Text($0).tag($0) }
        }
    }
}

struct AgentsPane: View {
    @ObservedObject var state: SettingsState
    @ObservedObject var agents: AgentHub
    @ObservedObject var t3: T3Code

    var body: some View {
        SettingsPage(pane: .agents) {
            SettingsGroup("Подключение") {
                SettingsRow("Claude Code и Codex", subtitle: "Хук Nook в ~/.claude/settings.json и ~/.codex/hooks.json") {
                    HStack(spacing: 10) {
                        StatusText(ok: agents.hooksInstalled, yes: L("Подключены"), no: L("Не подключены"))
                        Button(agents.hooksInstalled ? L("Подключить заново") : L("Подключить")) { state.connectAgents() }
                    }
                }
                if let note = state.agentsNote { SettingsLine { NoteText(note: note) } }
                SettingsRow("T3 Code", subtitle: "Треды, сабагенты и вопросы. Nook только читает базу T3 Code на этом Mac") {
                    HStack(spacing: 10) {
                        switch t3.state {
                        case .off: EmptyView()
                        case .missing: Text(L("Не установлен")).font(.system(size: 12.5)).foregroundStyle(.secondary)
                        case .stopped: Text(L("T3 Code закрыт")).font(.system(size: 12.5)).foregroundStyle(.secondary)
                        case .unreadable, .reading:
                            StatusText(ok: t3.state == .reading, yes: L("Подключён"), no: L("База не читается, работают хуки"))
                        }
                        Toggle("", isOn: state.bind({ Settings.t3Code }, { Settings.t3Code = $0; t3.poll() }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
            SettingsGroup("Сессии") {
                SettingsToggle("Звук, когда агент закончил", isOn: state.bind({ Settings.agentDoneSound }, { Settings.agentDoneSound = $0 }))
                SettingsPicker("Убирать завершённые сессии через",
                               selection: state.bind({ Int(Settings.finishedSessionTTL / 60) }, { Settings.finishedSessionTTL = Double($0 * 60) })) {
                    ForEach([2, 10, 30, 60], id: \.self) { Text("\($0) мин").tag($0) }
                }
            }
            SettingsGroup("Терминал") {
                SettingsRow("Капли для долгих команд (zsh)", subtitle: "Команда шла дольше 20 секунд — капля, когда она закончится") {
                    if state.shellConnected {
                        StatusText(ok: true, yes: L("Подключено"), no: "")
                    } else {
                        Button("Подключить") { state.connectShell() }
                    }
                }
                if let note = state.shellNote { SettingsLine { NoteText(note: note) } }
            }
        }
    }
}

struct PrivacyPane: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        SettingsPage(pane: .privacy) {
            SettingsGroup("Разрешения macOS") {
                permission(L("Универсальный доступ"), L("Диктовка, вставка, сниппеты, клавиши громкости"),
                           granted: state.accessibility, open: state.askAccessibility)
                if !state.accessibility {
                    // After Nook's signing changed, the switch in System Settings stays on for the old signature.
                    SettingsLine {
                        Text("Nook в списке уже включён, а здесь «Нет доступа»? macOS помнит старую подпись: удалите Nook из списка кнопкой «−» и включите снова.")
                            .font(.system(size: 11.5)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                permission(L("Полный доступ к диску"), L("Уведомления программ и режимы фокуса в вырезе"),
                           granted: state.fullDiskAccess, open: state.openFullDiskAccess)
                permission(L("Микрофон"), L("Диктовка"), granted: state.microphone == .authorized, open: state.openMicrophone)
            }
            SettingsGroup("Приватность") {
                SettingsToggle("Скрывать Nook на скриншотах и при показе экрана",
                               isOn: state.bind({ Settings.hideFromCapture }, state.setHideFromCapture))
                SettingsRow("Данные Nook", subtitle: "Буфер, заметки, полка и настройки") {
                    Button("Показать в Finder") { state.showData() }
                }
            }
        }
    }

    private func permission(_ title: String, _ purpose: String, granted: Bool, open: @escaping () -> Void) -> some View {
        SettingsRow(title, subtitle: purpose) {
            HStack(spacing: 10) {
                StatusText(ok: granted, yes: L("Разрешён"), no: L("Нет доступа"))
                if !granted { Button("Открыть…", action: open) }
            }
        }
    }
}

struct UpdatesPane: View {
    @ObservedObject var state: SettingsState

    var body: some View {
        SettingsPage(pane: .updates) {
            SettingsGroup {
                SettingsLine {
                    HStack(spacing: 14) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 52, height: 52)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Nook \(Updater.version)").font(.system(size: 17, weight: .semibold))
                            Text(statusLine).font(.system(size: 12)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if let version = state.model.updater.readyVersion {
                            Button { state.model.updater.install() } label: { Text(L("Установить 1.\(version)")).frame(minWidth: 110) }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button { state.checkUpdates() } label: {
                                if state.checking {
                                    ProgressView().controlSize(.small).frame(width: 110)
                                } else {
                                    Text("Проверить сейчас").frame(minWidth: 110)
                                }
                            }
                            .disabled(state.checking)
                        }
                    }
                    .padding(.vertical, 4)
                }
                SettingsToggle("Проверять автоматически", isOn: state.bind({ Settings.autoUpdate }, { Settings.autoUpdate = $0 }))
            }
            SettingsGroup {
                SettingsRow("Все версии и что нового") {
                    Link("Открыть на GitHub", destination: URL(string: "https://github.com/\(Updater.repo)/releases")!)
                }
            }
        }
    }

    private var statusLine: String {
        if state.checking { return L("Проверяю…") }
        var text = state.updateText.isEmpty
            ? (Settings.autoUpdate ? L("Nook сам проверит обновления.") : L("Автоматическая проверка выключена."))
            : state.updateText
        if let checkedAt = state.checkedAt { text += L(" Проверено \(Format.when(checkedAt)).") }
        return text
    }
}

// MARK: Thanks

/// The author's USDT addresses. Checked against the QR codes from the wallet (2026-11-06).
enum Wallet: String, CaseIterable, Identifiable {
    case tron, ethereum

    var id: String { rawValue }

    var address: String {
        switch self {
        case .tron: "TDQnp3XjR1yjFhDTxUfhgRAA9YuoitR9vd"
        case .ethereum: "0x64aF41413b60d36eBf0148eA303AC3087301b2e8"
        }
    }

    var tab: String {
        switch self {
        case .tron: "TRON · TRC-20"
        case .ethereum: "Ethereum · ERC-20"
        }
    }

    var network: String {
        switch self {
        case .tron: "TRON"
        case .ethereum: "Ethereum"
        }
    }

    /// Black modules on white, one pixel per module (draw with `.interpolation(.none)`).
    var qrCode: NSImage? { Self.codes[self] ?? nil }

    private static let codes: [Wallet: NSImage?] = Dictionary(uniqueKeysWithValues: allCases.map { ($0, qr($0.address)) })

    private static func qr(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}

struct ThanksPane: View {
    @State private var wallet = Wallet.tron
    @State private var copied = false

    var body: some View {
        SettingsPage(pane: .thanks) {
            SettingsGroup(footer: "Nook бесплатный. Если он вам помогает, можно поблагодарить автора в USDT.") {
                SettingsLine {
                    Picker("Сеть", selection: $wallet) {
                        ForEach(Wallet.allCases) { Text($0.tab).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                SettingsLine {
                    HStack(alignment: .top, spacing: 18) {
                        qr
                        VStack(alignment: .leading, spacing: 10) {
                            Text("USDT · сеть \(wallet.network)").font(.system(size: 13, weight: .semibold))
                            Text(wallet.address)
                                .font(.system(size: 12.5, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Button(action: copy) {
                                Label(copied ? L("Скопировано") : L("Скопировать адрес"), systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                            Label("Только USDT и только через сеть \(wallet.network), иначе перевод пропадёт.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Tone.attention)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            SettingsGroup("Ещё можно помочь") {
                SettingsRow("Звезда на GitHub") {
                    Link("Открыть репозиторий", destination: URL(string: "https://github.com/\(Updater.repo)")!)
                }
                SettingsRow("Ошибка или идея") {
                    Link("Написать", destination: URL(string: "https://github.com/\(Updater.repo)/issues/new/choose")!)
                }
            }
        }
        .onChange(of: wallet) { copied = false }
    }

    @ViewBuilder private var qr: some View {
        if let image = wallet.qrCode {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 132, height: 132)
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.black.opacity(0.08)))
                .accessibilityLabel("QR-код адреса в сети \(wallet.network)")
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(wallet.address, forType: .string)
        copied = true
        let shown = wallet
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if wallet == shown { copied = false } }
    }
}
