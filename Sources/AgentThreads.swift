import AppKit
import SwiftUI

// MARK: One thread in words
//
// What the Agents tab tells about a session: what it is about, what the agent does this second, who works for it, what
// runs in the background and how far its plan is. The same for an agent in a terminal and for a thread of T3 Code.

extension AgentHub.Permission {
    /// Asked by a thread of T3 Code: it is answered there too, not in a terminal.
    var inT3Code: Bool { sessionKey.hasPrefix("t3:") }
}

extension AgentHub.Session {
    /// The thread's title in T3 Code, else what you asked for ("да" says nothing), else the project.
    var name: String { title ?? prompt.flatMap { $0.count > 14 ? $0 : nil } ?? project }
    /// Where it runs; the agent, when the name is the project already.
    var origin: String { name == project ? provider.title : project }
    var liveHelpers: [AgentHub.Helper] { helpers.filter(\.isLive) }
    /// "Opus 5.6 · max"; the agent's name while the model is not known.
    var modelText: String { [model ?? provider.title, effort].compactMap { $0 }.joined(separator: " · ") }

    /// `AgentHub.focus` opens T3 Code, not a terminal.
    var inT3Code: Bool { thread != nil || terminal?["T3CODE_THREAD_ID"] != nil }
    var openTitle: String {
        if inT3Code { return L("Открыть в T3 Code") }
        return terminal?["HERDR_TAB_ID"] != nil ? L("Открыть вкладку herdr") : L("Открыть терминал")
    }

    func open() { AgentHub.focus(pid: pid, terminal: terminal) }

    /// What the agent does this second, or how its turn ended.
    var now: (icon: String, text: String, color: Color) {
        switch status {
        case .waiting: return ("hand.raised.fill", L("ждёт разрешения"), Tone.attention)
        case .attention: return ("questionmark.bubble.fill", note ?? L("ждёт тебя"), Tone.attention)
        case .working:
            let calls = step?.ended == nil && ["Agent", "Task"].contains(step?.tool)
            if holding || calls, !liveHelpers.isEmpty {
                return ("person.2", liveHelpers.count == 1 ? L("ждёт: \(liveHelpers[0].title)") : L("ждёт сабагентов"), muted)
            }
            if holding { return ("hourglass", background.first(where: \.awaited)?.text ?? L("ждёт команду в фоне"), muted) }
            // A call that ended a moment ago still says more than "thinks".
            guard let step, step.ended.map({ Date().timeIntervalSince($0) < 4 }) ?? true else { return ("sparkles", L("думает"), muted) }
            return (step.icon, step.text, Tone.ink)
        case .done:
            if let failure { return ("exclamationmark.triangle.fill", failure, Tone.deny) }
            guard let took, took >= 5 else { return ("checkmark", L("готово"), Tone.done) }
            return ("checkmark", L("готово за \(Format.span(took))"), Tone.done)
        case .idle: return ("pause.fill", thread == nil ? L("ожидает") : L("остановлен"), faint)
        }
    }
}

extension TimelineSchedule where Self == PeriodicTimelineSchedule {
    /// Once a second, at the same moment for every view: ten rows that count cost one layout, not ten.
    static var second: PeriodicTimelineSchedule { .periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: 1) }
}

/// "3 мин": counts while it is on screen.
struct Elapsed: View {
    let start: Date

    var body: some View {
        TimelineView(.second) { context in
            Text(Format.span(max(0, context.date.timeIntervalSince(start)))).monospacedDigit()
        }
    }
}

/// What the agent does this second. Drawn anew every second: a call that ended turns into "думает" without any event.
struct NowLine: View {
    let session: AgentHub.Session
    var size: CGFloat = 12

    var body: some View {
        TimelineView(.second) { _ in
            let now = session.now
            HStack(spacing: 9) {
                Image(systemName: now.icon).font(.system(size: size - 1.5, weight: .semibold)).frame(width: 18)
                Text(now.text).lineLimit(1)
            }
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(now.color)
        }
    }
}

/// A thread at work, in the overview: what it is about, the agent's last words, who works for it, how far its plan is. Its
/// tile says what the agent does this second. A click tells everything about it.
struct ThreadBlock: View {
    let session: AgentHub.Session
    let pick: () -> Void

