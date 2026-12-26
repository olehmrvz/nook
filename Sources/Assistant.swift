import AppKit
import Carbon.HIToolbox
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Where answers come from.
enum AIProvider: String, CaseIterable, Identifiable {
    /// The person's Claude Code login (subscription), through `claude -p`: no key needed.
    case claudeCode
    /// An Anthropic API key, kept in the keychain.
    case anthropic
    /// Apple's on-device model (macOS 26 with Apple Intelligence).
    case apple

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeCode: L("Claude Code (ваша подписка)")
        case .anthropic: L("Claude API (свой ключ)")
        case .apple: L("Apple Intelligence (на этом Mac)")
        }
    }
}

extension Settings {
    static var aiProvider: AIProvider {
        get { AIProvider(rawValue: UserDefaults.standard.string(forKey: "aiProvider") ?? "") ?? (Assistant.claudeBinary != nil ? .claudeCode : .anthropic) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "aiProvider") }
    }
    /// For the API key route.
    static var aiModel: String {
        get { UserDefaults.standard.string(forKey: "aiModel") ?? "claude-opus-5-5" }
        set { UserDefaults.standard.set(newValue, forKey: "aiModel") }
    }
}

/// Actions on the selected text in any app. Most replace the selection; a summary is shown in the notch.
enum AIAction: String, CaseIterable {
    case fix, rewrite, shorter, summarize, toEnglish, toRussian

    var title: String {
        switch self {
        case .fix: L("Исправить ошибки в выделенном")
        case .rewrite: L("Переписать выделенное понятнее")
        case .shorter: L("Сократить выделенное")
        case .summarize: L("Кратко пересказать выделенное")
        case .toEnglish: L("Перевести выделенное на английский")
        case .toRussian: L("Перевести выделенное на русский")
        }
    }

    var english: String {
        switch self {
        case .fix: "fix grammar spelling"
        case .rewrite: "rewrite improve writing"
        case .shorter: "make shorter"
        case .summarize: "summarize"
        case .toEnglish: "translate to english"
        case .toRussian: "translate to russian"
        }
    }

    var symbol: String {
        switch self {
        case .fix: "checkmark.seal.fill"
        case .rewrite: "pencil.and.outline"
        case .shorter: "text.badge.minus"
        case .summarize: "text.alignleft"
        case .toEnglish, .toRussian: "character.bubble.fill"
        }
    }

    /// The selection is replaced by the answer (a summary is shown instead).
    var replaces: Bool { self != .summarize }

    var instruction: String {
        let only = "Reply with the resulting text only: no preface, no quotes, no comments, no Markdown unless the input uses it."
        switch self {
        case .fix: return "Fix spelling, grammar and punctuation of the text. Keep its language, meaning, tone and formatting. \(only)"
        case .rewrite: return "Rewrite the text so it reads clearly and naturally. Keep its language, meaning and formatting. \(only)"
        case .shorter: return "Make the text noticeably shorter while keeping every important point. Keep its language. \(only)"
        case .summarize: return "Summarize the text in a few short sentences in the language of the text. Reply with the summary only."
        case .toEnglish: return "Translate the text into English. Keep formatting. \(only)"
        case .toRussian: return "Translate the text into Russian. Keep formatting. \(only)"
        }
    }
}

/// One request at a time to the chosen model, streamed: the notch shows the answer as it grows.
final class Assistant: ObservableObject {
    @Published private(set) var working = false
    @Published private(set) var question = ""
    @Published private(set) var answer = ""
    @Published private(set) var failure: String?

    private var request: Task<Void, Never>?
    private var run: ClaudeCodeRun?
    /// Each question gets a number; an answer to an earlier one is dropped.
    private var asked = 0

    /// Models to choose from: the API key route here, both routes for the spoken translation.
    static let models = [("claude-opus-5-5", "Claude Opus 5.5"), ("claude-sonnet-5-5", "Claude Sonnet 5.5"),
                         ("claude-haiku-5-5", "Claude Haiku 5.5")]

    /// `claude` from its usual install places (a GUI app has no shell PATH).
    static var claudeBinary: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    var isReady: Bool {
        switch Settings.aiProvider {
        case .claudeCode: Self.claudeBinary != nil
        case .anthropic: Keychain.exists("anthropic")
        case .apple: Self.appleStatus == nil
        }
    }

