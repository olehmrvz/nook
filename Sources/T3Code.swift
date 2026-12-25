import AppKit
import SQLite3

// MARK: T3 Code
//
// T3 Code runs Claude Code, Codex, Antigravity and other agents and keeps every thread, turn, tool call and subagent in
// its own database, `~/.t3/userdata/statev2.sqlite`. Nook's hooks already hear Claude Code inside T3 Code, but they do
// not know the thread's title, the model or what each subagent does, and agents without hooks say nothing at all. This
// reader adds that.
//
// The file is opened read-only and never written. One reading is one short transaction: a long one would keep T3 Code
// from trimming its log. Nothing is read while T3 Code's server is not running. The format is T3 Code's own and may
// change: after a failed query the reader rests for a minute, and the tab goes on with the hooks alone.

/// One thread of T3 Code as Nook shows it: its last turn.
struct T3Thread: Identifiable, Equatable {
    enum Phase { case working, waiting, done, failed, stopped }

    let id: String
    var title = "", project = "", folder = ""
    var branch: String?
    var provider = AgentHub.Provider.claude
    var model: String?, effort: String?
    /// How the agent's hooks name this conversation: "claude:<session id>".
    var session: String?
    var phase = Phase.working
    /// The turn is over, but agents it started still work: T3 Code wakes the main agent when they finish.
    var holding = false
    var started: Date?, ended: Date?
    /// The last step or message. What T3 Code writes after the turn (checkpoints, titles) does not count.
    var active = Date.distantPast
    var prompt: String?
    var step: AgentHub.Step?
    var steps = 0
    /// The agent's last message as it wrote it (Markdown, at most 12 000 characters), and its beginning without the markup.
    var words: String?, said: String?
    var helpers: [AgentHub.Helper] = []
    var background: [AgentHub.Background] = []
    var plan: AgentHub.Plan?
    /// How full the agent's context is, 0…1.
    var context: Double?
    var question: String?, failure: String?
    /// The answers the question offers.
    var choices: [String] = []
    /// When a question or a request of this thread was last answered in T3 Code.
    var answered: Date?
    /// The user put the thread away in T3 Code (settled, snoozed): a finished turn is not news any more.
    var away = false

    var finished: Bool { phase == .done || phase == .failed || phase == .stopped }
    /// Nothing to show any more: put away in T3 Code, or finished long ago.
    func isOver(at now: Date, ttl: TimeInterval) -> Bool { finished && (away || now.timeIntervalSince(ended ?? .distantPast) > ttl) }
}

final class T3Code: ObservableObject {
    enum State: Equatable { case off, missing, stopped, unreadable, reading }

    struct Snapshot: Equatable {
        var threads: [T3Thread] = []
        /// The thread of a delegated task → the thread it works for.
        var parents: [String: String] = [:]
        /// A conversation as the hooks name it ("claude:<session id>") → its thread.
        var natives: [String: String] = [:]
    }

    /// A changed file, a test run, a commit of a thread whose agent has no hooks.
    struct Found { let thread: String; let outcome: AgentHub.Outcome; let at: Date }

    static let bundleID = "com.t3tools.t3code"

    @Published private(set) var state = State.missing

    /// Nobody looks (the screens rest, a game is on): read rarely. Not never: a question still has to reach the notch.
    var isQuiet: () -> Bool = { false }
    /// The panel shows agents right now: read often.
    var isWatched: () -> Bool = { false }
    /// Threads whose agents report through hooks, and when they last did.
    var heard: () -> [String: Date] = { [:] }
    /// Every good reading, also one that found nothing new: the hub decides by time what a quiet thread means.
    var onReading: ((Snapshot, [Found], Date) -> Void)?
    /// The user switched T3 Code off.
    var onOff: (() -> Void)?

    private var timer: Timer?
    private var busy = false, again = false
    private var last = Snapshot()
    private let queue = DispatchQueue(label: "nook.t3", qos: .utility)

    // Only on `queue`:
    private var db: OpaquePointer?, opened = ""
    private var statements: [String: OpaquePointer] = [:]
    private var server: Int32 = 0, version: Int64 = -1, retry = Date.distantPast
    /// What was read of a thread, so that each tool call is read once.
    private struct Known {
        /// Tool calls counted so far, per turn and per agent.
        var counted: [String: (ordinal: Int64, steps: Int)] = [:]
        /// Results told so far, per thread: its own and those of its agents. Not per turn: a queued message begins the next
        /// one at once, before the last results are read.
        var told: [String: Told] = [:]
    }
    private struct Told {
        /// Whose hooks tell the results, if it has them.
        let voice: String
        /// The last tool call whose outcome was told, and the ones that still ran then.
        var ordinal: Int64 = -1, open: [Int64] = []
    }
    /// By main thread, as long as the thread is read.
    private var known: [String: Known] = [:], lastRead = Date.distantPast
    private var followed: Set<String> = []

