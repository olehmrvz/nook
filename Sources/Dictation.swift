import AppKit
import AVFoundation
import CoreAudio
import SwiftUI

extension Settings {
    private static var defaults: UserDefaults { .standard }

    static var dictation: Bool {
        get { defaults.bool(forKey: "dictation") }
        set { defaults.set(newValue, forKey: "dictation") }
    }
    /// One modifier key alone (watched by an event tap) or a combination / F-key (a Carbon hot key).
    static var dictationShortcut: Shortcut {
        get {
            if let code = defaults.object(forKey: "dictationKeyCode") as? Int,
               let modifiers = defaults.object(forKey: "dictationModifiers") as? Int {
                return Shortcut(keyCode: UInt32(code), modifiers: UInt32(modifiers))
            }
            // The first version stored one of five presets by name.
            let code: UInt32? = switch defaults.string(forKey: "dictationKey") {
            case "rightCommand": 54
            case "rightControl": 62
            case "rightShift": 60
            case "fn": 63
            default: nil
            }
            return code.map { Shortcut(keyCode: $0, modifiers: 0) } ?? .dictation
        }
        set {
            defaults.set(Int(newValue.keyCode), forKey: "dictationKeyCode")
            defaults.set(Int(newValue.modifiers), forKey: "dictationModifiers")
            defaults.removeObject(forKey: "dictationKey")
        }
    }
    static var dictationMode: Dictation.Mode {
        get { Dictation.Mode(rawValue: defaults.string(forKey: "dictationMode") ?? "") ?? .hold }
        set { defaults.set(newValue.rawValue, forKey: "dictationMode") }
    }
    static var dictationModel: ParakeetModel {
        get { ParakeetModel(rawValue: defaults.string(forKey: "dictationModel") ?? "") ?? .ultra }
        set { defaults.set(newValue.rawValue, forKey: "dictationModel") }
    }
    /// What the streaming model (Живая) listens for: "auto", or "ru", "uk", "en", "de". A named language is more
    /// accurate: with "auto" a Ukrainian start can come out in Russian.
    static var dictationLanguage: String {
        get { defaults.string(forKey: "dictationLanguage") ?? "auto" }
        set { defaults.set(newValue, forKey: "dictationLanguage") }
    }
    /// A system sound by name (`/System/Library/Sounds`), "" for none. The first version had one switch for both.
    static var dictationStartSound: String {
        get { defaults.string(forKey: "dictationStartSound") ?? (oldSoundsSwitch ? "Tink" : "") }
        set { defaults.set(newValue, forKey: "dictationStartSound") }
    }
    static var dictationEndSound: String {
        get { defaults.string(forKey: "dictationEndSound") ?? (oldSoundsSwitch ? "Pop" : "") }
        set { defaults.set(newValue, forKey: "dictationEndSound") }
    }
    private static var oldSoundsSwitch: Bool { defaults.object(forKey: "dictationSounds") as? Bool ?? true }
    /// Other sound goes down to 5 % while the microphone is on.
    static var dictationDuck: Bool {
        get { defaults.object(forKey: "dictationDuck") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "dictationDuck") }
    }
    /// Insert into the app in front; off: only copy the text.
    static var dictationPaste: Bool {
        get { defaults.object(forKey: "dictationPaste") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "dictationPaste") }
    }
    /// First letter and space fitted to the text before the cursor.
    static var dictationSmartCase: Bool {
        get { defaults.object(forKey: "dictationSmartCase") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "dictationSmartCase") }
    }
    /// Core Audio UID of the microphone; nil follows the system's input device.
    static var dictationMicrophone: String? {
        get { defaults.string(forKey: "dictationMicrophone") }
        set { defaults.set(newValue, forKey: "dictationMicrophone") }
    }
    /// The model leaves memory after this many idle minutes; 0 keeps it.
    static var dictationUnloadMinutes: Int {
        get { defaults.object(forKey: "dictationUnloadMinutes") as? Int ?? 15 }
        set { defaults.set(newValue, forKey: "dictationUnloadMinutes") }
    }
}

/// Dictation from the notch: hold a modifier key (or tap it twice), speak, let go; the text goes into the app in
/// front. Recognition runs on this Mac (`ParakeetEngine`); the audio is never saved or sent anywhere.
/// A language's own shortcut does the same, and `Translator` turns the text into that language before it goes in.
final class Dictation: ObservableObject {
    /// `transcribing` lasts until the text is ready, translation included.
    enum Phase: Equatable { case idle, recording, transcribing }

