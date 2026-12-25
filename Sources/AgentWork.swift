import Foundation

// MARK: What an agent is doing
//
// The pieces the Agents tab is made of. They are the same for both sources: the hooks of an agent in a terminal
// (Agents.swift) and T3 Code's database (T3Code.swift).

extension AgentHub {
    /// Who runs the session. Claude Code and Codex report through their hooks; T3 Code runs other agents too, so this is an
    /// open list: an unknown agent still gets a name and a neutral sign.
    struct Provider: RawRepresentable, Codable, Hashable {
        let rawValue: String
        init(rawValue: String) { self.rawValue = rawValue }
        /// T3 Code's name of the agent: "claudeAgent" is Claude Code behind its SDK.
        init(driver: String) { self.init(rawValue: driver == "claudeAgent" ? "claude" : driver) }

        static let claude = Provider(rawValue: "claude"), codex = Provider(rawValue: "codex")

        private static let titles = ["claude": "Claude", "codex": "Codex", "antigravity": "Antigravity", "opencode": "OpenCode",
                                     "cursor": "Cursor", "grok": "Grok", "kiro": "Kiro", "muse": "Muse", "pi": "Pi", "fx": "fx",
                                     "acpRegistry": "ACP"]
        var title: String { Self.titles[rawValue] ?? (rawValue.prefix(1).uppercased() + rawValue.dropFirst()) }
    }

    /// One tool call: what the agent does now, or did last.
    struct Step: Equatable {
        enum Kind { case command, edit, read, search, web, agent, question, other }

        let id: String, tool: String
        /// What the call is about: "Views.swift", "npm test".
        let text: String
        let started: Date
        var ended: Date?

        init(id: String, tool: String, input: [String: Any], started: Date, ended: Date? = nil) {
            let about = AgentHub.subject(tool: tool, input: input) ?? tool
            text = about.count > 90 ? String(about.prefix(90)) + "…" : about
            (self.id, self.tool, self.started, self.ended) = (id, tool, started, ended)
        }

        /// Which call to show: the one a hook told about, or the one in T3 Code's database when it was `reading`. The hook
        /// comes when a call really begins, so its open call runs, and later ones in the database wait behind it. A call the
        /// database still has open after the hook's one ended runs beside it. One that began well after the hook's open call
        /// belongs to a later message: the hook that tells the end got lost.
        static func now(hook: Step?, read: Step?, since start: Date, reading: Date) -> Step? {
            guard let hook, hook.started >= start else { return read }   // of an earlier turn
            guard let read else { return hook }
            if hook.id == read.id {
                var step = hook
                step.ended = hook.ended ?? read.ended
                return step
            }
            if hook.ended == nil && read.started.timeIntervalSince(hook.started) < 2 { return hook }
            if read.ended == nil && reading > hook.started { return read }
            return hook.started > read.started ? hook : read
        }

        var kind: Kind {
            switch tool {
            case "Bash", "BashOutput", "KillShell", "Monitor", "shell", "exec_command", "local_shell": .command
            case "Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch": .edit
            case "Read", "NotebookRead", "view_image": .read
            case "Grep", "Glob", "LS", "Search", "ToolSearch": .search
            case "WebSearch", "WebFetch": .web
            case "Agent", "Task", "SendMessage", "mcp__t3-code__delegate_task": .agent
            case "AskUserQuestion", "ExitPlanMode": .question
            default: .other
            }
        }

        var icon: String {
            switch kind {
            case .command: "terminal"
            case .edit: "pencil"
            case .read: "doc.text"
            case .search: "magnifyingglass"
            case .web: "globe"
            case .agent: "person.2"
            case .question: "questionmark.bubble"
            case .other: tool.hasPrefix("mcp__") ? "puzzlepiece.extension" : "sparkles"
            }
        }
    }

    /// An agent another agent started: a subagent, a delegated task.
    struct Helper: Identifiable, Equatable {
        enum State { case working, waiting, done, failed, stopped }

        let id: String
        var title: String
        /// "Explore", "general-purpose": known from hooks only.
        var kind: String?
        var provider: Provider
        var model: String?
        var state: State
        var started: Date
        var ended: Date?
        var step: Step?
        var steps = 0
        /// Agents it started itself that still work.
        var inner = 0
        /// Its id in the hooks' events.
        var agent: String?
        /// Its thread in T3 Code.
        var thread: String?

        init(id: String, title: String, kind: String? = nil, provider: Provider, model: String? = nil, state: State = .working,
             started: Date) {
            (self.id, self.title, self.kind, self.provider, self.model) = (id, title, kind, provider, model)
            (self.state, self.started) = (state, started)
        }

        var isLive: Bool { state == .working || state == .waiting }

        mutating func end(_ state: State, at date: Date) {
            (self.state, ended) = (state, ended ?? date)
            if step?.ended == nil { step?.ended = ended }
        }
    }