    /// Another folder is for checks with made-up threads: `open /Applications/Nook.app --args -t3Folder <path>`.
    static var folder: URL {
        if let path = UserDefaults.standard.string(forKey: "t3Folder"), !path.isEmpty { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata")
    }

    // MARK: Schedule (main thread)

    /// Reads now and plans the next reading.
    func poll() {
        timer?.invalidate()
        timer = nil
        guard Settings.t3Code else {
            guard state != .off else { return }
            state = .off
            last = Snapshot()
            queue.async { self.close() }
            onOff?()
            return
        }
        guard !busy else { again = true; return }
        busy = true
        let heard = self.heard(), ttl = Settings.finishedSessionTTL, begun = Date()
        queue.async { [weak self] in
            guard let self else { return }
            let result = self.reading(heard: heard, ttl: ttl, now: begun)
            DispatchQueue.main.async { self.finish(result, begun: begun) }
        }
    }

    private func finish(_ result: Reading, begun: Date) {
        busy = false
        guard Settings.t3Code else { return poll() }
        var now = State.reading, found: [Found] = []
        switch result {
        case .idle(let why): (now, last) = (why, Snapshot())
        case .same: break
        case .new(let snapshot, let news): (last, found) = (snapshot, news)
        }
        if state != now { state = now }
        onReading?(last, found, begun)
        if again {
            again = false
            poll()
        } else {
            schedule()
        }
    }

    private func schedule() {
        let pause: TimeInterval
        switch state {
        case .reading where isQuiet(): pause = 20
        case .reading where isWatched(): pause = 1.2
        case .reading: pause = last.threads.contains { !$0.finished } ? 3 : 5
        default: pause = 15
        }
        let next = Timer(timeInterval: pause, repeats: false) { [weak self] _ in self?.poll() }
        next.tolerance = pause * 0.2
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    // MARK: Reading (on `queue`)

    private enum Reading { case idle(State), same, new(Snapshot, [Found]) }

    private func reading(heard: [String: Date], ttl: TimeInterval, now: Date) -> Reading {
        let path = Self.folder.appendingPathComponent("statev2.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { close(); return .idle(.missing) }
        let running = Self.serverID()
        guard running > 0 else { close(); return .idle(.stopped) }
        // T3 Code started anew: the same threads go on, and what was read of them stays read.
        if running != server || path != opened { close(forget: path != opened) }
        server = running
        guard now >= retry else { return .idle(.unreadable) }
        let before = known
        do {
            if db == nil { try open(path) }
            // Changes only when another connection wrote something: an idle T3 Code costs one tiny query.
            let fresh = try first("PRAGMA data_version") { $0.int(0) } ?? 0
            if fresh == version { return .same }
            try run("BEGIN")
            defer { try? run("COMMIT") }
            let (new, found) = try snapshot(heard: heard, ttl: ttl, now: now)
            (version, lastRead) = (fresh, now)
            return .new(new, found)
        } catch Failure.busy {
            // Never read yet: an empty "nothing new" would tell the hub that all threads are gone.
            guard version >= 0 else { close(); return .idle(.unreadable) }
            known = before   // the results read so far go with this reading: the next one tells them
            return .same
        } catch {
            NSLog("Nook: T3 Code's database is not readable: %@", "\(error)")
            close()
            retry = now.addingTimeInterval(60)
            return .idle(.unreadable)
        }
    }

    /// The process that writes the database, 0 when T3 Code is closed.
    static func serverID() -> Int32 {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("server-runtime.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (info["pid"] as? NSNumber)?.int32Value, pid > 1, let process = AgentHub.process(pid) else { return 0 }
        // The file outlives a crash, and another program may have the number by now: that one is younger than the file.
        if let text = info["startedAt"] as? String, let started = stamp.date(from: text),
           TimeInterval(process.kp_proc.p_un.__p_starttime.tv_sec) > started.timeIntervalSince1970 + 5 { return 0 }
        return pid
    }

    private func snapshot(heard: [String: Date], ttl: TimeInterval, now: Date) throws -> (Snapshot, [Found]) {
        var result = Snapshot(), found: [Found] = []
        var heads: [String: Head] = [:], children: [String: [String]] = [:], sources: [String: [Source]] = [:]
        var open = Set(try rows(Query.candidates, [Self.stamp.string(from: now.addingTimeInterval(-ttl))]) { $0.text(0) })
        open.formUnion(heard.filter { now.timeIntervalSince($0.value) < ttl }.keys)
        open.formUnion(followed)
        while let id = open.popFirst() {
            guard heads[id] == nil, let head = try first(Query.head, [id], Head.init) else { continue }
            heads[id] = head
            if let root = head.root, heads[root] == nil { open.insert(root) }
        }
        for (id, head) in heads {
            if let root = head.root {
                result.parents[id] = root
                children[root, default: []].append(id)
            }
            sources[id] = try rows(Query.sources, [id], Source.init)
            for source in sources[id] ?? [] { if let session = source.session { result.natives[session] = id } }
        }
        for (id, head) in heads where head.root == nil {
            if head.gone { continue }
            guard var turn = try first(Query.turn, [id], Turn.init) else { continue }   // no turn yet, or only imported
            turn.runs = try first(Query.runs, [id, turn.start]) { $0.text(0) } ?? turn.runs
            let source = sources[id]?.first { $0.id == head.source } ?? sources[id]?.first
            let t = try thread(id, head, turn, source, children: children[id] ?? [], now: now)
            result.threads.append(t)
            // The hub has dropped it with its results: should it come back, they are told again.
            guard !t.isOver(at: now, ttl: ttl) else { known[id]?.told = [:]; continue }
            // Each result is told once. Where the agent has hooks, these tell it: an agent's also what its subagents do, a
            // delegated agent's what it does itself.
            let isSilent = { (voice: String, since: Date?) in heard[voice].map { $0 < since ?? .distantPast } ?? true }
            var told = (known[id]?.told ?? [:]).filter { isSilent($0.value.voice, lastRead) }
            if !isSilent(id, turn.started) {
                told[id] = nil
            } else if told[id] == nil, let start = try first(Query.firstItem, [turn.runs], { $0.int(0) }) {
                told[id] = Told(voice: id, ordinal: start - 1)
            }
            for helper in t.helpers {
                guard let agent = helper.thread else { continue }
                let isDelegated = helper.agent == agent, voice = isDelegated ? agent : id
                if !isSilent(voice, isDelegated ? nil : helper.started) { told[agent] = nil } else if told[agent] == nil { told[agent] = Told(voice: voice) }
            }
            for source in told.keys { found += try outcomes(of: source, for: id, &told[source]!) }
            known[id, default: Known()].told = told
        }
        result.threads.sort { $0.id < $1.id }
        found.sort { $0.at < $1.at }   // several threads, one list
        // A thread that finished long ago is let go, else each one would be read as long as Nook runs.
        followed = Set(result.threads.filter { !$0.isOver(at: now, ttl: ttl) }.map(\.id))
        let read = Set(result.threads.map(\.id))
        known = known.filter { read.contains($0.key) }
        return (result, found)
    }

    private func thread(_ id: String, _ head: Head, _ turn: Turn, _ source: Source?, children: [String], now: Date) throws -> T3Thread {
        var t = T3Thread(id: id)
        (t.title, t.project, t.folder, t.branch) = (head.title, head.project, head.folder, head.branch)
        t.provider = AgentHub.Provider(driver: source?.driver ?? turn.provider ?? head.provider)
        (t.model, t.effort) = ((turn.model ?? head.model).map(AgentHub.modelName), turn.effort ?? head.effort)
        (t.session, t.context) = (source?.session, source?.context)
        (t.started, t.ended, t.away) = (turn.started, turn.ended, head.away)
        t.background = source?.tasks ?? []
        t.prompt = try rows(Query.prompts, [id]) { AgentHub.task(from: $0.text(0)) }.first
        t.steps = try steps(Query.turnSteps, turn.runs, key: turn.key, of: id)
        t.step = try first(Query.liveStep, [id]) { Self.step($0, now: now) } ?? first(Query.lastStep, [turn.id]) { Self.step($0, now: now) }
        let words = try first(Query.words, [turn.id]) { (text: $0.text(0), at: $0.date(1)) }
        if let text = words?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            (t.words, t.said) = (text, String(AgentHub.plain(text).prefix(400)))
        }
        t.helpers = try rows(Query.helpers, [id, turn.runs], Worker.init).map { try helper($0, of: id, now: now) }
        t.plan = try first(Query.plan, [id, turn.runs]) { AgentHub.Plan(json: $0.text(0)) }
        t.active = [turn.started, t.step?.started, t.step?.ended, words?.at].compactMap { $0 }.max() ?? turn.started ?? .distantPast

        // A delegated task's question is asked in T3 Code's main thread too: the thread waits for the user.
        var asks = false
        for one in [id] + children {
            if let request = try first(Query.request, [one], { $0.text(0) ?? "" }) {
                asks = true
                if t.question == nil, !request.isEmpty { t.question = AgentHub.firstLine(request, limit: 160) }
            }
            if let item = try first(Query.question, [one], { (text: $0.text(0) ?? "", choices: $0.text(1) ?? "") }) {
                asks = true
                if t.question == nil, !item.text.isEmpty {
                    t.question = AgentHub.firstLine(item.text, limit: 300)
                    t.choices = item.choices.split(whereSeparator: \.isNewline).map(String.init)
                }
            }
            let answered = try first(Query.answered, [one]) { $0.date(0) }
            t.answered = [t.answered, answered].compactMap { $0 }.max()
        }
        if let task = t.background.first(where: \.needsYou) {
            asks = true
            t.question = t.question ?? task.text
        }

        if asks {
            t.phase = .waiting
        } else if turn.ended == nil && turn.isLive {
            t.phase = .working
        } else if t.helpers.contains(where: { $0.state == .working }) || t.background.contains(where: \.awaited) {
            (t.phase, t.holding) = (.working, true)
        } else {
            switch turn.status {
            case "completed": t.phase = .done
            case "failed":
                t.phase = .failed
                t.failure = try first(Query.failure, [id, turn.id]) { AgentHub.firstLine($0.text(0), limit: 200) } ?? L("T3 Code не назвал причину")
            default: t.phase = .stopped
            }
        }
        return t
    }

    private func helper(_ a: Worker, of thread: String, now: Date) throws -> AgentHub.Helper {
        var h = AgentHub.Helper(id: a.id, title: a.title, provider: AgentHub.Provider(driver: a.driver), state: a.state, started: a.started ?? now)
        // The hooks name a delegated agent by its thread.
        (h.model, h.ended, h.agent, h.thread) = (a.model.map(AgentHub.modelName), a.ended, a.agent ?? a.child, a.child)
        guard let child = a.child else { return h }
        h.steps = try steps(Query.threadSteps, child, key: child, of: thread)
        guard h.state == .working || h.state == .waiting else { return h }
        h.step = try first(Query.liveStep, [child]) { Self.step($0, now: now) } ?? first(Query.lastThreadStep, [child]) { Self.step($0, now: now) }
        h.inner = Int(try first(Query.inner, [child]) { $0.int(0) } ?? 0)
        return h
    }

    /// Counts tool calls and reads each one once.
    private func steps(_ sql: String, _ value: String, key: String, of thread: String) throws -> Int {
        var now = known[thread]?.counted[key] ?? (ordinal: -1, steps: 0)
        try each(sql, [value, now.ordinal]) { row in
            guard let ordinal = row.int(1) else { return }
            now = (ordinal, now.steps + Int(row.int(0) ?? 0))
        }
        known[thread, default: Known()].counted[key] = now
        return now.steps
    }

    /// New results of the thread `source`, listed under `thread`.
    private func outcomes(of source: String, for thread: String, _ told: inout Told) throws -> [Found] {
        var items = try told.open.compactMap { try first(Query.outcome, [source, $0], Item.init) }
        items += try rows(Query.outcomes, [source, told.ordinal], Item.init).reversed()
        (told.ordinal, told.open) = (max(told.ordinal, items.last?.ordinal ?? -1), items.filter(\.live).map(\.ordinal))
        return items.flatMap { item in item.outcomes.map { Found(thread: thread, outcome: $0, at: item.ended) } }
    }

    private static func step(_ row: Row, now: Date) -> AgentHub.Step? {
        guard let id = row.text(0), let type = row.text(1) else { return nil }
        let live = Query.isLive(row.text(2))
        let tool: String, input: [String: Any]
        switch type {
        case "command_execution": (tool, input) = ("Bash", ["command": row.text(6) ?? ""])
        case "file_change": (tool, input) = ("Edit", ["file_path": row.text(7) ?? ""])
        case "web_search", "file_search": (tool, input) = ("Search", ["query": row.text(8) ?? ""])
        case "subagent": (tool, input) = ("Agent", ["description": row.text(9) ?? ""])
        default:
            tool = row.text(5) ?? ""
            input = row.text(6).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        }
        let started = row.date(3) ?? now
        return AgentHub.Step(id: id, tool: tool, input: input, started: started, ended: live ? nil : row.date(4) ?? started)
    }

    // MARK: SQLite (on `queue`)

    private enum Failure: Error { case busy, broken(String) }

    private func open(_ path: String) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw Failure.broken("open: \(code)")
        }
        sqlite3_busy_timeout(handle, 80)
        (db, opened, version) = (handle, path, -1)
    }

    /// `forget`: the hub drops the threads too, so the next reading tells everything again.
    private func close(forget: Bool = true) {
        statements.values.forEach { sqlite3_finalize($0) }
        statements = [:]
        sqlite3_close_v2(db)
        (db, opened, version) = (nil, "", -1)
        if forget { (known, followed) = ([:], []) }
    }

    private func run(_ sql: String) throws { try each(sql, []) { _ in } }

    private func first<T>(_ sql: String, _ values: [Any] = [], _ map: (Row) -> T?) throws -> T? {
        try rows(sql, values, map).first
    }

    private func rows<T>(_ sql: String, _ values: [Any] = [], _ map: (Row) -> T?) throws -> [T] {
        var list: [T] = []
        try each(sql, values) { if let value = map($0) { list.append(value) } }
        return list
    }

    private func each(_ sql: String, _ values: [Any], _ body: (Row) -> Void) throws {
        let statement: OpaquePointer
        if let ready = statements[sql] {
            statement = ready
        } else {
            var fresh: OpaquePointer?
            let code = sqlite3_prepare_v2(db, sql, -1, &fresh, nil)
            guard code == SQLITE_OK, let fresh else { throw failure(code) }
            statements[sql] = fresh
            statement = fresh
        }
        // Reset lets go of the read lock at once.
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        for (index, value) in values.enumerated() {
            switch value {
            case let number as Int64: sqlite3_bind_int64(statement, Int32(index + 1), number)
            default: sqlite3_bind_text(statement, Int32(index + 1), "\(value)", -1, Self.copied)
            }
        }
        while true {
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW else {
                if code == SQLITE_DONE { return }
                throw failure(code)
            }
            body(Row(statement: statement))
        }
    }

    private func failure(_ code: Int32) -> Failure {
        let primary = code & 0xff
        if primary == SQLITE_BUSY || primary == SQLITE_LOCKED { return .busy }
        return .broken("\(code) \(String(cString: sqlite3_errmsg(db)))")
    }

    /// SQLITE_TRANSIENT: SQLite keeps its own copy of the text.
    private static let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    fileprivate static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // MARK: Opening a thread

    /// `t3code://threads/<environment>/<thread>` shows the thread in T3 Code. Reads a file: not on the main thread.
    static func link(to thread: String) -> URL? {
        guard let raw = try? String(contentsOf: folder.appendingPathComponent("environment-id"), encoding: .utf8) else { return nil }
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        guard let place = raw.trimmingCharacters(in: .whitespacesAndNewlines).addingPercentEncoding(withAllowedCharacters: plain),
              let name = thread.addingPercentEncoding(withAllowedCharacters: plain), !place.isEmpty, !name.isEmpty else { return nil }
        return URL(string: "t3code://threads/\(place)/\(name)")
    }
}

// MARK: Rows

private struct Row {
    let statement: OpaquePointer