    var body: some View {
        let helpers = session.liveHelpers
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 9) {
                Monogram(project: session.project, size: 18, lit: false)
                Text(session.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    Text(session.modelText)
                    if session.status == .working, let start = session.turnStarted { Text("·"); Elapsed(start: start) }
                }
                .font(.system(size: 11)).foregroundStyle(faint).lineLimit(1).fixedSize()
            }
            .frame(height: 24)
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                words
                ForEach(helpers.prefix(6)) { HelperRow(helper: $0, brief: true) }
                ForEach(session.background.prefix(3)) { BackgroundRow(task: $0) }
                if let plan = session.plan { PlanLine(plan: plan) }
            }
            .padding(.leading, 23)   // under the name, not under the letter
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: pick)
        .help(L("Нажмите — всё об этом треде"))
    }

    /// The question, else the agent's last words, else what you asked (when that is not the name already), else its step.
    private var words: some View {
        Group {
            if session.status == .attention, let note = session.note {
                Text(note).foregroundStyle(Tone.attention)
            } else if let said = session.said {
                Text(said).foregroundStyle(muted)
            } else if let prompt = session.prompt, prompt != session.name {
                Text(L("Вы: ")).foregroundStyle(faint) + Text(prompt).foregroundStyle(muted)
            } else {
                NowLine(session: session)
            }
        }
        .font(.system(size: 12)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4).padding(.bottom, 4)
    }
}

/// The chosen thread: its name and a way there, the facts, what you asked, what the agent says and does. A finished turn
/// goes on in its answer card (AgentReply.swift).
struct ThreadHead: View {
    let session: AgentHub.Session

    var body: some View {
        // Nook cannot answer for the person in T3 Code: the way there is what this thread needs.
        let asks = session.thread != nil && session.status == .attention
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(session.name).font(.system(size: 14, weight: .bold)).lineLimit(1).help(session.name)
                Spacer(minLength: 8)
                Button(asks ? L("Ответить в T3 Code") : session.openTitle) { session.open() }
                    .buttonStyle(.pill(asks ? .primary : .ghost, small: true)).fixedSize()
            }
            facts
            if session.status != .done {
                if let prompt = session.prompt, prompt != session.name {
                    (Text(L("Вы: ")).foregroundStyle(faint) + Text(prompt).foregroundStyle(muted)).font(.system(size: 11.5)).lineLimit(1)
                }
                if session.status == .attention { question } else { NowLine(session: session, size: 12.5) }
                if let said = session.said {
                    Text(said).font(.system(size: 12)).foregroundStyle(muted).lineLimit(session.helpers.isEmpty ? 4 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 4)
    }

    /// The question whole, and what there is to choose from.
    private var question: some View {
        let now = session.now
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: now.icon).font(.system(size: 11, weight: .semibold)).frame(width: 18)
                Text(now.text).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(now.color)
            ForEach(Array(session.choices.prefix(6).enumerated()), id: \.offset) { _, choice in
                HStack(spacing: 9) {
                    Circle().strokeBorder(Color.white.opacity(0.3), lineWidth: 1.2).frame(width: 7, height: 7).frame(width: 18)
                    Text(choice).font(.system(size: 12)).foregroundStyle(Tone.ink).lineLimit(1)
                }
                .help(choice)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { session.open() }
        .help(session.openTitle)
    }

    private var facts: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) { Text(session.provider.glyph); Text(session.modelText) }.fixedSize()
            if let branch = session.branch, !branch.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 9.5, weight: .semibold))
                    Text(branch).truncationMode(.middle)
                }
            }
            if let context = session.context {
                Text(L("контекст \(Int((context * 100).rounded())) %")).foregroundStyle(context > 0.85 ? Tone.attention : faint).fixedSize()
            }
            if session.toolCount > 0 { Text(Format.count(session.toolCount, "шаг", "шага", "шагов")).fixedSize() }
            if session.status == .working, let start = session.turnStarted { Elapsed(start: start).fixedSize() }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11)).foregroundStyle(faint).lineLimit(1)
    }
}

/// Who works for the thread, what runs in the background, the whole plan.
struct ThreadWork: View {
    let session: AgentHub.Session

    var body: some View {
        let live = session.liveHelpers, over = session.helpers.filter { !$0.isLive }
        if !session.helpers.isEmpty {
            section(live.isEmpty ? L("Сабагенты · \(over.count)") : L("Сабагенты · работают \(live.count) из \(session.helpers.count)")) {
                // Those at work first; the finished ones stay to show what was done.
                ForEach(live + over.reversed()) { HelperRow(helper: $0) }
            }
        }
        if !session.background.isEmpty {
            section(L("В фоне")) { ForEach(session.background) { BackgroundRow(task: $0) } }
        }
        if let plan = session.plan {
            section(L("План · \(plan.done) из \(plan.items.count)")) {
                ForEach(Array(plan.items.enumerated()), id: \.offset) { _, item in PlanRow(item: item) }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Caps(text: title).padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0, content: rows)
        }
    }
}

