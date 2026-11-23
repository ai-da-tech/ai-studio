# Roadmap

AI Studio is built so that it is useful as early as possible: after stage 3 it replaces a chat app, after stage 4 it replaces Siri+, after stage 5 it works on its own. Durations are rough, for full-time work.

Design mockups: <https://claude.ai/artifact/Accgsm8K5vaS3uxnehQQjd>

## Architecture in one picture

```
 Sensors / triggers                  Surfaces (UI)
 call audio, git, calendar,          ⌃⌥Space panel, main window,
 schedule, Focus, Shortcuts          call overlay, menu bar
          │ events                            │ requests
          ▼                                   ▼
      Event bus ──► Automations ──►   Agent runtime   ──► Tool registry
                    trigger → agent    loop: model →       built-in, MCP,
                                       tools → model       sub-agents
                                          │      │
                         Model router ◄───┘      └──► Permission gate
                         Claude, GPT, DeepSeek,        read / write / external
                         Ollama, Apple on-device
                                          │
                                        Store (SQLite): sessions, feed, meetings, memory
```

| Concept | Meaning |
|---|---|
| Project | A folder or repository: instructions (`AGENTS.md`), default agents, MCP tools, memory and the environment its sandboxes are built from. |
| Task | A unit of work in a project: goal, agents, its own sandbox and branch, diff, status (queued → running → waiting for you → review → done). Opening a task opens its chat and diff. |
| Sandbox | An Apple Containerization container with a private clone of the project, one per task, so tasks run side by side. Changes reach the Mac only through an approved "take changes" step. |
| Orchestrator | `@lead`: turns a goal into tasks, assigns agents, runs tasks in parallel and brings to the user only what needs a decision. |
| Agent | A profile: model, instructions, allowed tools, step and cost limits. Addressed as `@name`. |
| Session | One conversation or one background run: messages, tool calls, results. |
| Tool | Name, JSON schema, risk (`read` / `write` / `external`), `call`. |
| Event | What a sensor reports: `call.question`, `git.commits`, `schedule.tick`… |
| Automation | Trigger + filter + agent + task + where the result goes (feed, notification, Notes). |

## Stage 0 — Foundation ✅ in progress

- [x] Repository, Apache-2.0, README
- [x] Xcode project on synchronized folders (new files need no project edits)
- [x] `StudioKit` package with `AgentKit`: tool, model and permission protocols, agent loop, tests
- [x] App shell: Dock app, menu bar item, main window with sections, ⌃⌥Space panel
- [x] Build and signing scripts, CI
- [ ] CI green on GitHub

**Done when** the empty app builds in CI and runs from the Dock.

## Stage 1 — Agent core (1.5–2 weeks) — in progress

- [x] `Providers` module: tool calling for the Anthropic API and OpenAI-compatible servers (OpenAI, DeepSeek, Ollama, LM Studio, OpenRouter).
- [ ] ChatGPT and Claude Code subscriptions (ported from Siri+).
- [x] Permission UI: allow once, allow for the whole agent (revocable in Settings), or deny; the shell and screenshots ask every time.
- [x] Built-in tools: files (read, Spotlight search), shell (always asks), clipboard, screenshot with text recognition, open app or link.
- [ ] `Store` module: sessions in SQLite (GRDB).
- [x] The ⌃⌥Space panel runs the agent: streamed text, tool steps, approvals. Provider, model and key in Settings (key in the keychain).

**Done when** the agent reads a file, runs `git log` after approval and answers a question about the code.

## Stage 2 — MCP (1 week)

- `MCPKit` on the official MCP Swift SDK: stdio and Streamable HTTP.
- Tools screen: add, disable, trust level per tool.
- Import servers from Claude Desktop's `claude_desktop_config.json`.

**Done when** the GitHub and filesystem servers work and the agent picks their tools on its own.

## Stage 3 — Interface v1 (1.5–2 weeks)