    func text(_ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: bytes)
    }
    func int(_ index: Int32) -> Int64? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, index)
    }
    func number(_ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }
    func date(_ index: Int32) -> Date? { text(index).flatMap { T3Code.stamp.date(from: $0) } }
}

/// The thread itself.
private struct Head {
    let title, project, folder, provider: String
    let branch, model, effort: String?
    /// The main thread, when this one belongs to a delegated task or a workflow step.
    let root: String?
    /// The conversation the thread uses now.
    let source: String?
    let gone, away: Bool

    /// What T3 Code calls a thread before it has a name, in the languages of its interface. It says nothing about the
    /// thread: what you asked for stands in its place.
    static let nameless: Set = ["New thread", "Neuer Thread", "Новый тред", "Nuevo hilo", "Nouveau fil", "Nowy wątek", "Nova thread",
                                "Ny tråd", "新しいスレッド", "새 스레드", "新建会话"]

    init?(_ row: Row) {
        (title, project) = (row.text(0).flatMap { Self.nameless.contains($0) ? nil : $0 } ?? "", row.text(1) ?? "")
        folder = row.text(7) ?? row.text(2) ?? ""
        provider = row.text(3) ?? ""
        gone = row.int(4) == 1
        away = row.text(13) == "settled" || (row.date(14) ?? .distantPast) > Date()
        (branch, model, effort) = (row.text(6), row.text(8), row.text(9))
        let child = row.text(11) == "subagent" || row.text(12) != nil
        root = child && row.text(10) != row.text(5) ? row.text(10) : nil
        source = row.text(15)
    }
}