    /// Work the agent left running: a command, a watcher.
    struct Background: Identifiable, Equatable {
        let id: String
        let text: String
        /// The turn goes on when it ends.
        var awaited = false
        /// Waits for the user, for example a login in the browser.
        var needsYou = false

        /// T3 Code's list of a thread. Subagents and delegated tasks have rows of their own.
        init?(t3 task: [String: Any]) {
            let kind = task["kind"] as? String ?? ""
            guard let id = task["taskId"] as? String, kind != "subagent", task["childThreadId"] as? String == nil else { return nil }
            self.init(id: id, task)
            awaited = (task["awaited"] as? Bool ?? false) || kind == "background_task"
            needsYou = task["needsUserAction"] as? Bool ?? false
        }

        /// Claude Code's list at the end of a turn.
        init?(hook task: [String: Any]) {
            guard let id = task["id"] as? String, !AgentHub.agentTasks.contains(task["type"] as? String ?? "") else { return nil }
            self.init(id: id, task)
        }

        private init(id: String, _ task: [String: Any]) {
            self.id = id
            let command = AgentHub.commandLine(task["command"] as? String ?? "")
            text = AgentHub.firstLine(task["description"] as? String, limit: 90)
                ?? (command.isEmpty ? L("команда в фоне") : String(command.prefix(90)))
        }
    }

    /// Background tasks that are agents: the turn is not over while they work.
    static let agentTasks: Set<String> = ["subagent", "workflow", "teammate", "cloud session"]

    /// The agent's own to-do list.
    struct Plan: Equatable {
        enum State { case pending, active, done }
        struct Item: Equatable { let text: String; let state: State }

        let items: [Item]
        var done: Int { items.filter { $0.state == .done }.count }
        /// What it works on; nothing marked: the first item that is left.
        var current: Item? { items.first { $0.state == .active } ?? items.first { $0.state == .pending } }

        /// T3 Code: {text, status}; Claude Code's TodoWrite: {content, status}; Codex's update_plan: {step, status}.
        init?(_ list: [[String: Any]]) {
            items = list.compactMap { item in
                guard let text = (item["text"] ?? item["content"] ?? item["step"] ?? item["title"]) as? String, !text.isEmpty else { return nil }
                let state: State = switch item["status"] as? String {
                case "completed", "done": .done
                case "in_progress", "inProgress", "running": .active
                default: .pending
                }
                return Item(text: text, state: state)
            }
            if items.isEmpty { return nil }
        }