    /// nil when Apple's model can answer; otherwise why not.
    static var appleStatus: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible: return L("Этот Mac не поддерживает Apple Intelligence")
                case .appleIntelligenceNotEnabled: return L("Включите Apple Intelligence в Системных настройках")
                case .modelNotReady: return L("Модель Apple ещё загружается")
                @unknown default: return L("Модель Apple недоступна")
                }
            }
        }
        #endif
        return L("Нужна macOS 26")
    }

    /// `effort` "low" for simple rewrites; nil keeps the model's default.
    func ask(_ prompt: String, title: String? = nil, system: String? = nil, effort: String? = nil,
             done: ((Result<String, Error>) -> Void)? = nil) {
        cancel()
        question = title ?? prompt
        answer = ""
        failure = nil
        working = true
        let current = asked
        let finish: (Result<String, Error>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.asked == current else { return }
                self.working = false
                if case .failure(let error) = result { self.failure = error.localizedDescription }
                done?(result)
            }
        }
        let append: (String) -> Void = { [weak self] piece in
            DispatchQueue.main.async { if let self, self.asked == current { self.answer += piece } }
        }
        switch Settings.aiProvider {
        case .claudeCode:
            var options = ["--setting-sources", "project"]
            if let system { options += ["--append-system-prompt", system] }
            if let effort { options += ["--effort", effort] }
            run = ClaudeCodeRun(options, append: append, finish: finish)
            run?.send(Data(prompt.utf8))
        case .anthropic:
            request = Task {
                finish(await Self.askAPI(prompt, model: Settings.aiModel, system: system, effort: effort, append: append))
            }
        case .apple:
            request = Task { await self.runApple(prompt, system: system, append: append, finish: finish) }
        }
    }

    func cancel() {
        asked += 1
        request?.cancel()
        request = nil
        run?.stop()
        run = nil
        if working { working = false }
    }

    func clear() {
        cancel()
        question = ""
        answer = ""
        failure = nil
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: Claude API

    /// The Messages API, streamed (server-sent events). Fallback on a refusal is on (`fallbacks: "default"`), except for
    /// Haiku, which does not take it.
    static func askAPI(_ prompt: String, model: String, system: String?, effort: String?,
                       append: (String) -> Void = { _ in }) async -> Result<String, Error> {
        guard let key = Keychain.read("anthropic") else { return .failure(Failure(message: L("Нет ключа Claude API"))) }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        var body: [String: Any] = [
            "model": model, "max_tokens": 64000, "stream": true, "messages": [["role": "user", "content": prompt]],
        ]
        if !model.contains("haiku") {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        if let system { body["system"] = system }
        if let effort { body["output_config"] = ["effort": effort] }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var text = ""
            var errorBody = ""
            for try await line in bytes.lines {
                if status != 200 { errorBody += line; continue }
                guard line.hasPrefix("data:") else { continue }
                let data = Data(line.dropFirst(5).utf8)
                guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                switch event["type"] as? String {
                case "content_block_delta":
                    if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                       let piece = delta["text"] as? String {
                        text += piece
                        append(piece)
                    }
                case "message_delta":
                    if (event["delta"] as? [String: Any])?["stop_reason"] as? String == "refusal" {
                        return .failure(Failure(message: L("Модель отказалась отвечать на этот запрос")))
                    }
                case "error":
                    let message = (event["error"] as? [String: Any])?["message"] as? String ?? L("Ошибка Claude API")
                    return .failure(Failure(message: message))
                default: break
                }
            }
            if status != 200 {
                let json = try? JSONSerialization.jsonObject(with: Data(errorBody.utf8)) as? [String: Any]
                let message = (json?["error"] as? [String: Any])?["message"] as? String ?? L("Claude API: код \(status)")
                return .failure(Failure(message: status == 401 ? L("Ключ Claude API не подошёл") : message))
            }
            return .success(text)
        } catch is CancellationError {
            return .failure(Failure(message: L("Отменено")))
        } catch {
            return .failure(error)
        }
    }

    // MARK: Apple

    private func runApple(_ prompt: String, system: String?, append: @escaping (String) -> Void,
                          finish: @escaping (Result<String, Error>) -> Void) async {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), Self.appleStatus == nil {
            let session = LanguageModelSession(instructions: system ?? "Answer briefly, in the language of the question.")
            do {
                var shown = ""
                for try await snapshot in session.streamResponse(to: prompt) {
                    let text = snapshot.content
                    if text.hasPrefix(shown) { append(String(text.dropFirst(shown.count))) }
                    shown = text
                }
                return finish(.success(shown))
            } catch {
                return finish(.failure(error))
            }
        }
        #endif
        finish(.failure(Failure(message: Self.appleStatus ?? L("Модель Apple недоступна"))))
    }
}

/// One `claude -p` request: no tools, nothing saved, and without the user's settings (so no hooks: the call never shows up
/// as an agent session in the notch). The process starts at once and may wait for its text, so a text that is still being
/// spoken does not pay for the start. Main thread only; the answers come there too: `append` with each piece, `finish` once,
/// neither after `stop()`.
final class ClaudeCodeRun {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var append: ((String) -> Void)?
    private var finish: ((Result<String, Error>) -> Void)?

    /// Starts the process and reads its lines; the fields below belong to it.
    private let queue = DispatchQueue(label: "nook.claude", qos: .userInitiated)
    private var buffer = Data()
    private var text = ""
    private var complete = false
    private var ended = false

    init(_ options: [String], append: @escaping (String) -> Void = { _ in },
         finish: @escaping (Result<String, Error>) -> Void) {
        self.append = append
        self.finish = finish
        queue.async { self.start(options) }
    }

    /// The text goes in on stdin, not in the arguments other processes can read.
    func send(_ data: Data) {
        queue.async { [process, input] in
            guard process.isRunning else { return }
            // Not on this queue: a text larger than the pipe waits until the process reads it.
            DispatchQueue.global(qos: .userInitiated).async {
                try? input.fileHandleForWriting.write(contentsOf: data)
                try? input.fileHandleForWriting.close()
            }
        }
    }