/// One turn: from the user's message to the agent's last word. When its background agents wake it, the agent goes on in a new
/// run, and T3 Code gives that run the start of the one before: together they are the turn.
private struct Turn {
    let id, status, start: String
    /// All runs of the turn, a JSON list.
    var runs: String
    let provider, model, effort: String?
    let started, ended: Date?
    var isLive: Bool { ["preparing", "starting", "running", "waiting"].contains(status) }
    /// The same while the turn goes on.
    let key: String

    init?(_ row: Row) {
        guard let id = row.text(0) else { return nil }
        (self.id, status, provider) = (id, row.text(1) ?? "", row.text(2))
        (start, started, ended) = (row.text(3) ?? "", row.date(3), row.date(4))
        (model, effort) = (row.text(5), row.text(6))
        (runs, key) = ("[\"\(id)\"]", "\(row.text(7) ?? "") \(start)")
    }
}

/// The agent's own conversation behind a thread.
private struct Source {
    let id: String
    let driver, session: String?
    let context: Double?
    let tasks: [AgentHub.Background]

    init?(_ row: Row) {
        guard let id = row.text(0) else { return nil }
        self.id = id
        driver = row.text(1)
        session = row.text(2).map { AgentHub.Provider(driver: row.text(1) ?? "").rawValue + ":" + $0 }
        if let used = row.number(3), let room = row.number(4), room > 0 { context = min(1, used / room) } else { context = nil }
        let list = row.text(5).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]] } ?? []
        // Subagents have rows of their own (`Worker`).
        tasks = list.compactMap { AgentHub.Background(t3: $0) }
    }
}

