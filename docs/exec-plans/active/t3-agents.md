# T3 Code in the notch, and a useful Agents tab

Started 2026-12-25. Branch `olehmrvz/t3-agents` (from `main` at v77).
State: done; released as v80 (Nook 1.80, commit 26d2231) on 2026-12-25 with the user's approval. v82 (Nook 1.82, commit
14f5fe8, the same day) is the same program: only the build of the media library changed.

## Goal

1. Everything an agent does in T3 Code reaches Nook: the Agents tab, the collapsed notch, the drops. Also for agents
   without Nook's hooks (Antigravity, Codex inside T3 Code).
2. The Agents tab answers, per thread: what is it about, what is the agent doing now, which subagents run and how far
   they are, what waits for the user, model, branch, plan, background commands, context.

## Facts the design rests on

- T3 Code keeps its state in `~/.t3/userdata/statev2.sqlite` (WAL, large): `orchestration_v2_projection_*`
  (`threads`, `runs`, `turn_items`, `subagents`, `runtime_requests`, `plans`, `provider_threads`) and `projection_projects`.
  Nook opens it read-only and never writes. `server-runtime.json` next to it names the process that owns it.
- A WAL database opens read-only only while its writer runs, so nothing is read when T3 Code is closed.
- A session heard through hooks and a thread are the same thing when the agent's environment has `T3CODE_THREAD_ID`, or
  when `provider_threads.nativeThreadRef.nativeId` equals the hook's session id. Either is enough.
- `T3CODE_THREAD_ID` alone is not enough: `claude -p` in a tool call inherits it. The agent's parent process has to be
  T3 Code's server, and that process must not be younger than `startedAt` in `server-runtime.json` (+5 s).
- `nativeItemRef.nativeId` of a step is the hook's `tool_use_id`.
- When background agents wake the main one, T3 Code starts a new run with the same `workStartedAt`: together they are one
  turn.
- `diffStr` of an edit is a git patch for Codex (several files, named in `changes`). For Claude Code it is often the tool's
  answer ("File created…"): then the file is new and there are no line counts.
- `t3code://threads/<environment id>/<thread id>` opens a thread.
- Hook events from inside a subagent carry `agent_id` and `agent_type`. Before this work they overwrote the main agent's
  action; `<task-notification>` prompts replaced the user's request; a turn with working subagents counted as finished.

## Decisions

- Read the database instead of T3 Code's server: no token, no pairing, nothing to set up. Risk: the format may change. Then
  the reader rests for a minute, Settings say so, and the hooks go on alone. A busy database means "nothing new", not an
  error.
- Hooks stay the first source (instant, permission cards); the database adds what they do not know and corrects them when
  they have been silent for 2 s.
- Which call to show (`Step.now`): the hook's open call runs, later ones in the database wait behind it; a call that began
  2 s or more after it belongs to a later message.
- A thread is one session, `t3:<thread id>`, whatever agent works in it. It is not saved in `sessions.json`. Its name: the
  title, else the last request (more than 14 characters), else the project; "New thread" is no name.
- Each result is told once: by the agent's hooks if it has them, else by the database (`Told.voice`, `lastRead`). A
  delegated agent's results go to the main thread. The first reading takes the last 400 commands and edits of the turn at
  most. 40 changes are kept per session, 200 in all.
- No sending of messages into T3 Code: not asked for. A question is shown with its choices; "Ответить в T3 Code" opens the
  thread there. A permission card closes when T3 Code has an answer or does not ask within 4 s; an answer in Nook settles
  the request in T3 Code.
- Delegated tasks (threads of their own in T3 Code) are shown inside the thread they work for, not as separate tiles.
- A turn whose agents or awaited commands still run is `holding`: shown as working, no "done" drop. T3 Code knows when it
  ends; in a terminal 15 minutes of silence end it.