/// An agent that works for the thread: what it was asked, what it does now, its model, steps and time.
struct HelperRow: View {
    let helper: AgentHub.Helper
    /// In the overview: the time alone, without the model and the steps.
    var brief = false

    var body: some View {
        if helper.isLive {
            TimelineView(.second) { context in row(at: context.date) }
        } else {
            row(at: helper.ended ?? helper.started)
        }
    }

    /// In the overview the names stand in a column, so that a row does not move with every step. In the thread itself a name
    /// has all the room, and what the agent does stands below it.
    private func row(at date: Date) -> some View {
        let tall = helper.isLive && !brief
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                sign.frame(width: 18, height: 18)
                Text(helper.title).font(.system(size: 12, weight: .medium)).foregroundStyle(helper.isLive ? Tone.ink : muted)
                    .lineLimit(1).frame(maxWidth: helper.isLive && brief ? 180 : .infinity, alignment: .leading)
                if !tall, let doing = doing(at: date) { step(doing).frame(maxWidth: helper.isLive ? .infinity : nil, alignment: .leading) }
                Text(facts(at: date)).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(faint).lineLimit(1).fixedSize()
            }
            .frame(height: 22)
            if tall, let doing = doing(at: date) { step(doing).padding(.leading, 27).padding(.bottom, 5) }
        }
        .padding(.horizontal, 4)
        .help(helper.title)
    }

    private func step(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).lineLimit(1)
            .foregroundStyle(helper.state == .waiting ? Tone.attention : (helper.state == .failed ? Tone.deny : muted))
    }

    @ViewBuilder private var sign: some View {
        switch helper.state {
        case .working: Spinner()
        case .waiting: Circle().fill(Tone.attention).frame(width: 7, height: 7)
        case .done: Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Tone.done)
        case .failed: Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Tone.deny)
        case .stopped: Circle().fill(Color.white.opacity(0.25)).frame(width: 6, height: 6)
        }
    }

    private func doing(at date: Date) -> String? {
        switch helper.state {
        case .working:
            if helper.inner > 0 { return L("ждёт своих агентов") }
            guard let step = helper.step, step.ended.map({ date.timeIntervalSince($0) < 4 }) ?? true else { return L("думает") }
            return step.text
        case .waiting: return L("ждёт ответа")
        case .done: return nil   // the check mark says it
        case .failed: return L("ошибка")
        case .stopped: return L("остановлен")
        }
    }

    private func facts(at date: Date) -> String {
        let time = Format.span(max(0, date.timeIntervalSince(helper.started)))
        if brief { return time }
        return [helper.model ?? helper.kind, helper.steps > 0 ? Format.count(helper.steps, "шаг", "шага", "шагов") : nil, time]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// A command or a watcher the agent left running.
struct BackgroundRow: View {
    let task: AgentHub.Background

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: task.needsYou ? "hand.raised.fill" : (task.awaited ? "hourglass" : "terminal"))
                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(task.needsYou ? Tone.attention : faint).frame(width: 18, height: 18)
            Text(task.text).font(.system(size: 12)).foregroundStyle(muted).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(task.needsYou ? L("ждёт тебя") : (task.awaited ? L("агент ждёт") : L("в фоне")))
                .font(.system(size: 10.5)).foregroundStyle(task.needsYou ? Tone.attention : faint).fixedSize()
        }
        .frame(height: 22)
        .padding(.horizontal, 4)
    }
}

/// The plan in one line: how far it is and what comes now.
struct PlanLine: View {
    let plan: AgentHub.Plan

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "checklist").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(faint).frame(width: 18, height: 18)
            Text(plan.current?.text ?? L("план выполнен")).font(.system(size: 12)).foregroundStyle(muted).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(L("план \(plan.done) из \(plan.items.count)")).font(.system(size: 10.5)).foregroundStyle(faint).fixedSize()
        }
        .frame(height: 22)
        .padding(.horizontal, 4)
    }
}

private struct PlanRow: View {
    let item: AgentHub.Plan.Item

    var body: some View {
        HStack(spacing: 9) {
            Group {
                switch item.state {
                case .done: Image(systemName: "checkmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Tone.done)
                case .active: Circle().fill(Color.white).frame(width: 7, height: 7)
                case .pending: Circle().strokeBorder(Color.white.opacity(0.3), lineWidth: 1.2).frame(width: 7, height: 7)
                }
            }
            .frame(width: 18, height: 18)
            Text(item.text).font(.system(size: 12, weight: item.state == .active ? .semibold : .regular))
                .foregroundStyle(item.state == .active ? Tone.ink : (item.state == .done ? faint : muted)).lineLimit(1)
        }
        .frame(height: 20)
        .padding(.horizontal, 4)
        .help(item.text)
    }
}