        init?(json: String?) {
            guard let json, let list = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return nil }
            self.init(list)
        }
    }

    // MARK: Words

    /// What the person asked for, in one line. nil: the prompt holds no words of a person (a finished subagent woke the agent).
    static func task(from raw: String?, limit: Int = 200) -> String? {
        guard let raw else { return nil }
        var text = String(raw.prefix(4000)).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<task-notification>") { return nil }
        // Added by the app around the agent: goes with its content. Other tags wrap the person's own text and only lose the tag.
        let added = #"(?s)<(system-reminder|environment_context|external_codex_apps[a-z_]*|command-[a-z-]+|local-command-[a-z-]+)\b[^>]*>.*?(?:</\1>|\z)"#
        text = text.replacingOccurrences(of: added, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"</?[a-z][a-z0-9_-]*(?:\s[^<>]*)?>"#, with: "", options: .regularExpression)
        return firstLine(text, limit: limit)
    }

    /// The background tasks a prompt reports as ended. nil: a person wrote the prompt.
    static func endedTasks(in prompt: String?) -> [(id: String, state: Helper.State)]? {
        guard let prompt, prompt.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification>") else { return nil }
        func value(_ tag: String, in text: String) -> String? {
            guard let open = text.range(of: "<\(tag)>"),
                  let end = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
            return text[open.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return prompt.components(separatedBy: "<task-notification>").compactMap { part in
            guard let id = value("task-id", in: part) else { return nil }
            switch value("status", in: part) {
            case "completed": return (id, .done)
            case "failed": return (id, .failed)
            default: return (id, .stopped)
            }
        }
    }

    /// "claude-opus-5-6[1m]" → "Opus 5.6", "gemini-4-carbon" → "Gemini 4 Carbon", "gpt-6" → "GPT 6".
    static func modelName(_ id: String) -> String {
        var name = id.split(separator: "/").last.map(String.init) ?? id
        if let cut = name.firstIndex(where: { "[:@".contains($0) }) { name = String(name[..<cut]) }
        var words: [String] = []
        for part in name.split(separator: "-").map(String.init) {
            if part == "claude" || (part.count == 8 && Int(part) != nil) { continue }   // the maker, the release date
            // "5-6" is one version number.
            if let last = words.last, part.allSatisfy(\.isNumber), last.allSatisfy({ $0.isNumber || $0 == "." }) {
                words[words.count - 1] = "\(last).\(part)"
            } else {
                words.append(part)
            }
        }
        if words.isEmpty { return id }
        return words.map { $0 == "gpt" ? "GPT" : $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// First line with words in it.
    static func firstLine(_ text: String?, limit: Int) -> String? {
        guard let line = text?.split(whereSeparator: \.isNewline).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }

    /// The telling part of a command in one line: no shell around it, no comments, folders and variables that only set the
    /// stage, files by their names, secrets hidden.
    static func commandLine(_ command: String) -> String {
        var text = String(command.prefix(4000)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let shell = text.range(of: #"^(?:/bin/|/usr/bin/)?(?:zsh|bash|sh) -l?c ['"]?"#, options: .regularExpression) {
            let quote = text[shell].last
            text.removeSubrange(shell)
            if quote == "'" || quote == "\"", text.last == quote { text.removeLast() }
        }
        let setup = #"^(?:#[^\n]*\n|(?:cd\s+|(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*=)(?:"[^"]*"|'[^']*'|[^\s;&]*)[ \t]*(?:&&|;|\n))\s*"#
        while let step = text.range(of: setup, options: .regularExpression), step.upperBound < text.endIndex { text.removeSubrange(step) }
        let path = #"(?<![\w./:])(?:~|/(?:Users|home|private|tmp|var|opt|usr|bin|etc|Volumes|Applications|Library|System))/(?:[^\s"';&|<>()]*/)?([^\s"';&|<>()/]+)"#
        return masked((firstLine(text, limit: 400) ?? "").replacingOccurrences(of: path, with: "$1", options: .regularExpression))
    }

    /// "Views.swift", "npm test", "Figma · get_screenshot": what a call is about. nil: the tool's name says it all.
    static func subject(tool: String, input: [String: Any]) -> String? {
        func text(_ keys: [String]) -> String? {
            for key in keys { if let value = input[key] as? String, !value.isEmpty { return value } }
            return nil
        }
        func file(_ keys: [String]) -> String? { text(keys).map { ($0 as NSString).lastPathComponent } }
        func host(_ keys: [String]) -> String? { text(keys).flatMap { URL(string: $0)?.host } }
        func command(_ keys: [String]) -> String? {
            let raw = text(keys) ?? keys.lazy.compactMap { input[$0] as? [String] }.first?.joined(separator: " ")
            return raw.map(commandLine).flatMap { $0.isEmpty ? nil : $0 }
        }

        switch tool {
        case "Bash", "Monitor", "shell", "exec_command", "local_shell": return text(["description"]) ?? command(["command", "cmd"])
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit", "NotebookRead", "view_image": return file(["file_path", "notebook_path", "path"])
        case "apply_patch":
            let files = outcomes(tool: tool, input: input, response: nil, ok: true).compactMap { outcome -> String? in
                if case .file(let path, _, _, _, _) = outcome { return (path as NSString).lastPathComponent }
                return nil
            }
            guard let first = files.first else { return nil }
            return files.count > 1 ? "\(first) +\(files.count - 1)" : first
        case "Grep", "Glob": return text(["pattern"]).map { L("«\($0)»") }
        case "Search", "WebSearch": return text(["query"])
        case "ToolSearch":
            // "select:TaskStop,mcp__figma__get_screenshot": the names alone.
            let names = text(["query"]).map { $0.replacingOccurrences(of: #"select:|mcp__[^,]*?__(?=[a-z])"#, with: "", options: .regularExpression) }
            return names.map { L("инструменты: \($0.replacingOccurrences(of: ",", with: ", "))") }
        case "WebFetch": return host(["url"])
        case "Task", "Agent", "mcp__t3-code__delegate_task": return text(["description", "title"]) ?? firstLine(text(["prompt", "task"]), limit: 90)
        case "SendMessage": return text(["summary"])
        case "Skill": return text(["skill", "command"])
        case "AskUserQuestion": return (input["questions"] as? [[String: Any]])?.first?["question"] as? String
        case "TodoWrite", "update_plan", "ExitPlanMode": return nil
        default: break
        }
        if tool.hasPrefix("mcp__") {
            let parts = tool.dropFirst(5).components(separatedBy: "__")
            guard parts.count >= 2 else { return nil }
            return "\(parts[0].components(separatedBy: "_").last ?? parts[0]) · \(parts[1])"
        }
        // Other agents name their tools and fields their own way.
        return file(["file_path", "path", "Path", "AbsolutePath", "TargetFile"]) ?? command(["command", "CommandLine"])
            ?? text(["query", "Query", "pattern"]) ?? host(["url", "Url"]) ?? firstLine(text(["description", "summary", "title"]), limit: 90)
    }
}