- Ask panel and main window as in the mockups. Sidebar: Inbox (everything waiting for the user, across projects) · Projects, each opening into its tasks with their status · Chats (without a project) · Automations / Agents · Tools · Memory. Sections that are not ready stay hidden.
- Projects and tasks: add a folder as a project; a project page with tasks by status, its agents and spend; a task page is the chat with the diff. Tasks are created by the user or by `@lead` from one goal.
- `@lead`, the orchestrator: plans tasks from a goal, picks agents, starts them, collects results, asks the user only for decisions.
- Agent profiles (`@default`, `@dev`); per-agent provider and model, so one chat can mix a strong coder and a cheap reviewer.
- Several agents in one chat: every entry knows which agent wrote it (others' replies reach the model marked as theirs); `@name` hands the chat to another agent; a `handoff` tool lets an agent pass it on itself; an `ask_agent` tool delegates a task and returns only the result.
- Code in chats: read-only view and side-by-side diff with syntax highlighting (tree-sitter, pending a dependency decision); accept, reject, or send back to the agent with a note; "Open in editor" (Zed, VS Code, Xcode, JetBrains) at the right line.
- Final icon: a lunar halo (see mockups) with all macOS 26 appearances; a flat version for 16–32 px; menu bar glyph; "hide from Dock" option.
- Icon picker in Settings → Appearance: alternate halo icons applied with `NSApp.applicationIconImage` (Dock while running — done, `AppIconChoice`) and `NSWorkspace.setIcon` (Finder, Dock when closed), reapplied after updates. Alternates are static images, so only the default icon follows dark, clear and tinted modes. Check first that `setIcon` keeps microphone and screen-recording permissions; if not, use a Dock tile plugin.
- English and Russian string catalogs.

**Done when** AI Studio replaces Claude Desktop / ChatGPT for daily use.

## Stage 3.5 — Sandboxes (1.5–2 weeks)

Ideas taken from herdr-kit (not integrated with it), on Apple Containerization instead of Docker:

- One sandbox per task, built from the project's environment and named predictably; it keeps running when AI Studio closes, so tasks run in parallel without touching each other.
- A private clone, not a mount: the Mac's working copy is read-only to the agent; changes come back only through an explicit, approved "take changes" step that shows the diff.
- Secrets stay on the Mac (keychain) and are handed in per run; network by an allowlist per sandbox, everything else through the permission gate.
- Composable environments detected from the project (`go.mod` → Go).
- Shell inside the sandbox can be allowed for an agent as a whole, since it changes only the copy: long unattended runs, approval only at the exit.

**Done when** two tasks of one project run at the same time in their own sandboxes and their changes come back through "take changes".

## Stage 4 — Calls (1–1.5 weeks)

- Port from Siri+: call audio capture, microphone, on-device speech recognition, glossaries, recording, call detection, materials.
- They become `CallAudioSensor`; hints and summaries are the `@calls` and `@summarizer` agents.
- Hint overlay as in the mockups; import Siri+ meeting and chat history.

**Done when** AI Studio does everything Siri+ 0.6.3 does. Then a last Siri+ release points to AI Studio.

## Stage 5 — Automations and the feed (2 weeks)

- Event bus and triggers: schedule, new commits, calendar event, Focus, Shortcuts.
- Automations screen: rules, limits, run history.
- Feed: agents' results and the approval queue; notifications only for what matters.
- `@reviewer`: git tools and Claude Code as a sub-agent.

**Done when** new commits get reviewed on their own and the result lands in the feed.

## Stage 6 — Apple integration (1–1.5 weeks)

- App Intents: "Hey Siri, ask AI Studio", Shortcuts actions (Ask, Run agent, Listen to call).
- Foundation Models backend for cheap on-device background work.
- EventKit (Calendar, Reminders) tools; Notes through Shortcuts.
- Spotlight indexing of meetings and chats; Focus filters.

## Stage 7 — Release (1 week)

- Developer ID signing, notarization, disk image.
- Self-update from GitHub releases (ported from Siri+) or Sparkle.
- README, landing page, short video.

## Not in the first release

Activity watching, long-term memory, Telegram access, on-screen pointer, full computer control, a full code editor (AI Studio shows code and diffs; editing happens in the user's editor). They come after stages 3–5 are part of daily use.

## Decisions

| Decision | Choice |
|---|---|
| Platform | macOS 26+, Swift 6, SwiftUI — macOS only. Not Rust: the value is in Apple frameworks (SwiftUI, Liquid Glass, App Intents, Foundation Models, Speech, ScreenCaptureKit) that only Swift reaches natively |
| Vendor independence | No provider or agent tool is required: models are switchable per agent, OpenAI-compatible servers are first-class |
| Code | View and diff only; a full editor is out of scope |
| Work model | Projects → tasks → agents, coordinated by `@lead`; every task runs in its own sandbox (Apple Containerization), changes return only through "take changes" |
| License | Apache-2.0 |
| Dependencies | Few and deliberate: MCP Swift SDK, GRDB |
| Storage | SQLite |
| Bundle ID | `tech.ai-da.studio` |
| Default icon | Lunar halo with mock moons (variant C) in graphite and white, matching the monochrome interface; flat variant E at 16–32 px, also graphite |
| Visual style | "Instruments" (mockup B), monochrome: ink on a neutral near-black or warm off-white surface with a faint grid, hairlines, monospaced labels, graphite system accent; colour only for meaning (warm = waits for you, green/red = outcome); Liquid Glass sidebar and ask panel; the flat halo mark with two mock moons, one of which circles the ring while an agent thinks |
| Alternate icons | Lunar halo A, B, D; Crown and Eclipse from the first series |