/// A subagent or a delegated task.
private struct Worker {
    let id, title, driver: String
    let state: AgentHub.Helper.State
    let child, model, agent: String?
    let started, ended: Date?

    init?(_ row: Row) {
        guard let id = row.text(0) else { return nil }
        (self.id, driver, child) = (id, row.text(2) ?? "", row.text(3))
        switch row.text(1) {
        case "running", "pending", "idle": state = .working
        case "waiting": state = .waiting
        case "completed": state = .done
        case "failed": state = .failed
        default: state = .stopped
        }
        (started, ended) = (row.date(4), row.date(5))
        title = AgentHub.firstLine(row.text(6), limit: 120) ?? ""
        (model, agent) = (row.text(7), row.text(8))
    }
}

/// A finished command or edit, for the list of changes.
private struct Item {
    let ordinal: Int64
    let live: Bool
    let ended: Date
    let outcomes: [AgentHub.Outcome]

    init?(_ row: Row) {
        ordinal = row.int(0) ?? 0
        ended = row.date(8) ?? .distantPast
        live = Query.isLive(row.text(2))
        let ok = row.text(2) == "completed" && (row.int(7) ?? 0) == 0
        switch row.text(1) {
        case _ where live: outcomes = []
        case "command_execution":
            outcomes = AgentHub.outcomes(tool: "Bash", input: ["command": row.text(3) ?? ""], response: row.text(4) ?? "", ok: ok,
                                         interrupted: ["interrupted", "cancelled"].contains(row.text(2) ?? ""))
        default:
            guard ok, let path = row.text(5) else { outcomes = []; return }
            outcomes = Self.files(path, diff: row.text(6) ?? "", changes: row.text(9))
        }
    }