    /// What started the recording: a modifier alone (another key joining it drops the recording), a language's shortcut,
    /// or anything else: a combination, the menu, the search.
    private enum Trigger: Equatable { case modifier, language(String), other }

    enum Mode: String, CaseIterable, Identifiable {
        case hold, toggle
        var id: String { rawValue }
        /// A modifier alone starts on a double tap (a single tap happens by accident); a combination on one press.
        func title(for shortcut: Shortcut) -> String {
            switch self {
            case .hold: L("Удерживать, чтобы говорить")
            case .toggle: shortcut.isModifierOnly ? L("Двойное нажатие — начать") : L("Нажатие — начать и закончить")
            }
        }
    }

    struct Download: Equatable {
        var model: ParakeetModel
        var done: Int64
        var total: Int64
        /// The model is downloaded and is being prepared for the Neural Engine (first time: about 10 s).
        var preparing = false
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var startedAt: Date?
    @Published private(set) var download: Download?
    @Published private(set) var downloadError: String?
    /// The recorded combination is held by another app.
    @Published private(set) var shortcutTaken = false
    /// Languages whose shortcut already works for something else in Nook.
    @Published private(set) var languagesTaken: Set<String> = []
    /// While Settings records a new shortcut: the old one does nothing.
    var paused = false { didSet { apply() } }
    /// Bumped when a model is installed or deleted, so views read `isInstalled` again.
    @Published private(set) var installs = 0
    /// The streaming model's text so far while recording (Живая); empty otherwise. The notch shows it.
    @Published private(set) var liveText = ""
    /// Recording, recognising or putting the clipboard back: no restart for an update now.
    var isBusy: Bool { phase != .idle || TextInsertion.restoring }

    /// The language the speech is being translated into; nil during plain dictation.
    var language: String? { if case .language(let code) = trigger, phase != .idle { code } else { nil } }

    /// On the main thread: something to tell the person; `settings` adds a button to that settings pane.
    var onNotice: ((_ title: String, _ detail: String, _ settings: SettingsPane?) -> Void)?
    /// The level meter in the notch: 0…1, about 12 times a second while recording.
    var onLevel: ((Float) -> Void)?
    /// On the main thread: other sound goes down (true: the key is held for a recording, or the microphone is on) or
    /// comes back; returns the seconds until it is back up.
    var onDuck: ((Bool) -> TimeInterval)?
    private var ducking = false
    /// When the other sound is back up after a recording: the end sound waits for it.
    private var soundBack = Date.distantPast

    /// The engine lives here; loading and recognition never run on the main thread.
    private let queue = DispatchQueue(label: "nook.dictation", qos: .userInitiated)
    private var engine: ParakeetEngine?
    private var engineModel: ParakeetModel?
    /// The streaming model, kept between recordings like `engine` (main thread).
    private var stream: NemotronStream?
    /// The stream the microphone feeds during this recording; read on `audioQueue`, guarded by `lock`.
    private var feeding: NemotronStream?
    private var unloadWork: DispatchWorkItem?
    private var downloader: ParakeetDownload?

    /// Opened and closed on `audioQueue`, never on the main thread: Core Audio once kept the main thread for
    /// minutes inside AVAudioEngine's device lookup, and the whole notch froze.
    private var microphone: AudioInput?
    private let audioQueue = DispatchQueue(label: "nook.dictation.audio", qos: .userInteractive)
    /// Each press gets a number; an answer from the microphone that comes late checks it.
    private var session = 0
    private var openedSession = 0
    /// The microphone did not answer: new presses say so instead of waiting behind it.
    private var microphoneStuck = false
    private let logURL = supportDir.appendingPathComponent("dictation-debug.log")
    private let lock = NSLock()
    private var samples: [Float] = []
    /// A recording can become a translation while it runs (`languagePressed`), and the notch names the language.
    @Published private var trigger = Trigger.other
    private var target: NSRunningApplication?
    private var limit: Timer?
    private let translator = Translator()

    private var watch: CFMachPort?
    private var watchSource: CFRunLoopSource?
    private var keys: CFMachPort?
    private var keysSource: CFRunLoopSource?
    private var keyDownAt: Date?
    private var chord = false
    private var lastTap: Date?
    private var holdWork: DispatchWorkItem?

    static let maxSeconds: TimeInterval = 300