    func stop() {
        append = nil
        finish = nil
        queue.async { if self.process.isRunning { self.process.terminate() } }
    }

    private func start(_ options: [String]) {
        guard let binary = Assistant.claudeBinary else {
            return end(.failure(Assistant.Failure(message: L("Claude Code не найден"))))
        }
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-p", "--no-session-persistence", "--tools", "", "--output-format", "stream-json",
                             "--include-partial-messages", "--verbose"] + options
        process.currentDirectoryURL = supportDir
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { self.queue.async { self.take(chunk) } }
        }
        process.terminationHandler = { process in
            // Its last lines may still be on their way through the pipe.
            self.queue.asyncAfter(deadline: .now() + 0.3) {
                self.output.fileHandleForReading.readabilityHandler = nil
                process.terminationHandler = nil
                let status = process.terminationStatus
                if status == 0 && !self.text.isEmpty { return self.end(.success(self.text)) }
                self.end(.failure(Assistant.Failure(message: status == 0 ? L("Claude Code не ответил")
                                                                         : L("Claude Code завершился с кодом \(status)"))))
            }
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            end(.failure(error))
        }
    }

    private func take(_ chunk: Data) {
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[..<newline]
            buffer.removeSubrange(...newline)
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if json["type"] as? String == "result" {
                let answer = json["result"] as? String
                if json["is_error"] as? Bool == true {
                    end(.failure(Assistant.Failure(message: answer ?? L("Claude Code не ответил"))))
                } else {
                    end(.success(answer ?? text))
                }
            } else if json["type"] as? String == "stream_event", let event = json["event"] as? [String: Any] {
                let delta = event["delta"] as? [String: Any]
                switch event["type"] as? String {
                case "content_block_delta":
                    guard delta?["type"] as? String == "text_delta", let piece = delta?["text"] as? String else { continue }
                    text += piece
                    DispatchQueue.main.async { self.append?(piece) }
                case "message_delta": complete = delta?["stop_reason"] as? String == "end_turn"
                // The text is complete; the process itself needs up to 0.7 s more to end.
                case "message_stop": if complete { end(.success(text)) }
                default: break
                }
            }
        }
    }

    private func end(_ result: Result<String, Error>) {
        guard !ended else { return }
        ended = true
        DispatchQueue.main.async {
            self.finish?(result)
            self.append = nil
            self.finish = nil
        }
    }
}

/// The selected text of the app in front: Accessibility first, then a borrowed ⌘C (the clipboard comes back).
enum Selection {
    /// One at a time: a second ⌘C would take the clipboard Nook gives back for the selected text. The clipboard history looks
    /// away meanwhile (`ClipboardStore.poll`).
    private(set) static var reading = false

    static func read(_ answer: @escaping (String?) -> Void) {
        guard !reading else { return }
        reading = true
        let done: (String?) -> Void = { text in
            reading = false
            answer(text)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.3)
            var focused: CFTypeRef?
            if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
               let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                var selected: CFTypeRef?
                if AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success,
                   let text = selected as? String, !text.isEmpty {
                    return DispatchQueue.main.async { done(text) }
                }
            }
            DispatchQueue.main.async { afterModifiers { copySelection(done) } }
        }
    }

    /// The keys of the shortcut that asked may still be down, and ⌘C with ⌥ or ⇧ held is another command: waits for them to
    /// come up, a second at most.
    private static func afterModifiers(_ waited: Double = 0, _ then: @escaping () -> Void) {
        let down = CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
        if down.isEmpty || waited >= 1 { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { afterModifiers(waited + 0.02, then) }
    }

    /// ⌘C into a clipboard Nook gives back afterwards; accepted only if the clipboard really changed.
    private static func copySelection(_ done: @escaping (String?) -> Void) {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        let before = board.changeCount
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: down)
            event?.flags = .maskCommand
            event?.setIntegerValueField(.eventSourceUserData, value: TextInsertion.tag)
            event?.post(tap: .cghidEventTap)
        }
        // A busy app (Electron, a loaded browser) can take more than a moment to copy: wait up to a second, or the
        // copy lands later and replaces the clipboard for good.
        func check(after waited: Double) {
            guard board.changeCount != before else {
                if waited >= 1 { return done(nil) }
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { check(after: waited + 0.05) }
            }
            let text = board.string(forType: .string)
            let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
            saved.forEach { $0.setData(Data(), forType: transient) }
            board.clearContents()
            if !saved.isEmpty { board.writeObjects(saved) }
            done(text?.isEmpty == false ? text : nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { check(after: 0.05) }
    }
}

/// API keys in the login keychain, readable only by Nook.
enum Keychain {
    private static let service = "dev.nook.app.ai"

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether a key is saved, without decrypting it: safe on the main thread. Reading the secret can show the
    /// keychain's "Nook wants to use your confidential information" dialog (after a signature change) and block.
    static func exists(_ account: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnAttributes as String: true]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func save(_ value: String?, for account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        SecItemAdd(item as CFDictionary, nil)
    }
}