    /// What an edit did, file by file: Codex changes several at once and names them in `changes`. For Claude Code T3 Code
    /// may keep the tool's answer in place of a diff: it tells a new file, and no lines.
    private static func files(_ path: String, diff: String, changes: String?) -> [AgentHub.Outcome] {
        struct Part { var added = 0, removed = 0, created = false, deleted = false }
        var parts = [Part(created: diff.hasPrefix("File created"))], headers = 0, inHunk = false
        diff.enumerateLines { line, _ in
            let last = parts.count - 1
            switch line.first {
            case "@": inHunk = true
            // Before the hunks: "--- /dev/null" is a new file, "+++ /dev/null" a deleted one.
            case "+": if inHunk { parts[last].added += 1 } else if line.hasSuffix(" /dev/null") { parts[last].deleted = true }
            case "-": if inHunk { parts[last].removed += 1 } else if line.hasSuffix(" /dev/null") { parts[last].created = true }
            case "d" where line.hasPrefix("diff "):
                (headers, inHunk) = (headers + 1, false)
                if headers > 1 { parts.append(Part()) }
            default: break
            }
        }
        let list = changes.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]] } ?? []
        var names = list.compactMap { $0["path"] as? String }
        if names.count != parts.count {
            names = [path]
            parts = [parts.reduce(into: Part()) { all, part in
                (all.added, all.removed) = (all.added + part.added, all.removed + part.removed)
                (all.created, all.deleted) = (all.created || part.created, all.deleted || part.deleted)
            }]
        }
        return zip(names, parts).map { .file(path: $0, added: $1.added, removed: $1.removed, created: $1.created, deleted: $1.deleted) }
    }
}