- Commands are masked like everywhere else in Nook (`AgentHub.masked`). Real thread texts never go into the repository.
- Patterns for commands are compiled once: the first reading of a large database took 0.8–1.1 s, now 0.22 s.

## Also on this branch: the panel's header

The calendar button on the right of the camera repeated Home and slid under the camera (reported by the user). The
calendar has no button any more; the timer's button moved to the left; the capsule stands alone on the right
(`docs/DEVELOPMENT.md` → Header). It is a commit of its own.

## Steps

- [x] Reader: `Sources/T3Code.swift`
- [x] Model: steps, helpers, background, plan (`Sources/AgentWork.swift`); hooks and threads together in `Agents.swift`
- [x] Agents tab: tiles with title and action, "Сейчас", details of one thread (`Sources/AgentThreads.swift`)
- [x] Drops name the thread; questions and failures in T3 Code get a drop
- [x] Settings: "T3 Code" row; localization
- [x] Check with made-up threads (`t3Folder`), then live; measure CPU
- [x] Two rounds of review; findings fixed
- [x] Docs: `docs/DEVELOPMENT.md`, `CLAUDE.md`, `README.md` and its pictures
- [x] The user approved it; two commits, the header apart from the rest
- [x] Merged to `main` and `develop`, released, published files checked

## Verification

| Check | Result |
|---|---|
| Reader against made-up databases that change between readings | 2400 worlds, 9,155,870 checks, 0 failed; after the last change 60 worlds, 228,379 checks, 0 failed (848 of 8616 readings met a busy database) |
| Hub: hooks and database in random order | 45 scenarios and 3400 threads after the last change, 2,111,988 checks, 0 failed |
| Made-up threads in the installed app | overview, one thread, question with choices, answer given in T3 Code, failed turn, tests and edits, drops: as designed |
| Real threads in the installed app | names, steps, subagents, model, branch and context agree with T3 Code; the link opens the thread there |
| Macs without T3 Code, with a closed one, an older one, a broken or unknown database | 11 made-up folders: the right words in Settings, no threads, no file made or changed (SQLite adds its own `-shm`) |
| Public T3 Code versions, by their sources | v0.1.17 (stable) and v0.1.18-nightly.20261225 keep the same database file, tables and fields |
| Real database | first reading 224–227 ms; later ones: median 3.6 ms, worst 5.0 ms |
| CPU, live agents, screen locked | panel closed 0.8–1.0 %, of it this reader 0.1 %; Agents tab open 1.3–2.2 %; Home open 2.9–3.3 % |
| README pictures `search.jpg`, `calculator.jpg` | the old calendar button is gone; no other pixel changed |
| Published v80 | SHA-256 as in the notes; Gatekeeper "Notarized Developer ID", both files stapled; the image and the zip hold the same app; the image has the committed picture and layout; an installed copy accepts the signature |
| Published v82 | the same checks passed; no file of the app or the image holds a local path; Apple's perl loads the media library and gets the same fields; the program differs from 1.78 in two numbers, the length of a source path |
| `python3 Sources/Localization/check.py` | 865 entries, nothing missing in English, German, Ukrainian |

The test programs were scratch ones and are not in the repository.

## Not verified

- A person's click and ⌘7 on the new header (the code behind them did not change).
- Hooks from Codex inside T3 Code, and Codex patches with several files on real data: this Mac has no Codex threads.
- A turn of several runs, and a request answered in Nook while T3 Code shows its own card: tested by program only.
- CPU with the screen unlocked and the panel open.
- The drop that offers 1.82, and the published build in daily use: the user's Mac runs 1.78, the same program.

## Noticed, not changed

- `release.sh` wants a clean tree, and this folder has an untracked `.claude/`: v80 was built in a temporary worktree
  (`git worktree add --detach <folder> origin/main`).
- `Sources/Usage.swift` lists every Claude transcript twice a minute: 0.7 % CPU here (2500 files, most of them written by
  subagents). Following file events, or only the folders of live sessions, would remove most of it.