    func start() {
        apply()
        // Accessibility granted later (System Settings): the key works at once, no restart needed.
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"),
                                                            object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.apply() }
        }
    }

    /// After a settings change: watch the key or stop watching, drop the model when dictation is off.
    func apply() {
        let on = Settings.dictation && !paused
        let shortcut = Settings.dictationShortcut
        if on && shortcut.isModifierOnly && AXIsProcessTrusted() { installWatch() } else { removeWatch() }
        HotKey.unregister(id: 3)
        comboDown = false
        var taken = false
        if on && !shortcut.isModifierOnly {
            taken = !HotKey.register(id: 3, keyCode: shortcut.keyCode, modifiers: shortcut.modifiers,
                                     onRelease: { [weak self] in self?.comboReleased() }) { [weak self] in self?.comboPressed() }
        }
        if shortcutTaken != taken { shortcutTaken = taken }
        let translations = Settings.translations
        applyLanguages(paused ? [] : translations)
        if !Settings.dictation {
            if language == nil { cancel("switched off") }
            if translations.isEmpty { unload() }
        }
    }

    /// Hot key ids of the languages: 10 and up (100 and up belong to the search).
    private func applyLanguages(_ translations: [Translation]) {
        languageKeys.forEach(HotKey.unregister(id:))
        languageKeys = []
        languageDown = nil
        var taken: Set<String> = []
        for (index, item) in translations.enumerated() {
            guard let shortcut = item.shortcut else { continue }
            let id = UInt32(10 + index), code = item.code
            if HotKey.register(id: id, keyCode: shortcut.keyCode, modifiers: shortcut.modifiers,
                               onRelease: { [weak self] in self?.languageReleased(code) },
                               { [weak self] in self?.languagePressed(code) }) {
                languageKeys.append(id)
            } else {
                taken.insert(code)
            }
        }
        if languagesTaken != taken { languagesTaken = taken }
    }

    // MARK: Key

    /// Listen-only: typing never waits for Nook. Needs Accessibility.
    private func installWatch() {
        guard watch == nil else { return }
        let mask = (CGEventMask(1) << CGEventMask(CGEventType.flagsChanged.rawValue))
            | (CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue))
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let dictation = Unmanaged<Dictation>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = dictation.watch { CGEvent.tapEnable(tap: tap, enable: true) }
            } else {
                dictation.handle(type, event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            // Without Accessibility trust a listening tap needs Input Monitoring instead.
            CGRequestListenEventAccess()
            onNotice?(L("Nook не слышит клавишу"), L("Разрешите Nook «Мониторинг ввода» в Системных настройках"), .dictation)
            return
        }
        watch = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        watchSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func removeWatch() {
        if let watch { CGEvent.tapEnable(tap: watch, enable: false); CFMachPortInvalidate(watch) }
        if let watchSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), watchSource, .commonModes) }
        watch = nil
        watchSource = nil
        // A key held now is never let go for Nook: the sound it lowered comes back.
        holdWork?.cancel()
        keyDownAt = nil
        if phase == .idle { duck(false) }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        let shortcut = Settings.dictationShortcut
        guard let mask = shortcut.modifierMask else { return }
        if type == .flagsChanged, event.getIntegerValueField(.keyboardEventKeycode) == Int64(shortcut.keyCode) {
            if event.flags.rawValue & mask != 0 { pressed() } else { released() }
        } else if keyDownAt != nil {
            shortcutPressed()
            if phase == .idle { duck(false) }
        }
    }

    private func pressed() {
        keyDownAt = Date()
        chord = false
        guard Settings.dictationMode == .hold, phase == .idle else { return }
        // The sound goes down with the key, not after the wait and the start sound; a shortcut or a tap brings it back.
        duck(true)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.keyDownAt != nil, !self.chord else { return }
            self.begin(.modifier)
            if self.phase != .recording { self.duck(false) }
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func released() {
        let downAt = keyDownAt
        keyDownAt = nil
        holdWork?.cancel()
        switch Settings.dictationMode {
        case .hold:
            if isDictating && !chord { finish() } else if phase == .idle { duck(false) }
        case .toggle:
            guard let downAt, !chord, Date().timeIntervalSince(downAt) < 0.3 else { lastTap = nil; return }
            if isDictating { finish(); lastTap = nil; return }
            if let lastTap, Date().timeIntervalSince(lastTap) < 0.4 {
                self.lastTap = nil
                begin(.modifier)
            } else {
                lastTap = Date()
            }
        }
    }

    /// A combination or F-key: deliberate, so it starts at once (no 0.25 s wait as for a modifier alone).
    private var comboDown = false

    private func comboPressed() {
        guard !comboDown else { return }
        comboDown = true
        switch Settings.dictationMode {
        case .hold: begin()
        case .toggle: isDictating ? finish() : begin()
        }
    }

    private func comboReleased() {
        comboDown = false
        if Settings.dictationMode == .hold && isDictating { finish() }
    }

    /// A translation shortcut needs no mode: one press starts and the next one ends; held for longer, it ends when let go.
    private var languageKeys: [UInt32] = []
    private var languageDown: (code: String, since: Date)?

    private func languagePressed(_ code: String) {
        guard languageDown == nil else { return }
        languageDown = (code, Date())
        if isRecording(.language(code)) { return finish() }
        shortcutPressed()
        if phase == .recording, Translator.missing == nil {
            // What was said so far is translated with the rest.
            trigger = .language(code)
            translator.prepare(Translator.instruction(code))
        } else {
            begin(.language(code))
        }
    }

    /// Another key or modifier while the dictation key is down (⌥L is "@" on a German keyboard), or another shortcut of
    /// Nook's: a press not meant for dictation. A recording that has just begun is dropped with it; after two seconds it is
    /// speech, which no key throws away.
    func shortcutPressed() {
        if Settings.dictationMode == .hold && isRecording(.modifier) {
            guard let startedAt, Date().timeIntervalSince(startedAt) < 2 else { return }   // it ends when the key is let go
            cancel("another key")
        }
        chord = true
        holdWork?.cancel()
    }

    private func languageReleased(_ code: String) {
        guard let down = languageDown, down.code == code else { return }
        languageDown = nil
        if isRecording(.language(code)), Date().timeIntervalSince(down.since) > 0.4 { finish() }
    }

    private func isRecording(_ trigger: Trigger) -> Bool { phase == .recording && self.trigger == trigger }

    /// The dictation key ends any dictation, however it was started, but not a translation (⌥ let go after ⌥.).
    private var isDictating: Bool { phase == .recording && language == nil }

    /// Return finishes a recording, Escape cancels until the text is in; both are kept from the app in front.
    private func installKeys() {
        guard keys == nil else { return }
        let mask = CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let dictation = Unmanaged<Dictation>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = dictation.keys { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if key == 53 {
                DispatchQueue.main.async { dictation.cancel("Escape") }
            } else if key == 36 || key == 76, dictation.phase == .recording {
                DispatchQueue.main.async { dictation.finish() }
            } else {
                return Unmanaged.passUnretained(event)
            }
            return nil
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        keys = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        keysSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func removeKeys() {
        if let keys { CGEvent.tapEnable(tap: keys, enable: false); CFMachPortInvalidate(keys) }
        if let keysSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), keysSource, .commonModes) }
        keys = nil
        keysSource = nil
    }

    // MARK: Recording

    func toggle() { phase == .recording ? finish() : begin() }

    func begin() { begin(.other) }

    private func begin(_ trigger: Trigger) {
        guard phase == .idle else { return }
        if case .language = trigger {
            if let missing = Translator.missing {
                onNotice?(missing, L("Настройки Nook → Перевод"), .translation)
                return
            }
        } else if !Settings.dictation {
            onNotice?(L("Диктовка выключена"), L("Включите её: Настройки Nook → Диктовка"), .dictation)
            return
        }
        let model = Settings.dictationModel
        guard model.isInstalled else {
            onNotice?(L("Модель не скачана"), L("Скачайте её: Настройки Nook → Диктовка"), .dictation)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            // macOS asks once; the next press records.
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        default:
            onNotice?(L("Нет доступа к микрофону"), L("Разрешите микрофон для Nook в Системных настройках"), .dictation)
            return
        }
        guard !microphoneStuck else {
            onNotice?(L("Микрофон не отвечает"), L("Перезапустите Nook или выберите другой микрофон в настройках диктовки"), nil)
            return
        }
        target = NSWorkspace.shared.frontmostApplication
        session += 1
        let current = session
        let live = model == .nemotron ? loadedStream() : nil
        self.trigger = trigger
        phase = .recording
        if let language { translator.prepare(Translator.instruction(language)) }
        startedAt = Date()
        duck(true)
        installKeys()
        limit = Timer.scheduledTimer(withTimeInterval: Self.maxSeconds, repeats: false) { [weak self] _ in self?.finish() }
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.session == current, self.openedSession != current else { return }
            self.microphoneStuck = true
            self.endRecording()
            self.rest()
            self.onNotice?(L("Микрофон не отвечает"), L("Перезапустите Nook или выберите другой микрофон в настройках диктовки"), nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: watchdog)
        let device = Settings.dictationMicrophone
        let spoken = Settings.dictationLanguage
        audioQueue.async { [weak self] in
            guard let self else { return }
            // Here, behind the end of a recording cancelled just before: that one would take the new samples with it.
            live?.begin(language: spoken)
            self.lock.withLock {
                self.samples.removeAll(keepingCapacity: true)
                self.feeding = live
            }
            let started = Date()
            let result = Result { try AudioInput(device: device) { [weak self] chunk in self?.append(chunk) } }
            if case .success(let opened) = result { self.microphone = opened }
            self.log(String(format: "open %.2f s, device %@: ", Date().timeIntervalSince(started), device ?? "default")
                     + ((try? result.get()).map { _ in "ok" } ?? String(describing: result)))
            DispatchQueue.main.async {
                watchdog.cancel()
                self.microphoneStuck = false
                switch result {
                case .success:
                    self.openedSession = current
                    if self.session == current, self.phase == .recording {
                        Self.play(Settings.dictationStartSound)
                    } else if self.session == current, self.phase == .idle {
                        // The watchdog gave up first: nobody else closes it.
                        self.audioQueue.async { self.closeMicrophone() }
                    }
                case .failure(let error):
                    guard self.session == current, self.phase == .recording else { return }
                    self.endRecording()
                    self.rest()
                    self.onNotice?(L("Микрофон не включился"), error.localizedDescription, nil)
                }
            }
        }
        // Loads while the person speaks: the first words are not waiting for the model.
        preload()
    }

    func finish() {
        guard phase == .recording else { return }
        endRecording()
        phase = .transcribing
        let current = session
        // After the microphone is closed: its last buffer is in.
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.closeMicrophone()
            let (audio, live) = self.lock.withLock { () -> ([Float], NemotronStream?) in
                defer { self.samples = []; self.feeding = nil }
                return (self.samples, self.feeding)
            }
            DispatchQueue.main.async { if self.session == current { self.transcribe(audio, live: live) } }
        }
    }

    /// `live`: the streaming model heard it all already and only decodes the tail; else Parakeet reads `audio`.
    private func transcribe(_ audio: [Float], live: NemotronStream?) {
        let seconds = Double(audio.count) / Double(ParakeetEngine.sampleRate)
        guard audio.count > ParakeetEngine.sampleRate / 3 else {
            note(String(format: "too short: %.2f s of audio", seconds))
            live?.reset()
            rest()
            return
        }
        // At the lowered level the end sound would hardly be heard.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, soundBack.timeIntervalSinceNow)) { [weak self] in
            guard self?.phase != .recording else { return }
            Self.play(Settings.dictationEndSound)
        }
        let model = Settings.dictationModel
        let target = self.target
        let current = session
        queue.async { [weak self] in
            guard let self else { return }
            let context = Settings.dictationSmartCase ? Self.textBeforeCursor() : nil
            let started = Date()
            let deliver: (Result<String, Error>) -> Void = { result in
                self.note(String(format: "%.1f s of audio recognized in %.2f s%@: ", seconds, Date().timeIntervalSince(started),
                                 live == nil ? "" : " (streaming)")
                          + ((try? result.get()).map { "\($0.count) characters" } ?? String(describing: result)))
                DispatchQueue.main.async { if self.session == current { self.deliver(result, context: context, into: target) } }
            }
            if let live {
                // Cancelled meanwhile: the stream may already belong to the next recording.
                DispatchQueue.main.async { if self.session == current { live.finish(deliver) } }
            } else {
                deliver(Result { try self.engine(for: model).transcribe(audio) })
            }
        }
    }

    /// On the main thread: the recognized text goes in (translated first if a language was asked for), or the person hears
    /// why not.
    private func deliver(_ result: Result<String, Error>, context: String?, into target: NSRunningApplication?) {
        let spoken = (try? result.get())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let language, !spoken.isEmpty { return translate(spoken, into: language, context: context, target: target) }
        rest()
        switch result {
        case .success(let text): insert(Self.fit(text, after: context), into: target)
        case .failure(let error): onNotice?(L("Не удалось распознать речь"), error.localizedDescription, nil)
        }
    }

    private func translate(_ spoken: String, into language: String, context: String?, target: NSRunningApplication?) {
        let started = Date()
        translator.translate(spoken, into: language) { [weak self] result in
            guard let self else { return }
            self.note(String(format: "%d characters translated in %.2f s: ", spoken.count, Date().timeIntervalSince(started))
                      + ((try? result.get()).map { "\($0.count) characters" } ?? "failed"))
            self.rest()
            switch result {
            case .success(let text): self.insert(Self.fit(text, after: context), into: target)
            case .failure(let error):
                // What was said is not lost, and it does not land in the message untranslated.
                Self.copy(spoken)
                self.onNotice?(L("Перевод не получился"), L("Сказанное в буфере. \(error.localizedDescription)"), .translation)
            }
        }
    }

    /// At any moment before the text goes in. What was said is gone: the log says how much it was and what ended it.
    func cancel(_ reason: String) {
        guard phase != .idle else { return }
        note((startedAt.map { String(format: "cancelled after %.1f s: ", Date().timeIntervalSince($0)) }
              ?? "cancelled while recognizing: ") + reason)
        if phase == .recording { endRecording() }
        // The answers still on their way belong to nobody now.
        session += 1
        rest()
        let live = stream
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.closeMicrophone()
            self.lock.withLock { self.samples = []; self.feeding = nil }
            live?.reset()
        }
    }

    /// The text is in, or there will be none.
    private func rest() {
        translator.cancel()
        removeKeys()
        phase = .idle
        liveText = ""
        scheduleUnload()
    }

    @discardableResult
    private func duck(_ on: Bool) -> TimeInterval {
        guard ducking != on else { return 0 }
        ducking = on
        return onDuck?(on) ?? 0
    }

    /// On `audioQueue`.
    private func closeMicrophone() {
        microphone?.close()
        microphone = nil
    }

    /// On the main thread: the time limit, the timer in the notch and the lowered volume.
    private func endRecording() {
        soundBack = Date().addingTimeInterval(duck(false))
        limit?.invalidate()
        limit = nil
        startedAt = nil
    }

    /// On the microphone's queue: 16 kHz mono already, plus a level for the meter.
    private func append(_ chunk: UnsafeBufferPointer<Float>) {
        guard !chunk.isEmpty else { return }
        var sum: Float = 0
        for sample in chunk { sum += sample * sample }
        let level = min(1, sqrt(sqrt(sum / Float(chunk.count))) * 2.2)
        let live = lock.withLock { () -> NemotronStream? in
            if samples.count < Int(Self.maxSeconds) * ParakeetEngine.sampleRate { samples.append(contentsOf: chunk) }
            return feeding
        }
        live?.feed(chunk)
        DispatchQueue.main.async { self.onLevel?(level) }
    }

    // MARK: Text

    /// Through the clipboard and ⌘V (works in every app); the clipboard gets its content back afterwards.
    /// Marked transient, so clipboard managers (Nook's history too) skip it (`TextInsertion`).
    private func insert(_ text: String, into target: NSRunningApplication?) {
        guard !text.isEmpty else {
            onNotice?(L("Речь не распознана"), L("Говорите ближе к микрофону или громче"), nil)
            return
        }
        // ⌘V needs Accessibility; without it the text would be gone.
        guard Settings.dictationPaste, AXIsProcessTrusted() else {
            Self.copy(text)
            note("copied")
            onNotice?(L("Текст скопирован"), L("Вставьте его: ⌘V"), nil)
            return
        }
        note("pasted")
        TextInsertion.paste(text, into: target)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Up to three characters before the cursor in the focused text field (Accessibility); nil if unknown.
    /// Never logged or kept.
    private static func textBeforeCursor() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        var selection: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selection) == .success,
              let selection, CFGetTypeID(selection) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(selection as! AXValue, .cfRange, &range) else { return nil }
        if range.location <= 0 { return "" }
        var before = CFRange(location: max(0, range.location - 3), length: min(3, range.location))
        guard let parameter = AXValueCreate(.cfRange, &before) else { return nil }
        var text: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                      parameter, &text) == .success, let text = text as? String {
            return text
        }
        return nil
    }

    /// After ". " or in an empty field: a capital; right after a word: a space before the text, except in a script written
    /// without spaces.
    /// A capital is never lowered mid-sentence: German nouns and English "I" keep theirs.
    static func fit(_ raw: String, after context: String?) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let context, let first = text.first else { return text }
        let before = context.trimmingCharacters(in: .whitespaces)
        let sentenceStart = before.isEmpty || before.last.map { ".!?…\n".contains($0) } == true
        if sentenceStart, first.isLowercase { text = first.uppercased() + text.dropFirst() }
        if let last = context.last, !last.isWhitespace, !"([{«„\"'/".contains(last), !isSpaceless(first) { text = " " + text }
        return text
    }

    /// Thai, Japanese and Chinese, with their punctuation.
    private static func isSpaceless(_ character: Character) -> Bool {
        guard let code = character.unicodeScalars.first?.value else { return false }
        return [0x0E00...0x0E7F, 0x3000...0x30FF, 0x3400...0x9FFF, 0xFF00...0xFFEF].contains { $0.contains(code) }
    }

    // MARK: Model

    /// On `queue`.
    private func engine(for model: ParakeetModel) throws -> ParakeetEngine {
        if let engine, engineModel == model { return engine }
        engine = nil
        let loaded = try ParakeetEngine(directory: model.directory)
        engine = loaded
        engineModel = model
        return loaded
    }

    func preload(then done: (() -> Void)? = nil) {
        unloadWork?.cancel()
        let model = Settings.dictationModel
        guard model.isInstalled else { done?(); return }
        if model == .nemotron {
            loadedStream { done?() }
            return
        }
        queue.async { [weak self] in
            _ = try? self?.engine(for: model)
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    private func scheduleUnload() {
        unloadWork?.cancel()
        let minutes = Settings.dictationUnloadMinutes
        guard minutes > 0 else { return }
        let work = DispatchWorkItem { [weak self] in self?.unload() }
        unloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(minutes * 60), execute: work)
    }

    /// The streaming model, created and loaded once (on its own queue); the text so far goes to `liveText`.
    @discardableResult
    private func loadedStream(then done: (() -> Void)? = nil) -> NemotronStream {
        let live = stream ?? NemotronStream()
        if stream == nil {
            live.onPartial = { [weak self] text in
                guard let self, self.phase != .idle, self.liveText != text else { return }
                self.liveText = text
            }
            live.onError = { [weak self] error in self?.note("streaming model: \(error)") }
            stream = live
        }
        live.load { _ in done?() }
        return live
    }

    func unload() {
        unloadWork?.cancel()
        stream?.unload()
        stream = nil
        queue.async { [weak self] in
            self?.engine = nil
            self?.engineModel = nil
        }
    }

    func startDownload(_ model: ParakeetModel) {
        guard download == nil else { return }
        downloadError = nil
        let job = ParakeetDownload(model: model)
        // Progress queued just before "Отмена" must not bring the cancelled download back.
        job.onProgress = { [weak self, weak job] done, total in
            guard let self, let job, self.downloader === job else { return }
            self.download = Download(model: model, done: done, total: total)
        }
        job.onFinish = { [weak self, weak job] error in
            guard let self, let job, self.downloader === job else { return }
            self.downloader = nil
            if let error {
                self.download = nil
                self.downloadError = error.localizedDescription
                return
            }
            self.installs += 1
            // The first load compiles the model for this Mac; do it now, not on the first press.
            self.download?.preparing = true
            if Settings.dictationModel == model {
                self.preload { self.download = nil }
            } else {
                self.download = nil
            }
        }
        downloader = job
        download = Download(model: model, done: 0, total: model.downloadSize)
        job.start()
    }

    func cancelDownload() {
        downloader?.cancel()
        downloader = nil
        download = nil
    }

    func delete(_ model: ParakeetModel) {
        if engineModel == model || Settings.dictationModel == model { unload() }
        queue.async { [weak self] in
            try? FileManager.default.removeItem(at: model.directory)
            DispatchQueue.main.async { self?.installs += 1 }
        }
    }

    /// From any thread.
    private func note(_ text: String) { audioQueue.async { self.log(text) } }

    /// Times, sizes and error codes only (no audio, no text); the last 100–200 lines; on `audioQueue`.
    private func log(_ text: String) {
        var lines = (try? String(contentsOf: logURL, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        if lines.count >= 200 { lines.removeFirst(100) }
        lines.append("\(Date()) \(text)")
        try? (lines.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
    }

    // MARK: Sounds

    /// The system's alert sounds, by name.
    static let sounds: [String] = ((try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Sounds")) ?? [])
        .filter { $0.hasSuffix(".aiff") }.map { String($0.dropLast(5)) }.sorted()

    private static var playing: NSSound?

    /// One sound at a time: picking sounds one after another in Settings does not pile them up.
    static func play(_ name: String) {
        playing?.stop()
        playing = name.isEmpty ? nil : NSSound(named: NSSound.Name(name))
        playing?.play()
    }

    // MARK: Microphones

    struct Microphone: Identifiable, Hashable {
        var id: String
        var name: String
    }

    static var microphones: [Microphone] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { Microphone(id: $0.uniqueID, name: $0.localizedName) }
    }
}

/// Bars that follow the microphone level, drawn by Core Animation (no SwiftUI redraw per level).
struct LevelMeter: NSViewRepresentable {
    let dictation: Dictation
    var color: NSColor
    var bars = 7

    func makeNSView(context: Context) -> Host {
        let host = Host(color: color, bars: bars)
        dictation.onLevel = { [weak host] level in host?.push(level) }
        return host
    }

    func updateNSView(_ view: Host, context: Context) {}

    final class Host: NSView {
        private var bars: [CALayer] = []
        private var history: [Float]

        init(color: NSColor, bars count: Int) {
            history = [Float](repeating: 0, count: count)
            super.init(frame: NSRect(x: 0, y: 0, width: 34, height: 16))
            wantsLayer = true
            for _ in history {
                let bar = CALayer()
                bar.backgroundColor = color.cgColor
                bar.cornerRadius = 1.5
                layer?.addSublayer(bar)
                bars.append(bar)
            }
        }
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            draw(animated: false)
        }

        func push(_ level: Float) {
            history.removeFirst()
            history.append(level)
            draw(animated: !Motion.reduce)
        }

        private func draw(animated: Bool) {
            CATransaction.begin()
            CATransaction.setAnimationDuration(animated ? 0.08 : 0)
            CATransaction.setDisableActions(!animated)
            let gap = bounds.width / CGFloat(bars.count)
            for (i, bar) in bars.enumerated() {
                let height = max(3, bounds.height * CGFloat(history[i]))
                bar.frame = CGRect(x: CGFloat(i) * gap + (gap - 3) / 2, y: (bounds.height - height) / 2, width: 3, height: height)
            }
            CATransaction.commit()
        }
    }
}

/// The microphone through an Audio Queue, which converts to 16 kHz mono floats by itself. The first version used
/// AVAudioEngine's input node: its lookup of the device's format once looped inside Core Audio and never returned.
private final class AudioInput {
    private var queue: AudioQueueRef?
    /// Not `audioQueue`: stopping waits for the callbacks, which would wait for the stop.
    private let callbacks = DispatchQueue(label: "nook.dictation.microphone", qos: .userInteractive)

    /// `device` is a Core Audio device UID (what `AVCaptureDevice.uniqueID` is on the Mac); nil or a missing one
    /// records from the system's input.
    init(device: String?, onSamples: @escaping (UnsafeBufferPointer<Float>) -> Void) throws {
        var format = AudioStreamBasicDescription(
            mSampleRate: Double(ParakeetEngine.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
            mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var made: AudioQueueRef?
        try Self.check(AudioQueueNewInputWithDispatchQueue(&made, &format, 0, callbacks) { queue, buffer, _, _, _ in
            let count = Int(buffer.pointee.mAudioDataByteSize) / MemoryLayout<Float>.size
            if count > 0 {
                onSamples(UnsafeBufferPointer(start: buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self), count: count))
            }
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }, "new")
        guard let made else { throw Self.failure("new", -1) }
        queue = made
        do {
            if var uid = device.map({ $0 as CFString }) {
                // A microphone that is gone: the system's input instead.
                _ = AudioQueueSetProperty(made, kAudioQueueProperty_CurrentDevice, &uid, UInt32(MemoryLayout<CFString>.size))
            }
            // 50 ms buffers: little is lost when the key is let go.
            let bytes = UInt32(ParakeetEngine.sampleRate / 20 * MemoryLayout<Float>.size)
            for _ in 0..<4 {
                var buffer: AudioQueueBufferRef?
                try Self.check(AudioQueueAllocateBuffer(made, bytes, &buffer), "buffer")
                if let buffer { AudioQueueEnqueueBuffer(made, buffer, 0, nil) }
            }
            try Self.check(AudioQueueStart(made, nil), "start")
        } catch {
            close()
            throw error
        }
    }

    func close() {
        guard let queue else { return }
        AudioQueueStop(queue, true)
        AudioQueueDispose(queue, true)
        self.queue = nil
    }

    deinit { close() }

    private static func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw failure(step, status) }
    }

    private static func failure(_ step: String, _ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: L("Микрофон не открылся (\(step): \(Int(status)))")])
    }
}
