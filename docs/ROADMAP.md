# Roadmap

Nimb is built so that it is useful as early as possible: after stage 3 it replaces a chat app, after stage 4 it replaces Siri+, after stage 5 it works on its own. Durations are rough, for full-time work.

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
| Agent | A profile: model, instructions, allowed tools, step and cost limits. Addressed as `@name`. |
| Session | One conversation or one background run: messages, tool calls, results. |
| Tool | Name, JSON schema, risk (`read` / `write` / `external`), `call`. |
| Event | What a sensor reports: `call.question`, `git.commits`, `schedule.tick`… |
| Automation | Trigger + filter + agent + task + where the result goes (feed, notification, Notes). |

## Stage 0 — Foundation ✅ in progress

- [x] Repository, Apache-2.0, README
- [x] Xcode project on synchronized folders (new files need no project edits)
- [x] `NimbKit` package with `AgentKit`: tool, model and permission protocols, agent loop, tests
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

- Ask panel and main window as in the mockups: chats, tools, agents, models.
- Agent profiles (`@default`, `@dev`); per-agent model choice.
- Final icon: a lunar halo (see mockups) with all macOS 26 appearances; a flat version for 16–32 px; menu bar glyph; "hide from Dock" option.
- Icon picker in Settings → Appearance: alternate halo icons applied with `NSApp.applicationIconImage` (Dock while running) and `NSWorkspace.setIcon` (Finder, Dock when closed), reapplied after updates. Alternates are static images, so only the default icon follows dark, clear and tinted modes. Check first that `setIcon` keeps microphone and screen-recording permissions; if not, use a Dock tile plugin.
- English and Russian string catalogs.

**Done when** Nimb replaces Claude Desktop / ChatGPT for daily use.

## Stage 4 — Calls (1–1.5 weeks)

- Port from Siri+: call audio capture, microphone, on-device speech recognition, glossaries, recording, call detection, materials.
- They become `CallAudioSensor`; hints and summaries are the `@calls` and `@summarizer` agents.
- Hint overlay as in the mockups; import Siri+ meeting and chat history.

**Done when** Nimb does everything Siri+ 0.6.3 does. Then a last Siri+ release points to Nimb.

## Stage 5 — Automations and the feed (2 weeks)

- Event bus and triggers: schedule, new commits, calendar event, Focus, Shortcuts.
- Automations screen: rules, limits, run history.
- Feed: agents' results and the approval queue; notifications only for what matters.
- `@reviewer`: git tools and Claude Code as a sub-agent.

**Done when** new commits get reviewed on their own and the result lands in the feed.

## Stage 6 — Apple integration (1–1.5 weeks)

- App Intents: "Hey Siri, ask Nimb", Shortcuts actions (Ask, Run agent, Listen to call).
- Foundation Models backend for cheap on-device background work.
- EventKit (Calendar, Reminders) tools; Notes through Shortcuts.
- Spotlight indexing of meetings and chats; Focus filters.

## Stage 7 — Release (1 week)

- Developer ID signing, notarization, disk image.
- Self-update from GitHub releases (ported from Siri+) or Sparkle.
- README, landing page, short video.

## Not in the first release

Activity watching, long-term memory, Telegram access, on-screen pointer, full computer control. They come after stages 3–5 are part of daily use.

## Decisions

| Decision | Choice |
|---|---|
| Platform | macOS 26+, Swift 6, SwiftUI — macOS only |
| License | Apache-2.0 |
| Dependencies | Few and deliberate: MCP Swift SDK, GRDB |
| Storage | SQLite |
| Bundle ID | `io.github.rtmo0.nimb` |
| Default icon | Lunar halo with mock moons (variant C) in graphite and white, matching the monochrome interface; flat variant E at 16–32 px, also graphite |
| Visual style | "Instruments" (mockup B), monochrome: ink on a neutral near-black or warm off-white surface with a faint grid, hairlines, monospaced labels, graphite system accent; colour only for meaning (warm = waits for you, green/red = outcome); Liquid Glass sidebar and ask panel; the flat halo mark with two mock moons, one of which circles the ring while an agent thinks |
| Alternate icons | Lunar halo A, B, D; Crown and Eclipse from the first series |