// MARK: Queries

private enum Query {
    static func isLive(_ status: String?) -> Bool { ["pending", "running", "waiting"].contains(status ?? "") }

    private static let live = "('pending','running','waiting')"
    /// What counts as a step: tool calls, not thoughts and messages.
    private static let work = "('command_execution','dynamic_tool','file_change','file_search','web_search')"
    private static func effort(_ table: String) -> String {
        "(SELECT o.value->>'$.value' FROM json_each(\(table).payload_json,'$.modelSelection.options') o WHERE o.value->>'$.id' = 'effort')"
    }
    private static func of(_ sql: String) -> String { sql.replacingOccurrences(of: "@", with: "orchestration_v2_projection_") }

    /// Threads with something going on, and those touched lately.
    static let candidates = of("""
        SELECT thread_id FROM @runs WHERE status IN ('queued','preparing','starting','running','waiting')
        UNION SELECT thread_id FROM @runtime_requests WHERE status = 'pending'
        UNION SELECT thread_id FROM @subagents WHERE status IN \(live)
        UNION SELECT thread_id FROM @provider_threads
            WHERE CASE WHEN json_valid(payload_json) THEN json_array_length(payload_json,'$.pendingBackgroundTasks') > 0 ELSE 0 END
        UNION SELECT thread_id FROM @threads WHERE deleted_at IS NULL AND archived_at IS NULL AND updated_at > ?1
        """)
    static let head = of("""
        SELECT t.title, p.title, p.workspace_root, t.default_provider, t.deleted_at IS NOT NULL OR t.archived_at IS NOT NULL, t.thread_id,
            t.payload_json->>'$.branch', t.payload_json->>'$.worktreePath', t.payload_json->>'$.modelSelection.model', \(effort("t")),
            t.payload_json->>'$.lineage.rootThreadId', t.payload_json->>'$.lineage.relationshipToParent',
            t.payload_json->>'$.lineage.workflowStep', t.payload_json->>'$.settledOverride', t.payload_json->>'$.snoozedUntil',
            t.active_provider_thread_id
        FROM @threads t LEFT JOIN projection_projects p ON p.project_id = t.project_id WHERE t.thread_id = ?1
        """)
    static let sources = of("""
        SELECT provider_thread_id, coalesce(driver, provider), payload_json->>'$.nativeThreadRef.nativeId',
            payload_json->>'$.contextUsage.usedTokens', payload_json->>'$.contextUsage.maxTokens', payload_json->>'$.pendingBackgroundTasks'
        FROM @provider_threads WHERE thread_id = ?1 ORDER BY updated_at DESC
        """)
    /// The turn under way, else the last one.
    static let turn = of("""
        SELECT r.run_id, r.status, r.provider, \(start), r.completed_at, r.payload_json->>'$.modelSelection.model', \(effort("r")), r.thread_id
        FROM @runs r WHERE r.thread_id = ?1 AND r.status <> 'queued' ORDER BY (r.completed_at IS NULL) DESC, r.ordinal DESC LIMIT 1
        """)
    private static let start = "coalesce(payload_json->>'$.workStartedAt', payload_json->>'$.startedAt', requested_at)"
    static let runs = of("SELECT json_group_array(run_id) FROM @runs WHERE thread_id = ?1 AND \(start) = ?2")
    private static func ofTurn(_ runs: String) -> String { "run_id IN (SELECT value FROM json_each(\(runs)))" }
    static let prompts = of("""
        SELECT substr(payload_json->>'$.text', 1, 4000) FROM @turn_items
        WHERE thread_id = ?1 AND type = 'user_message' AND payload_json->>'$.createdBy' = 'user' ORDER BY ordinal DESC LIMIT 5
        """)

    private static let stepColumns = """
        SELECT coalesce(payload_json->>'$.nativeItemRef.nativeId', turn_item_id), type, status, payload_json->>'$.startedAt', payload_json->>'$.completedAt', payload_json->>'$.toolName',
            CASE WHEN type = 'command_execution' THEN substr(payload_json->>'$.input', 1, 2000)
                 WHEN type = 'dynamic_tool' AND length(payload_json->>'$.input') < 20000 THEN payload_json->>'$.input' END,
            payload_json->>'$.fileName', payload_json->>'$.patterns[0]', payload_json->>'$.title'
        FROM @turn_items
        """
    /// The first open call since the agent's last thought or words. Calls made together run in their order, so the others may
    /// still wait for this one: behind a subagent the agent waits for, that takes minutes.
    static let liveStep = of("""
        \(stepColumns) WHERE thread_id = ?1 AND status IN \(live)
            AND (type IN \(work) OR type = 'subagent' AND payload_json->>'$.origin' = 'provider_native')
            AND ordinal > coalesce((SELECT ordinal FROM @turn_items WHERE thread_id = ?1 AND type IN ('reasoning','assistant_message')
                ORDER BY ordinal DESC LIMIT 1), -1)
        ORDER BY ordinal LIMIT 1
        """)
    static let lastStep = of("\(stepColumns) WHERE run_id = ?1 AND type IN \(work) ORDER BY ordinal DESC LIMIT 1")
    static let lastThreadStep = of("\(stepColumns) WHERE thread_id = ?1 AND type IN \(work) ORDER BY ordinal DESC LIMIT 1")
    static let turnSteps = of("SELECT count(*), max(ordinal) FROM @turn_items WHERE \(ofTurn("?1")) AND ordinal > ?2 AND type IN \(work)")
    static let threadSteps = of("SELECT count(*), max(ordinal) FROM @turn_items WHERE thread_id = ?1 AND ordinal > ?2 AND type IN \(work)")
    static let words = of("""
        SELECT substr(payload_json->>'$.text', 1, 12000), updated_at FROM @turn_items
        WHERE run_id = ?1 AND type = 'assistant_message' ORDER BY ordinal DESC LIMIT 1
        """)
    static let helpers = of("""
        SELECT subagent_id, status, driver, child_thread_id, started_at, completed_at, substr(payload_json->>'$.title', 1, 200),
            payload_json->>'$.model', payload_json->>'$.nativeTaskRef.nativeId'
        FROM @subagents WHERE thread_id = ?1 AND (\(ofTurn("?2")) OR status IN \(live)) ORDER BY started_at
        """)
    static let inner = of("SELECT count(*) FROM @subagents WHERE thread_id = ?1 AND status IN \(live)")
    static let plan = of("""
        SELECT payload_json->>'$.steps' FROM @plans WHERE thread_id = ?1 AND \(ofTurn("?2")) AND kind = 'todo_list' ORDER BY rowid DESC LIMIT 1
        """)

    /// Something only the user can answer: a permission, a question, a login.
    static let request = of("""
        SELECT '' FROM @runtime_requests WHERE thread_id = ?1 AND status = 'pending' AND kind <> 'auth_refresh' LIMIT 1
        """)
    static let question = of("""
        SELECT coalesce(payload_json->>'$.questions[0].question', payload_json->>'$.title', payload_json->>'$.label', payload_json->>'$.reason'),
            (SELECT group_concat(o.value->>'$.label', char(10)) FROM json_each(@turn_items.payload_json,'$.questions[0].options') o)
        FROM @turn_items WHERE thread_id = ?1 AND type IN ('user_input_request','secret_request','link_request') AND status IN \(live)
        ORDER BY ordinal DESC LIMIT 1
        """)
    static let answered = of("SELECT max(resolved_at) FROM @runtime_requests WHERE thread_id = ?1")
    static let failure = of("""
        SELECT substr(payload_json->>'$.failure.message', 1, 300) FROM @turn_items
        WHERE thread_id = ?1 AND run_id = ?2 AND type = 'error' ORDER BY ordinal DESC LIMIT 1
        """)

    static let firstItem = of("SELECT min(ordinal) FROM @turn_items WHERE \(ofTurn("?1"))")
    private static let outcomeColumns = """
        SELECT ordinal, type, status, substr(payload_json->>'$.input', 1, 4000), substr(payload_json->>'$.output', -6000),
            payload_json->>'$.fileName', payload_json->>'$.diffStr', payload_json->>'$.exitCode', updated_at, payload_json->>'$.changes'
        FROM @turn_items WHERE thread_id = ?1
        """
    static let outcome = of("\(outcomeColumns) AND ordinal = ?2")
    /// Newest first: of a turn that has been going for hours when Nook starts, its last results count.
    static let outcomes = of("""
        \(outcomeColumns) AND ordinal > ?2 AND type IN ('command_execution','file_change') ORDER BY ordinal DESC LIMIT 400
        """)
}
